import Testing
import Foundation
import CCLaneKit

/// in-process 큐잉 게이트의 구조 회귀 게이트. 액터 재진입으로 무너졌던 single-writer 불변식과,
/// 축약이 사용자 의도를 삼키지 않는다는 술어를 고정한다.
///
/// 축약 **배치**(파킹된 요청의 병합 여부)는 별도 스위트가 호출 횟수만으로 판정한다 — 병합 신호가
/// 결과 케이스에서 사라졌으므로 귀속을 단언할 대상이 없고, 귀속을 검사하던 테스트는 사살할 결함이
/// 없어 폐기됐다.
@Suite struct MutationGateTests {
    private let trash = FixtureTrash()

    private func makeVault() throws -> URL {
        let vault = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        return trash.track(vault)
    }

    private func makeCoordinator(_ mechanism: FakeMutationMechanism,
                                 vault: URL,
                                 config: CoordinatorConfig = .init()) throws -> MutationCoordinator {
        MutationCoordinator(vaultDirectory: vault,
                            laneLock: try LaneLock(vaultDirectory: vault),
                            mechanism: mechanism,
                            childSpawner: NoopChildSpawner(),
                            audit: InMemoryAuditLog(),
                            sidecarWriter: InMemoryAtomicWriter(),
                            config: config)
    }

    private func rebind(_ lane: LaneID, _ target: String) -> MutationRequest {
        MutationRequest(intent: .rebind(lane: lane, targetSlug: target),
                        precondition: .none, actor: .menubar, coalescingKey: .rebind(lane))
    }

    private func rollback(_ lane: LaneID = .cc) -> MutationRequest {
        MutationRequest(intent: .rollback(lane: lane),
                        precondition: .none, actor: .menubar, coalescingKey: .rollback(lane))
    }

    /// 재진입 회귀. 두 변형이 apply에 **동시에** 들어가지 않는다.
    /// 결함 형상에서는 전용 직렬 실행자가 첫 await에 풀려 두 번째 execute가 재진입하고,
    /// 재진입한 락 취득이 같은 OFD 재취득이라 rc=0 no-op이 되어 peak == 2가 관측된다.
    @Test func concurrentSubmitsNeverOverlapInApply() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(250) }
        let coord = try makeCoordinator(mech, vault: try makeVault())

        // 서로 다른 레인 → 디바운스·축약 어느 쪽에도 걸리지 않는다.
        let first = coord.submit(rebind(.cc, "b"))
        let second = coord.submit(rebind(.cci, "c"))
        _ = await first.outcome
        _ = await second.outcome

        #expect(mech.read { $0.applyCount } == 2)
        #expect(mech.read { $0.peakApply } == 1)
    }

    /// 변형이 진행 중인 동안 **별도 프로세스**가 레인 락을 취득하지 못한다.
    /// 결함 형상에서는 먼저 끝난 변형의 단일 LOCK_UN이 description 전체를 해제해, 두 번째 변형이
    /// 아직 실행 중인데도 외부 프로세스가 락을 가져간다.
    @Test func laneLockStaysHeldAcrossQueuedMutations() async throws {
        let vault = try makeVault()
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(600) }
        let coord = try makeCoordinator(mech, vault: vault)
        let script = try FlockHelper.materialize(trash: trash)
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path

        let first = coord.submit(rebind(.cc, "b"))
        let second = coord.submit(rebind(.cci, "c"))

        // 첫 변형이 끝나고 두 번째가 실행 중인 시점. 큐잉되므로 락은 계속 보유돼야 한다.
        try await Task.sleep(for: .milliseconds(900))
        let probe = try FlockHelper.probe(scriptURL: script, lockPath: lockPath)

        _ = await first.outcome
        _ = await second.outcome
        #expect(probe == "BUSY")
    }

    /// 축약이 대상을 구분한다. 같은 레인·다른 대상 2건은 디바운스 창 안이어도 **둘 다 실행**된다 —
    /// 키만 비교하면 사용자의 최신 의도가 조용히 사라진다.
    @Test func differentTargetsBothExecuteInsideDebounceWindow() async throws {
        let mech = FakeMutationMechanism()
        let coord = try makeCoordinator(mech, vault: try makeVault(),
                                        config: CoordinatorConfig(debounceWindow: .seconds(5)))
        let first = coord.submit(rebind(.cc, "b"))
        _ = await first.outcome
        let second = coord.submit(rebind(.cc, "c"))
        _ = await second.outcome

        #expect(mech.read { $0.applyCount } == 2)
    }

    /// 게이트 대기 중에도 마찬가지다 — 선행 변형이 도는 동안 파킹된 다른 대상 요청이 병합되지 않는다.
    @Test func differentTargetsBothExecuteWhenParkedAtGate() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(300) }
        let coord = try makeCoordinator(mech, vault: try makeVault(),
                                        config: CoordinatorConfig(debounceWindow: .seconds(5)))
        let first = coord.submit(rebind(.cc, "b"))
        try await Task.sleep(for: .milliseconds(100))   // 첫 변형이 게이트를 쥔 상태
        let second = coord.submit(rebind(.cc, "c"))
        _ = await first.outcome
        _ = await second.outcome

        #expect(mech.read { $0.applyCount } == 2)
    }

    /// 롤백은 **디바운스 창 안에서는** 병합된다(현행 동작의 무회귀 — 더블클릭 규모의 창).
    @Test func duplicateRollbacksMergeInsideDebounceWindow() async throws {
        let mech = FakeMutationMechanism()
        let coord = try makeCoordinator(mech, vault: try makeVault(),
                                        config: CoordinatorConfig(debounceWindow: .seconds(5)))
        let first = coord.submit(rollback())
        let second = coord.submit(rollback())
        _ = await first.outcome
        _ = await second.outcome

        #expect(mech.read { $0.rollbackCount } == 1)
    }

    /// 봉인 이후 파킹된 waiter는 영구 미해소로 남지 않고 전원 거부로 종단한다.
    @Test func sealedGateResolvesParkedWaiters() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .seconds(2) }
        let coord = try makeCoordinator(mech, vault: try makeVault(),
                                        config: CoordinatorConfig(stuckDeadline: .milliseconds(80),
                                                                  debounceWindow: .zero))
        let wedged = coord.submit(rebind(.cc, "b"))
        try await Task.sleep(for: .milliseconds(30))
        let parked = coord.submit(rebind(.cci, "c"))

        let wedgedOutcome = await wedged.outcome
        let parkedOutcome = await parked.outcome
        guard case .fault(.unreapableChildLockRetained) = wedgedOutcome else {
            Issue.record("expected unreapable, got \(wedgedOutcome)"); return
        }
        #expect(parkedOutcome == .fault(.lockHeldByStuckHolder))
    }

    /// 파킹된 요청의 큐 깊이가 감사에 남는다 — 상한을 두지 않는 대신 무한 성장이 사후에 드러난다.
    @Test func parkedRequestsAreObservableInAudit() async throws {
        let vault = try makeVault()
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(300) }
        let audit = InMemoryAuditLog()
        let coord = MutationCoordinator(vaultDirectory: vault,
                                        laneLock: try LaneLock(vaultDirectory: vault),
                                        mechanism: mech,
                                        childSpawner: NoopChildSpawner(),
                                        audit: audit,
                                        sidecarWriter: InMemoryAtomicWriter(),
                                        config: CoordinatorConfig(debounceWindow: .zero))
        let holder = coord.submit(rebind(.cc, "b"))
        try await Task.sleep(for: .milliseconds(80))
        let parked = coord.submit(rebind(.cci, "c"))
        _ = await holder.outcome
        _ = await parked.outcome

        #expect(audit.last(event: "gate_parked")?.fields["queue_depth"] == .int(1))
    }
}
