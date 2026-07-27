import Testing
import Foundation
import CCLaneKit

private struct BoomError: Error {}

@Suite struct MutationCoordinatorTests {
    private func makeCoordinator(_ mechanism: FakeMutationMechanism,
                                 config: CoordinatorConfig = .init(),
                                 spawner: any ChildProcessSpawning = NoopChildSpawner()) throws -> MutationCoordinator {
        let vault = FileManager.default.temporaryDirectory.appendingPathComponent("cc-lane-coord-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let lock = try LaneLock(vaultDirectory: vault)
        return MutationCoordinator(vaultDirectory: vault,
                                   laneLock: lock,
                                   mechanism: mechanism,
                                   childSpawner: spawner,
                                   audit: InMemoryAuditLog(),
                                   sidecarWriter: InMemoryAtomicWriter(),
                                   config: config)
    }

    private func rebind(_ slug: String) -> MutationRequest {
        MutationRequest(intent: .rebind(lane: .cc, targetSlug: slug), precondition: .none, actor: .menubar, coalescingKey: .rebind(.cc))
    }

    @Test func submitAppliesRebindAndReturnsImmediately() async throws {
        let mech = FakeMutationMechanism()
        let binding = LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2)
        mech.configure { $0.applyResult = .rebound(binding) }
        let coord = try makeCoordinator(mech)

        let start = Date()
        let handle = coord.submit(rebind("b"))
        #expect(Date().timeIntervalSince(start) < 0.5)   // submit은 즉시 반환
        #expect(await handle.outcome == .applied(binding))
    }

    @Test func runBlockingAppliesRebind() async throws {
        let mech = FakeMutationMechanism()
        let binding = LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2)
        mech.configure { $0.applyResult = .rebound(binding) }
        let coord = try makeCoordinator(mech)
        #expect(await coord.runBlocking(rebind("b")) == .applied(binding))
    }

    /// CAS drop-on-stale: precondition 불일치 시 apply를 결코 호출하지 않는다(진짜 CAS).
    @Test func casDropOnStaleSkipsApply() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.observation = LaneObservation(lane: .cc, boundSlug: "a", boundAccountUuid: "u", laneGeneration: 5) }
        let coord = try makeCoordinator(mech)
        let request = MutationRequest(intent: .rebind(lane: .cc, targetSlug: "b"),
                                      precondition: .expect(slug: "a", generation: 1),
                                      actor: .scheduler, coalescingKey: .rebind(.cc))
        let outcome = await coord.runBlocking(request)
        guard case .droppedPreconditionMismatch = outcome else { Issue.record("expected dropped, got \(outcome)"); return }
        #expect(mech.read { $0.applyCount } == 0)
        #expect(mech.read { $0.observeCount } == 1)
    }

    @Test func refreshSucceedsWithoutObserve() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyResult = .refreshed(slug: "acct") }
        let coord = try makeCoordinator(mech)
        let request = MutationRequest(intent: .refresh(slug: "acct"), precondition: .none, actor: .keepWarm, coalescingKey: .refresh(slug: "acct"))
        #expect(await coord.runBlocking(request) == .refreshed(slug: "acct"))
        #expect(mech.read { $0.observeCount } == 0)   // refresh는 laneless라 observe 미호출
    }

    @Test func userRollbackBypassesApplyAndReportsUserRequested() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.rollback = RollbackReport(lane: .cc, restoredGeneration: 7, reason: .verifyFailed) }
        let coord = try makeCoordinator(mech)
        let request = MutationRequest(intent: .rollback(lane: .cc), precondition: .none, actor: .cli, coalescingKey: .rollback(.cc))
        #expect(await coord.runBlocking(request) == .rolledBack(RollbackReport(lane: .cc, restoredGeneration: 7, reason: .userRequested)))
        #expect(mech.read { $0.applyCount } == 0)
    }

    @Test func verifyFailureTriggersAutoRollback() async throws {
        let mech = FakeMutationMechanism()
        mech.configure {
            $0.applyResult = .rebound(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2))
            $0.verifyError = BoomError()
            $0.rollback = RollbackReport(lane: .cc, restoredGeneration: 1, reason: .verifyFailed)
        }
        let coord = try makeCoordinator(mech)
        #expect(await coord.runBlocking(rebind("b")) == .autoRolledBack(RollbackReport(lane: .cc, restoredGeneration: 1, reason: .verifyFailed)))
        #expect(mech.read { $0.rollbackCount } == 1)
    }

    @Test func rollbackLaneDriftedSurfacesExitThree() async throws {
        let mech = FakeMutationMechanism()
        let drift = LaneDriftReport(lane: .cc, expectedPostAccountUuid: "e", liveAccountUuid: "l", expectedGenerationAfter: 2, liveLaneGeneration: 3)
        mech.configure {
            $0.applyResult = .rebound(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2))
            $0.verifyError = BoomError()
            $0.rollbackError = MutationFault.rollbackRefusedLaneDrifted(drift)
        }
        let coord = try makeCoordinator(mech)
        let outcome = await coord.runBlocking(rebind("b"))
        #expect(outcome == .fault(.rollbackRefusedLaneDrifted(drift)))
        #expect(ProcessExitCode.code(for: outcome) == 3)
    }

    /// stuck-holder: apply가 stuckDeadline을 넘으면 락 보유 + .unreapableChildLockRetained,
    /// 이후 변형은 즉시 .lockHeldByStuckHolder로 거부.
    /// 페이크가 취소에 응답하지 않으므로 이 도달은 "취소가 스텝을 끊어서"가 아니라
    /// 진짜 데드라인 유기로 일어난다.
    @Test func stuckHolderRetainsLockThenRejectsSubsequent() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .seconds(2) }
        let coord = try makeCoordinator(mech, config: CoordinatorConfig(stuckDeadline: .milliseconds(50)))

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.unreapableChildLockRetained) = outcome else { Issue.record("expected unreapable, got \(outcome)"); return }
        #expect(await coord.runBlocking(rebind("c")) == .fault(.lockHeldByStuckHolder))
    }

    /// 유기 시점에 in-flight였던 자식의 실 pid가 보고된다(구조적 0 탈출).
    /// mechanism이 spawn seam을 통과한 채 블록돼 있으므로 tracker에 pid가 남아 있다.
    @Test func stuckReportCarriesLiveChildPid() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.spawnsDuringApply = true }
        let coord = try makeCoordinator(mech,
                                        config: CoordinatorConfig(stuckDeadline: .milliseconds(50)),
                                        spawner: BlockingChildSpawner(pid: 4242, block: .seconds(2)))

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.unreapableChildLockRetained(let report)) = outcome else {
            Issue.record("expected unreapable, got \(outcome)"); return
        }
        #expect(report.childPid == 4242)
        #expect(report.childPid != 0)
    }

    /// 자식이 없는 상태로 유기되면 0을 싣되, 그 0은 "in-flight 자식 없음"을 뜻한다.
    @Test func stuckReportCarriesZeroWhenNoChildInFlight() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .seconds(2) }   // spawn seam을 통과하지 않는다
        let coord = try makeCoordinator(mech, config: CoordinatorConfig(stuckDeadline: .milliseconds(50)))

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.unreapableChildLockRetained(let report)) = outcome else {
            Issue.record("expected unreapable, got \(outcome)"); return
        }
        #expect(report.childPid == 0)
    }

    /// 유기된 스텝은 취소되지 않고 뒤늦게 완주한다 — 데드라인 반환 시점에는 미완료였다가
    /// 지연을 다 소모한 뒤 완료 카운트가 오른다. 이것이 "보유가 곧 안전장치"의 전제다.
    @Test func abandonedStepCompletesLate() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(600) }
        let coord = try makeCoordinator(mech, config: CoordinatorConfig(stuckDeadline: .milliseconds(50)))

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.unreapableChildLockRetained) = outcome else { Issue.record("expected unreapable, got \(outcome)"); return }
        // 데드라인 반환 시점에는 아직 완주 전
        #expect(mech.read { $0.applyCompletedCount } == 0)

        // 지연을 다 소모할 시간을 준 뒤에는 완주해 있어야 한다(취소되지 않았다는 증거)
        var completed = 0
        for _ in 0..<200 {
            completed = mech.read { $0.applyCompletedCount }
            if completed > 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(completed == 1)
    }

    /// 종료/watchdog 계약: 변형 in-flight 동안 out-of-actor clock 미러가 non-blocking으로 non-nil.
    @Test func clockReportsInFlightDuringMutation() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(300) }
        let coord = try makeCoordinator(mech)
        let handle = coord.submit(rebind("b"))
        try await Task.sleep(for: .milliseconds(100))
        #expect(coord.clock.inFlightSince() != nil)
        _ = await handle.outcome
        #expect(coord.clock.inFlightSince() == nil)
    }

    /// 디바운스: 창 안 중복 submit은 첫 요청으로 coalesce.
    @Test func rapidDuplicateSubmitDebounces() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(300) }
        let coord = try makeCoordinator(mech, config: CoordinatorConfig(debounceWindow: .seconds(5)))
        let first = coord.submit(rebind("b"))
        try await Task.sleep(for: .milliseconds(60))   // 첫 요청이 디바운스 원장에 기록될 시간
        let second = coord.submit(rebind("b"))
        let outcome = await second.outcome
        guard case .debounced(let coalescedInto) = outcome else { Issue.record("expected debounced, got \(outcome)"); return }
        #expect(coalescedInto == first.id)
        _ = await first.outcome
    }
}
