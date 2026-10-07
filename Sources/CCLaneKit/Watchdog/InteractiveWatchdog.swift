import Foundation
import os

/// watchdog 의 세 임계. 조립이 조정자와 같은 `CoordinatorConfig` 로 만들어 어긋난 짝이 생기지 않는다.
struct WatchdogThresholds: Sendable, Equatable {
    /// W1: 같은 미러 토큰이 이만큼 이어지면 멈춘 변형이다. 조정자 자신의 봉인 상한에 여유 30초를 더한다.
    let mutation: Duration
    /// W3: 같은 틱이 이만큼 돌면 멈춘 틱이다.
    let tick: Duration
    /// 「진전 없는 대기」: pending 이 있는데 미러가 비어 있는 시간.
    let start: Duration

    init(config: CoordinatorConfig, schedulerPeriod: Duration) {
        mutation = config.stuckDeadline + config.rollbackBudget + .seconds(30)
        tick = max(.seconds(120), schedulerPeriod * 4)
        start = .seconds(10)
    }

    init(mutation: Duration, tick: Duration, start: Duration) {
        self.mutation = mutation
        self.tick = tick
        self.start = start
    }
}

/// 대화형 레인의 watchdog.
///
/// 자기 직렬 큐의 `DispatchSourceTimer` 에서 돌고 잠금만 잡는다. 조정자의 격리 상태에 들어가지 않고
/// 잠금 기반 시계 미러만 읽으므로, 멈춘 변형 뒤에 함께 멈추지 않는다. 지속 시간은 모두 잠자는 동안
/// 멈추는 시계로 잰다 — 벽시계 나이는 잠을 멈춤으로 읽고, 벽시계가 뒤로 가면 깨진다.
final class InteractiveWatchdog: Sendable {
    private struct Observed: Sendable {
        /// W1: 지금 보고 있는 미러 토큰과 그것을 처음 본 시각.
        var mirrorToken: Date?
        var mirrorSince: Duration = .zero
        /// W3: 래치를 건 틱 번호.
        var stalledTickSeq: Int64?
        /// 「진전 없는 대기」: 지금 보고 있는 pending 과 그 조건이 선 시각.
        var stallPending: PendingID?
        var stallSince: Duration?
        var stallReported: Set<PendingID> = []
    }

    private let clock: MutationClock
    private let thresholds: WatchdogThresholds
    private let gate: SafeIdleGate
    private let heartbeat: TickHeartbeat
    private let notices: NoticeGate
    private let audit: any AuditLogWriting
    private let clocks: any SchedulerClocks
    private let period: Duration
    private let queue = DispatchQueue(label: "cc-lane.watchdog")
    private let observed = OSAllocatedUnfairLock(initialState: Observed())
    private let timer = OSAllocatedUnfairLock<(any DispatchSourceTimer)?>(uncheckedState: nil)

    init(clock: MutationClock, thresholds: WatchdogThresholds, gate: SafeIdleGate, heartbeat: TickHeartbeat,
         notices: NoticeGate, audit: any AuditLogWriting, clocks: any SchedulerClocks,
         period: Duration = .seconds(5)) {
        self.clock = clock
        self.thresholds = thresholds
        self.gate = gate
        self.heartbeat = heartbeat
        self.notices = notices
        self.audit = audit
        self.clocks = clocks
        self.period = period
    }

    /// 타이머를 건다. 주기 5초, 리웨이 1초. 이미 걸려 있으면 아무것도 하지 않는다.
    ///
    /// 핸들러 클로저를 여기, 격리되지 않은 코드에서 만든다. 메인 격리를 물려받은 클로저는 백그라운드
    /// 큐의 첫 발화에서 트랩한다.
    func start() {
        timer.withLockUnchecked { current in
            guard current == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            let interval = DispatchTimeInterval.nanoseconds(Int(period.schedulerSeconds * 1_000_000_000))
            source.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(1))
            source.setEventHandler { [weak self] in self?.check() }
            source.resume()
            current = source
        }
    }

    func stop() {
        timer.withLockUnchecked { current in
            current?.cancel()
            current = nil
        }
    }

    /// 한 패스. 잠금만 잡고, 파일과 감사 쓰기는 래치의 io 큐로 보낸다.
    func check() {
        let now = clocks.suspending()
        checkStuckMutation(now: now)
        checkStalledTick(now: now)
        checkPendingStall(now: now)
        gate.reconcile()
    }

    // MARK: - W1

    private func checkStuckMutation(now: Duration) {
        let token = clock.inFlightSince()
        let (ended, since): (Date?, Duration) = observed.withLock { o in
            var ended: Date?
            if o.mirrorToken != token {
                ended = o.mirrorToken
                o.mirrorToken = token
                o.mirrorSince = now
            }
            return (ended, o.mirrorSince)
        }
        if let ended { gate.evidenceEnded(evidenceKey: Self.stuckKey(ended)) }
        guard let token, now - since >= thresholds.mutation else { return }
        let target = gate.pendingSubmission()?.target
        gate.engage(.stuckMutation, evidenceKey: Self.stuckKey(token),
                    detail: LatchDetail(inFlightSince: token.timeIntervalSince1970, pendingTarget: target))
    }

    static func stuckKey(_ token: Date) -> String {
        "stuck_mutation:\(token.timeIntervalSince1970)"
    }

    // MARK: - W3

    private func checkStalledTick(now: Duration) {
        let beat = heartbeat.current()
        let previous: Int64? = observed.withLock { o in
            let previous = o.stalledTickSeq
            if previous != nil && previous != beat?.seq { o.stalledTickSeq = nil }
            return previous
        }
        if let previous, previous != beat?.seq {
            gate.evidenceEnded(evidenceKey: Self.tickKey(previous))
        }
        guard let beat, now - beat.startedAt >= thresholds.tick else { return }
        observed.withLock { $0.stalledTickSeq = beat.seq }
        gate.engage(.stalledTick, evidenceKey: Self.tickKey(beat.seq), detail: LatchDetail(tickSeq: beat.seq))
    }

    static func tickKey(_ seq: Int64) -> String { "stalled_tick:\(seq)" }

    // MARK: - 진전 없는 대기

    /// pending 이 있는데 미러가 비어 있다. 받아들였으나 시작하지 않았거나, 끝났으나 결과가 오지 않았다.
    /// 래치하지 않고 pending id 마다 감사 행 하나와 배너 하나를 남긴다.
    private func checkPendingStall(now: Duration) {
        let pending = gate.pendingSubmission()
        let mirrorEmpty = clock.inFlightSince() == nil
        let report: PendingSubmission? = observed.withLock { o in
            guard let pending, mirrorEmpty else {
                o.stallPending = nil
                o.stallSince = nil
                return nil
            }
            if o.stallPending != pending.id {
                o.stallPending = pending.id
                o.stallSince = now
            }
            guard let since = o.stallSince, now - since >= thresholds.start,
                  !o.stallReported.contains(pending.id) else { return nil }
            o.stallReported.insert(pending.id)
            return pending
        }
        guard let report else { return }
        gate.appendAudit(AuditEvent(event: "scheduler_pending_stalled", actor: .watchdog,
                                    fields: ["target": .string(report.target),
                                             "handle": .string(report.handleID.uuidString),
                                             "stalled_s": .double(thresholds.start.schedulerSeconds)]))
        notices.post(.pendingStalled(target: report.target))
    }
}
