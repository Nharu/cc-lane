import Testing
import Foundation
import CCLaneKit

/// in-process 큐잉 게이트의 회귀 게이트. 액터 재진입으로 무너졌던 single-writer 불변식과,
/// 큐 축약이 사용자 의도를 삼키지 않는다는 술어를 함께 고정한다.
@Suite struct MutationGateTests {
    private func makeVault() throws -> URL {
        let vault = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        return vault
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
    /// 재진입한 acquireExclusive()가 같은 OFD 재취득이라 rc=0 no-op이 되어 peak == 2가 관측된다.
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
        let script = try FlockHelper.materialize()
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
    /// 키만 비교하면 사용자의 최신 의도가 exit 0으로 사라진다.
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

    /// 같은 대상 반복 요청은 게이트 **대기열에서** 축약된다(메뉴바 반복 클릭).
    /// 단 현재 holder는 병합 대상이 아니다 — 이미 실행 중인 변형이 그 뒤에 제출된 요청까지
    /// 대변한다고 볼 수 없기 때문이다. 따라서 홀더가 도는 동안 도착한 첫 요청은 파킹되고,
    /// 그 뒤의 동일 요청들이 그 waiter로 병합된다.
    @Test func identicalRequestsCoalesceAtGate() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(900) }
        let coord = try makeCoordinator(mech, vault: try makeVault(),
                                        config: CoordinatorConfig(debounceWindow: .zero))
        // 각 단계 사이 여유를 넉넉히 둔다 — 부하가 걸린 러너에서 detached 태스크가 액터에
        // 도달하기 전에 다음 요청이 들어오면 대기열이 비어 있어 병합 대신 파킹이 일어난다.
        let holder = coord.submit(rebind(.cc, "b"))
        try await Task.sleep(for: .milliseconds(250))
        let parked = coord.submit(rebind(.cc, "b"))     // 대기열이 비어 있어 파킹된다
        try await Task.sleep(for: .milliseconds(250))
        let merged = coord.submit(rebind(.cc, "b"))     // 파킹된 waiter로 병합된다

        _ = await holder.outcome
        _ = await parked.outcome
        let mergedOutcome = await merged.outcome

        // 홀더 + 파킹된 waiter = 2회 실행, 세 번째만 축약
        #expect(mech.read { $0.applyCount } == 2)
        guard case .debounced(let into) = mergedOutcome else {
            Issue.record("expected debounced, got \(mergedOutcome)"); return
        }
        // 귀속 대상은 실제로 실행되는 변형이어야 한다(자기 실행을 갖지 않는 요청을 가리키면 거짓말).
        #expect(into == parked.id)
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

    /// 그러나 **게이트에 파킹된** 롤백은 병합하지 않는다 — 롤백은 상태 상대적이라 멱등이 아니고,
    /// 게이트 대기 창은 무상한이라 "같은 요청"이라는 근거가 성립하지 않는다.
    /// 이 항목이 없으면 제외를 양 경로에 적용한 구현이 나머지 술어를 전부 통과하면서
    /// 더블클릭 롤백을 두 번 실행시킨다(두 종료 코드가 모두 0이라 무신호).
    @Test func parkedRollbacksBothExecute() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.rollbackDelay = .milliseconds(300) }
        let coord = try makeCoordinator(mech, vault: try makeVault(),
                                        config: CoordinatorConfig(debounceWindow: .zero))
        let first = coord.submit(rollback())
        try await Task.sleep(for: .milliseconds(100))   // 첫 롤백이 게이트를 쥔 상태
        let second = coord.submit(rollback())
        _ = await first.outcome
        _ = await second.outcome

        #expect(mech.read { $0.rollbackCount } == 2)
    }

    /// CLI(runBlocking)는 축약 대상이 아니다 — 명시적 변형이 무동작 exit 0이 되면 계약이 뚫린다.
    @Test func runBlockingIsNeverCoalesced() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(250) }
        let coord = try makeCoordinator(mech, vault: try makeVault(),
                                        config: CoordinatorConfig(debounceWindow: .seconds(5)))
        let queued = coord.submit(rebind(.cc, "b"))
        try await Task.sleep(for: .milliseconds(80))
        let cli = await coord.runBlocking(rebind(.cc, "b"))
        _ = await queued.outcome

        if case .debounced = cli { Issue.record("CLI 변형이 축약됐다: \(cli)") }
        #expect(mech.read { $0.applyCount } == 2)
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
}
