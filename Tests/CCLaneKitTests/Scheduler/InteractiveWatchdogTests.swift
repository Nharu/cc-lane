import Testing
import Foundation
import Darwin
@testable import CCLaneKit

/// 손으로 나아가게 하는 세 시계. 잠자기는 벽시계·continuous 만 뛰고 suspending 이 평평한 것으로 흉내 낸다.
final class SteppedSchedulerClocks: SchedulerClocks, @unchecked Sendable {
    private let lock = NSLock()
    private var wallNow = Date(timeIntervalSince1970: 1_700_000_000)
    private var suspendingNow: Duration = .zero
    private var continuousNow: Duration = .zero

    func wall() -> Date { lock.lock(); defer { lock.unlock() }; return wallNow }
    func suspending() -> Duration { lock.lock(); defer { lock.unlock() }; return suspendingNow }
    func continuous() -> Duration { lock.lock(); defer { lock.unlock() }; return continuousNow }

    func advance(wall: Double, suspending: Double, continuous: Double) {
        lock.lock()
        wallNow = wallNow.addingTimeInterval(wall)
        suspendingNow += .milliseconds(Int64((suspending * 1000).rounded()))
        continuousNow += .milliseconds(Int64((continuous * 1000).rounded()))
        lock.unlock()
    }

    /// 깨어 있는 시간. 세 시계가 함께 나아간다.
    func awake(_ seconds: Double) { advance(wall: seconds, suspending: seconds, continuous: seconds) }
}

@Suite(.offPool) struct InteractiveWatchdogTests {
    private let trash = FixtureTrash()

    private struct Rig {
        let clock: MutationClock
        let clocks: SteppedSchedulerClocks
        let gate: SafeIdleGate
        let heartbeat: TickHeartbeat
        let sink: RecordingNoticeSink
        let audit: InMemoryAuditLog
        let io: ManualLatchIO
        let watchdog: InteractiveWatchdog

        func check() {
            watchdog.check()
            io.drain()
        }

        var latchedKind: LatchKind? {
            if case .engaged(let incident, _, _) = gate.state { return incident.kind }
            return nil
        }
    }

    private func makeVault() throws -> URL {
        let vault = testTemporaryRoot.appendingPathComponent("cc-lane-watchdog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        trash.track(vault)
        return vault
    }

    private func makeRig(clock: MutationClock = MutationClock(), vault: URL? = nil,
                         thresholds: WatchdogThresholds = WatchdogThresholds(mutation: .seconds(100), tick: .seconds(120),
                                                                             start: .seconds(10))) throws -> Rig {
        let root = try vault ?? makeVault()
        let store = SafeIdleLatchStore(paths: SchedulerPaths(vaultRoot: root),
                                       writeData: { data, url in try data.write(to: url, options: .atomic) })
        let sink = RecordingNoticeSink()
        let notices = NoticeGate(sink: sink)
        let audit = InMemoryAuditLog()
        let io = ManualLatchIO()
        let gate = SafeIdleGate.load(store: store, audit: audit, notices: notices,
                                     now: { Date(timeIntervalSince1970: 1_700_000_000) }, io: io)
        let clocks = SteppedSchedulerClocks()
        let heartbeat = TickHeartbeat()
        let watchdog = InteractiveWatchdog(clock: clock, thresholds: thresholds, gate: gate, heartbeat: heartbeat,
                                           notices: notices, audit: audit, clocks: clocks)
        return Rig(clock: clock, clocks: clocks, gate: gate, heartbeat: heartbeat, sink: sink, audit: audit,
                   io: io, watchdog: watchdog)
    }

    private func makeCoordinator(vault: URL, mechanism: FakeMutationMechanism,
                                 config: CoordinatorConfig = CoordinatorConfig(debounceWindow: .zero)) throws -> MutationCoordinator {
        MutationCoordinator(vaultDirectory: vault,
                            laneLock: try LaneLock(vaultDirectory: vault),
                            mechanism: mechanism,
                            childSpawner: NoopChildSpawner(),
                            audit: InMemoryAuditLog(),
                            sidecarWriter: InMemoryAtomicWriter(),
                            config: config)
    }

    private func rebind(_ target: String) -> MutationRequest {
        MutationRequest(intent: .rebind(lane: .cc, targetSlug: target),
                        precondition: .none, actor: .scheduler, coalescingKey: .rebind(.cc))
    }

    // MARK: - 임계

    @Test func thresholdsDeriveFromCoordinatorConfig() {
        let config = CoordinatorConfig()
        let derived = WatchdogThresholds(config: config, schedulerPeriod: .seconds(5))
        #expect(derived.mutation == config.stuckDeadline + config.rollbackBudget + .seconds(30))
        #expect(derived.mutation == .seconds(100))
        #expect(derived.tick == .seconds(120))
        #expect(derived.start == .seconds(10))
        #expect(WatchdogThresholds(config: config, schedulerPeriod: .seconds(60)).tick == .seconds(240))
    }

    // MARK: - W1

    @Test func stuckMutationBoundaryIsHundredSeconds() throws {
        let rig = try makeRig()
        rig.clock.markStarted(Date(timeIntervalSince1970: 1_699_999_000))
        rig.check()
        rig.clocks.awake(99)
        rig.check()
        #expect(rig.gate.state == .clear)
        rig.clocks.awake(1)
        rig.check()
        #expect(rig.latchedKind == .stuckMutation)
        let row = try #require(rig.audit.last(event: "scheduler_safe_idle_latched"))
        #expect(row.fields["evidence_key"] == .string("stuck_mutation:1699999000.0"))
    }

    @Test func newMirrorTokenRestartsTheCount() throws {
        let rig = try makeRig()
        rig.clock.markStarted(Date(timeIntervalSince1970: 1_699_999_000))
        rig.check()
        rig.clocks.awake(60)
        rig.check()
        rig.clock.markStarted(Date(timeIntervalSince1970: 1_699_999_500))
        rig.check()
        rig.clocks.awake(60)
        rig.check()
        #expect(rig.gate.state == .clear)
        rig.clocks.awake(40)
        rig.check()
        #expect(rig.latchedKind == .stuckMutation)
    }

    @Test func emptyMirrorNeverLatches() throws {
        let rig = try makeRig()
        rig.check()
        rig.clocks.awake(10_000)
        rig.check()
        #expect(rig.gate.state == .clear)
    }

    @Test func tokenChangeEndsStuckEvidence() throws {
        let rig = try makeRig()
        rig.clock.markStarted(Date(timeIntervalSince1970: 1_699_999_000))
        rig.check()
        rig.clocks.awake(100)
        rig.check()
        guard case .engaged(_, true, _) = rig.gate.state else {
            Issue.record("멈춘 변형은 같은 토큰이 있는 동안 ongoingHere 여야 한다")
            return
        }
        rig.clock.markFinished()
        rig.check()
        guard case .engaged(_, false, _) = rig.gate.state else {
            Issue.record("토큰이 사라지면 ongoingHere 가 내려가야 한다")
            return
        }
    }

    /// R2: 잠자기는 suspending 시계가 평평하므로 W1 의 지속에 들어가지 않는다.
    @Test func simulatedSleepDoesNotLatchButAwakeTimeDoes() throws {
        let asleep = try makeRig()
        asleep.clock.markStarted(Date(timeIntervalSince1970: 1_699_999_000))
        asleep.check()
        asleep.clocks.advance(wall: 600, suspending: 0, continuous: 600)
        asleep.check()
        #expect(asleep.gate.state == .clear)

        let awake = try makeRig()
        awake.clock.markStarted(Date(timeIntervalSince1970: 1_699_999_000))
        awake.check()
        awake.clocks.advance(wall: 101, suspending: 101, continuous: 101)
        awake.check()
        #expect(awake.latchedKind == .stuckMutation)
    }

    // MARK: - W3

    @Test func stalledTickBoundaryIsHundredTwentySeconds() throws {
        let rig = try makeRig()
        let seq = rig.heartbeat.begin(at: rig.clocks.suspending())
        rig.clocks.awake(119)
        rig.check()
        #expect(rig.gate.state == .clear)
        rig.clocks.awake(1)
        rig.check()
        #expect(rig.latchedKind == .stalledTick)
        guard case .engaged(_, true, _) = rig.gate.state else {
            Issue.record("멈춘 틱은 같은 틱이 도는 동안 ongoingHere 여야 한다")
            return
        }
        rig.heartbeat.end(seq)
        rig.check()
        guard case .engaged(_, false, _) = rig.gate.state else {
            Issue.record("틱이 끝나면 ongoingHere 가 내려가야 한다")
            return
        }
    }

    @Test func completedTicksNeverLatch() throws {
        let rig = try makeRig()
        for _ in 0..<50 {
            let seq = rig.heartbeat.begin(at: rig.clocks.suspending())
            rig.clocks.awake(5)
            rig.check()
            rig.heartbeat.end(seq)
        }
        #expect(rig.gate.state == .clear)
        #expect(rig.heartbeat.completedTicks == 50)
    }

    // MARK: - 진전 없는 대기

    /// 받아들인 제출이 끝났는데 결과가 오지 않는다. 10초 뒤 감사 행 하나와 배너 하나, 래치 없음.
    @Test func pendingWithEmptyMirrorReportsOnceAfterTenSeconds() async throws {
        let vault = try makeVault()
        let rig = try makeRig(vault: vault)
        let coordinator = try makeCoordinator(vault: vault, mechanism: FakeMutationMechanism())
        let handle = coordinator.submit(rebind("slug-b"))
        let sink = OutcomeSink()
        OffPool.observe { sink.set(await handle.outcome) }
        #expect(await sink.wait(upTo: 8) != nil)
        #expect(coordinator.clock.inFlightSince() == nil)
        let admission = rig.gate.admit { .submitted(handle, target: "slug-b") }
        guard case .submitted = admission else {
            Issue.record("전제 불성립: 게이트가 제출을 받지 않았다(\(admission))")
            return
        }
        rig.check()
        rig.clocks.awake(9.9)
        rig.check()
        #expect(rig.audit.last(event: "scheduler_pending_stalled") == nil)
        rig.clocks.awake(0.1)
        rig.check()
        rig.clocks.awake(30)
        rig.check()
        #expect(rig.audit.recorded().filter { $0.event == "scheduler_pending_stalled" }.count == 1)
        #expect(rig.sink.recorded() == [.pendingStalled(target: "slug-b")])
        #expect(rig.gate.state == .clear)
    }

    // MARK: - R17

    /// 다른 쪽이 레인 락을 쥔 동안의 변형은 예산 안에 `.lockHeldByOtherProcess` 로 끝나고 미러를 지운다.
    /// 그래서 W1 에 닿지 않는다.
    ///
    /// flock 은 열린 파일 기술마다 걸리므로, 같은 프로세스에서 락 파일을 따로 열어도 경합한다. 가짜
    /// 시계는 실제로 흐른 시간만큼만 나아가게 한다.
    @Test func otherHolderOfLaneLockNeverReachesW1() async throws {
        let vault = try makeVault()
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(fd >= 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)

        let config = CoordinatorConfig(debounceWindow: .zero)
        #expect(config.lockAcquireBudget == .seconds(5))
        let coordinator = try makeCoordinator(vault: vault, mechanism: FakeMutationMechanism(), config: config)
        let rig = try makeRig(clock: coordinator.clock, vault: vault,
                              thresholds: WatchdogThresholds(config: config, schedulerPeriod: .seconds(5)))
        let handle = coordinator.submit(rebind("slug-b"))
        let sink = OutcomeSink()
        OffPool.observe { sink.set(await handle.outcome) }

        var seenInFlight = false
        var last = Date()
        let deadline = last.addingTimeInterval(10)
        while sink.value == nil, Date() < deadline {
            await OffPool.pause(.milliseconds(100))
            let now = Date()
            rig.clocks.awake(now.timeIntervalSince(last))
            last = now
            if coordinator.clock.inFlightSince() != nil { seenInFlight = true }
            rig.check()
        }
        let outcome = try #require(sink.value)
        guard case .fault(.lockHeldByOtherProcess) = outcome else {
            Issue.record("결과가 lockHeldByOtherProcess 가 아니다: \(outcome)")
            return
        }
        #expect(seenInFlight, "락 대기 동안 미러가 켜지지 않았다")
        #expect(coordinator.clock.inFlightSince() == nil)
        rig.clocks.awake(1000)
        rig.check()
        #expect(rig.gate.state == .clear)
        #expect(rig.sink.recorded().isEmpty)
    }
}
