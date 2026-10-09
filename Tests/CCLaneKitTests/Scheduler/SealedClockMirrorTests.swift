import Testing
import Foundation
@testable import CCLaneKit

/// 실제 조정자 위에서 미러와 래치가 만나는 두 경우.
///
/// 봉인은 미러를 지우지 않으므로 watchdog 이 결과(`sealed_outcome`)와 미러(`stuck_mutation`)를 둘 다
/// 본다. 상태를 모르는 롤백 실패는 미러를 지우므로 watchdog 은 보지 못하고 결과로만 래치된다.
@Suite(.offPool) struct SealedClockMirrorTests {
    private let trash = FixtureTrash()

    private struct InjectedFailure: Error {}

    private func makeCoordinator(_ mechanism: FakeMutationMechanism, config: CoordinatorConfig,
                                 spawner: any ChildProcessSpawning) throws -> MutationCoordinator {
        let vault = testTemporaryRoot.appendingPathComponent("cc-lane-sealed-mirror-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        trash.track(vault)
        return MutationCoordinator(vaultDirectory: vault,
                                   laneLock: try LaneLock(vaultDirectory: vault),
                                   mechanism: mechanism,
                                   childSpawner: spawner,
                                   audit: InMemoryAuditLog(),
                                   sidecarWriter: InMemoryAtomicWriter(),
                                   config: config)
    }

    private func makeWatchdog(clock: MutationClock, config: CoordinatorConfig)
        throws -> (gate: SafeIdleGate, watchdog: InteractiveWatchdog, clocks: SteppedSchedulerClocks,
                   sink: RecordingNoticeSink, io: ManualLatchIO) {
        let vault = testTemporaryRoot.appendingPathComponent("cc-lane-sealed-latch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        trash.track(vault)
        let sink = RecordingNoticeSink()
        let notices = NoticeGate(sink: sink)
        let audit = InMemoryAuditLog()
        let io = ManualLatchIO()
        let gate = SafeIdleGate.load(store: SafeIdleLatchStore(paths: SchedulerPaths(vaultRoot: vault),
                                                               writeData: { data, url in try data.write(to: url, options: .atomic) }),
                                     audit: audit, notices: notices, now: Date.init, io: io)
        let clocks = SteppedSchedulerClocks()
        let watchdog = InteractiveWatchdog(clock: clock,
                                           thresholds: WatchdogThresholds(config: config, schedulerPeriod: .seconds(5)),
                                           gate: gate, heartbeat: TickHeartbeat(), notices: notices, audit: audit,
                                           clocks: clocks)
        return (gate, watchdog, clocks, sink, io)
    }

    private func rebind() -> MutationRequest {
        MutationRequest(intent: .rebind(lane: .cc, targetSlug: "slug-b"), precondition: .none,
                        actor: .scheduler, coalescingKey: .rebind(.cc))
    }

    private func kind(_ gate: SafeIdleGate) -> LatchKind? {
        if case .engaged(let incident, _, _) = gate.state { return incident.kind }
        return nil
    }

    @Test func sealedOutcomeKeepsMirrorAndWatchdogLatchesBoth() async throws {
        let mechanism = FakeMutationMechanism()
        mechanism.configure { $0.spawnsDuringApply = true }
        let spawner = BlockingChildSpawner(pid: 31337, block: .seconds(30))
        defer { spawner.record.release() }
        let config = CoordinatorConfig(stuckDeadline: .seconds(3))
        let coordinator = try makeCoordinator(mechanism, config: config, spawner: spawner)
        let rig = try makeWatchdog(clock: coordinator.clock, config: config)

        let handle = coordinator.submit(rebind())
        let admission = rig.gate.admit { .submitted(handle, target: "slug-b") }
        guard case .submitted(_, let pending) = admission else {
            Issue.record("전제 불성립: 게이트가 제출을 받지 않았다")
            return
        }
        let sink = OutcomeSink()
        OffPool.observe { sink.set(await handle.outcome) }
        let outcome = try #require(await sink.wait(upTo: 20))
        guard case .fault(.unreapableChildLockRetained) = outcome else {
            Issue.record("전제 불성립: 봉인되지 않았다(\(outcome))")
            return
        }
        #expect(coordinator.clock.inFlightSince() != nil)

        rig.gate.complete(pending, outcome)
        rig.io.drain()
        #expect(kind(rig.gate) == .sealedOutcome)
        #expect(rig.gate.pendingSubmission() == nil)

        rig.watchdog.check()
        rig.clocks.awake((config.stuckDeadline + config.rollbackBudget + .seconds(30)).schedulerSeconds)
        rig.watchdog.check()
        rig.io.drain()
        #expect(kind(rig.gate) == .stuckMutation)
        let latched = rig.sink.recorded().compactMap { notice -> LatchKind? in
            if case .latched(_, let kind) = notice { return kind }
            return nil
        }
        #expect(latched == [.sealedOutcome, .stuckMutation])
    }

    @Test func stateUnknownClearsMirrorSoOnlyReportLatches() async throws {
        let mechanism = FakeMutationMechanism()
        mechanism.configure {
            $0.applyError = InjectedFailure()
            $0.rollbackError = InjectedFailure()
        }
        let config = CoordinatorConfig(debounceWindow: .zero)
        let coordinator = try makeCoordinator(mechanism, config: config, spawner: NoopChildSpawner())
        let rig = try makeWatchdog(clock: coordinator.clock, config: config)

        let outcome = await coordinator.runBlocking(rebind())
        guard case .fault(.rollbackFailedStateUnknown) = outcome else {
            Issue.record("전제 불성립: 상태를 모르는 롤백 실패가 아니다(\(outcome))")
            return
        }
        #expect(coordinator.clock.inFlightSince() == nil)

        rig.watchdog.check()
        rig.clocks.awake(1000)
        rig.watchdog.check()
        rig.io.drain()
        #expect(rig.gate.state == .clear)

        rig.gate.report(outcome, from: .menubar)
        rig.io.drain()
        #expect(kind(rig.gate) == .rollbackStateUnknown)
    }
}
