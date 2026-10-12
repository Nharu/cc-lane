import Foundation
import os

/// 결과 하나의 스케줄러 처분. 감사 행의 `disposition` 값이다.
enum OutcomeDisposition: String, Sendable, Equatable {
    case swapped
    /// 조용한 보류. 다음 읽기가 바인딩을 다시 본다.
    case quiet
    case rolledBack = "rolled_back"
    /// `.rebind` 에서 생길 수 없는 결과다. 그 가정이 깨졌다는 뜻이라 감사로 드러낸다.
    case unexpected
    /// 래치가 처리한다.
    case latched
    case drifted
    case borrowHold = "borrow_hold"
    case lockContended = "lock_contended"
    case refused
}

/// 대화형 레인 `cc` 의 스케줄러.
///
/// actor 가 아니다. 상태는 잠금 뒤에 있고, 자기 직렬 큐의 타이머(30초, 리웨이 10초)에서 틱을 동기로
/// 돈다. 디스패치 소스 핸들러는 자신과 겹치지 않으므로 틱도 겹치지 않는다. 결과는 틱 밖의 태스크가
/// 기다리고, 처리는 다시 이 큐에서 한다 — 봉투를 쓰는 것은 이 큐뿐이다.
///
/// 유휴 틱은 봉투를 쓰지 않고 B단계(임대 표·센서스)를 읽지 않는다. 쓰기는 선기록·결과·바인딩 변화·
/// 알림처럼 상태가 바뀔 때만 한다.
final class InteractiveScheduler: Sendable {
    static let period: Duration = .seconds(30)

    private struct InFlight: Sendable {
        let id: PendingID
        let plan: SwapPlan
        let at: ClockMark
    }

    private struct TickState: Sendable {
        var envelope: TimingEnvelope
        /// 디스크에 있다고 아는 봉투. `nil` 이면 모른다 — 다음 기회에 쓴다.
        var disk: TimingEnvelope?
        var wake = WakeDetector()
        var confirmation = TriggerConfirmation()
        /// 지금 이어지는 보류의 사유. 사유가 바뀔 때만 감사 행을 남긴다.
        var holdEpisode: String?
        /// 지금 이어지는 조용한 fault 의 코드.
        var faultEpisode: String?
        var inFlight: InFlight?
        var outcomeTask: Task<Void, Never>?
    }

    private let gate: SafeIdleGate
    private let facts: any SchedulerFactSource
    private let submitter: GatedRebindSubmitter
    private let store: SchedulerEnvelopeStore
    private let notices: NoticeGate
    private let audit: any AuditLogWriting
    private let heartbeat: TickHeartbeat
    private let clocks: any SchedulerClocks
    private let mutationClock: MutationClock
    private let wakeHint: WakeHint
    private let laneRoot: String
    /// 다른 프로세스의 락 보유가 이보다 오래면 배너를 한 번 낸다.
    private let longHold: Duration
    /// 제출부터 결과까지가 이보다 길면 감사 행에 `parked` 를 단다. 결정에 하중이 없다.
    private let parkedAfter: Duration
    /// 자동 스왑 스위치. `nil` 이면 늘 켜짐이다.
    private let autoSwap: AutoSwapSwitch?

    private let queue = DispatchQueue(label: "cc-lane.scheduler")
    private let state: OSAllocatedUnfairLock<TickState>
    private let timer = OSAllocatedUnfairLock<(any DispatchSourceTimer)?>(uncheckedState: nil)

    init(gate: SafeIdleGate, facts: any SchedulerFactSource, submitter: GatedRebindSubmitter,
         store: SchedulerEnvelopeStore, notices: NoticeGate, audit: any AuditLogWriting, heartbeat: TickHeartbeat,
         clocks: any SchedulerClocks, mutationClock: MutationClock, wakeHint: WakeHint, config: CoordinatorConfig,
         laneRoot: String, envelope: TimingEnvelope, envelopeOnDisk: Bool, autoSwap: AutoSwapSwitch? = nil) {
        self.gate = gate
        self.facts = facts
        self.submitter = submitter
        self.store = store
        self.notices = notices
        self.audit = audit
        self.heartbeat = heartbeat
        self.clocks = clocks
        self.mutationClock = mutationClock
        self.wakeHint = wakeHint
        self.laneRoot = laneRoot
        self.longHold = WatchdogThresholds(config: config, schedulerPeriod: Self.period).mutation
        self.parkedAfter = GatedRebindSubmitter.freshness + config.lockAcquireBudget + .seconds(10)
        self.autoSwap = autoSwap
        self.state = OSAllocatedUnfairLock(initialState: TickState(envelope: envelope,
                                                                   disk: envelopeOnDisk ? envelope : nil))
        notices.restore(envelope.noticeLedger)
    }

    // MARK: - 수명

    /// 타이머를 건다. 첫 틱은 곧바로 돈다. 이미 걸려 있으면 아무것도 하지 않는다.
    ///
    /// 핸들러 클로저를 여기, 격리되지 않은 코드에서 만든다. 메인 격리를 물려받은 클로저는 백그라운드
    /// 큐의 첫 발화에서 트랩한다.
    func start() {
        timer.withLockUnchecked { current in
            guard current == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now(), repeating: .seconds(30), leeway: .seconds(10))
            source.setEventHandler { [weak self] in self?.tick() }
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

    /// 앱의 깨어남 힌트. 무효화를 더할 뿐이다.
    func noteWake() {
        wakeHint.raise()
    }

    /// 틱 하나를 이 큐에서 돈다. 시험과 수동 구동용이다.
    func runTick() {
        queue.sync { tick() }
    }

    /// 지금 기다리는 결과가 처리될 때까지 기다린다.
    func waitForOutcome() async {
        let task = state.withLock { $0.outcomeTask }
        await task?.value
    }

    /// 큐에 쌓인 일이 끝날 때까지 기다린다.
    func drain() {
        queue.sync {}
    }

    var envelope: TimingEnvelope { state.withLock { $0.envelope } }

    // MARK: - 틱

    private func tick() {
        let seq = heartbeat.begin(at: clocks.suspending())
        defer { heartbeat.end(seq) }
        var s = state.withLock { $0 }
        defer {
            let final = s
            state.withLock { $0 = final }
        }

        let wall = clocks.wall().timeIntervalSince1970
        let now = Int64(wall.rounded(.down))
        let mark = ClockMark.read(clocks)
        if wakeHint.isRaised {
            wakeHint.clear()
            s.wake.noteWake(wall: wall)
        }
        if s.wake.observe(mark, wall: wall) { s.confirmation.reset() }

        decide(&s, now: now, wall: wall, mark: mark)

        if let ledger = notices.takeDirtyLedger() { s.envelope.noticeLedger = ledger }
        persist(&s, now: now)
    }

    private func decide(_ s: inout TickState, now: Int64, wall: Double, mark: ClockMark) {
        let latched: Bool
        if case .engaged = gate.state { latched = true } else { latched = false }
        // 제출하지 못한 선기록이 남아 있으면 먼저 지운다. 래치 중에는 남겨 둔다 — 시작할 때 판정하지
        // 못한 행은 사람이 래치를 풀 때까지 다음 시작의 증거다.
        if s.envelope.attempting != nil && s.inFlight == nil && !latched {
            let row = s.envelope.attempting
            s.envelope.attempting = nil
            do {
                try store.write(s.envelope)
                s.disk = s.envelope
            } catch {
                s.envelope.attempting = row
                hold(&s, "attempting_uncleared")
                return
            }
        }
        if latched { return hold(&s, "latched") }
        if s.inFlight != nil || gate.pendingSubmission() != nil { return hold(&s, "in_flight") }
        if mutationClock.inFlightSince() != nil { return hold(&s, "mutation_in_flight") }
        // 꺼짐이면 사실을 모으지 않는다 — 후보 판단·제출·정책 알림이 멈춘다. 봉투 쓰기는 아래 `persist` 가
        // 스위치와 무관하게 한다.
        if let autoSwap, !autoSwap.read().isEnabled { return hold(&s, "auto_swap_disabled") }

        let gathered = facts.gather(now: wall, wakeEpoch: s.wake.wakeEpoch)
        if case .bound(let bound) = gathered.policy.cc {
            s.envelope.observeBinding(slug: bound.slug, generation: bound.laneGeneration, now: now)
        }

        let decision = InteractiveSwapPolicy.evaluate(gathered.policy, envelope: s.envelope,
                                                      confirmation: &s.confirmation)
        let window: TriggerWindow?
        let candidates: [RankedCandidate]
        let from: LaneBound
        switch decision {
        case .hold(let reason, let notice, let held):
            if let notice { post(notice, window: held, now: now) }
            return hold(&s, reason.rawValue)
        case .proceed(let ranked, let bound, _, let trigger):
            window = trigger
            candidates = ranked
            from = bound
        }

        // B단계. 정책이 「진행」이라고 답했을 때만 임대 표와 센서스를 읽는다.
        let safety = facts.safety(laneRoot: BorrowGroupMember(id: from.slug, configDir: laneRoot),
                                  candidates: candidates.map { BorrowGroupMember(id: $0.id, configDir: $0.configDir) })
        let plan: SwapPlan
        switch InteractiveSwapPolicy.choose(decision, laneRoot: safety.laneRoot, candidates: safety.candidates) {
        case .hold(let reason, let notice):
            if let notice { post(notice, window: window, now: now) }
            return hold(&s, reason.rawValue)
        case .swap(let chosen):
            plan = chosen
        }

        guard case .success(let legacy) = gathered.lanes.legacy, let documentFile = gathered.lanes.ccDocumentFile else {
            return hold(&s, "legacy_undecidable")
        }
        let result = submitter.submit(plan, documentFile: documentFile, legacy: legacy, inputsAt: mark,
                                      envelope: &s.envelope, now: now)
        switch result {
        case .submitted(let handle, let id, let at):
            s.disk = s.envelope
            s.inFlight = InFlight(id: id, plan: plan, at: at)
            s.holdEpisode = nil
            audit.append(event: "scheduler_submitted", actor: .scheduler,
                         fields: ["target": .string(plan.target), "from": .string(plan.fromSlug),
                                  "lane_generation": .int(plan.laneGeneration),
                                  "trigger": .string(plan.trigger.rawValue)])
            s.outcomeTask = Task.detached { [self] in
                let outcome = await handle.outcome
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    self.queue.async {
                        self.finish(id, outcome)
                        continuation.resume()
                    }
                }
            }
        case .refusedLegacy:
            hold(&s, "legacy_refused")
        case .preWriteFailed:
            s.disk = nil
            hold(&s, "prewrite_failed")
        case .held:
            s.disk = s.envelope
            hold(&s, "latched")
        case .inFlight:
            s.disk = s.envelope
            hold(&s, "in_flight")
        case .aborted(let abort):
            s.disk = s.envelope
            hold(&s, "aborted_\(abort.rawValue)")
        }
    }

    /// 보류 하나. 사유가 바뀔 때만 감사 행을 남긴다 — 같은 사유가 이어지는 동안이 한 에피소드다.
    private func hold(_ s: inout TickState, _ reason: String) {
        guard s.holdEpisode != reason else { return }
        s.holdEpisode = reason
        audit.append(event: "scheduler_hold", actor: .scheduler, fields: ["reason": .string(reason)])
    }

    /// 「한 창에 한 번」 알림. 래치 중에는 문지기가 억제한다.
    private func post(_ notice: PolicyNotice, window: TriggerWindow?, now: Int64) {
        let noticeWindow = window.map {
            NoticeWindow(account: $0.account, kind: $0.kind.rawValue, lengthSeconds: $0.kind.lengthSeconds,
                         resetsAt: $0.resetsAt.map { Int64($0.rounded(.down)) })
        } ?? NoticeWindow(account: LaneID.cc.rawValue, kind: UsageWindowKind.fiveHour.rawValue,
                          lengthSeconds: UsageWindowKind.fiveHour.lengthSeconds, resetsAt: nil)
        switch notice {
        case .noCandidate:
            notices.postOncePerWindow(.noCandidate, name: "no_candidate", window: noticeWindow, now: now)
        case .sessionOpen:
            notices.postOncePerWindow(.sessionOpen, name: "session_open", window: noticeWindow, now: now)
        case .laneBoundToUnreserved(let slug):
            notices.postOncePerWindow(.laneBoundToUnreserved(slug: slug), name: "lane_bound_to_unreserved",
                                      window: noticeWindow, now: now)
        case .identityMismatch(let slug):
            notices.postOncePerWindow(.identityMismatch(slug: slug), name: "identity_mismatch",
                                      window: noticeWindow, now: now)
        }
    }

    private func persist(_ s: inout TickState, now: Int64) {
        guard s.disk != s.envelope else { return }
        do {
            try store.write(s.envelope)
            s.disk = s.envelope
        } catch {
            s.disk = nil
            hold(&s, "envelope_unwritable")
            notices.postOncePerWindow(.storeUnwritable, name: "store_unwritable",
                                      window: NoticeWindow(account: LaneID.cc.rawValue, kind: "envelope",
                                                           lengthSeconds: UsageWindowKind.fiveHour.lengthSeconds,
                                                           resetsAt: nil),
                                      now: now)
        }
    }

    // MARK: - 결과

    /// 결과 처리. 이 큐에서만 돈다. 래치할 결과는 게이트가 pending 을 지우기 전에 래치한다.
    private func finish(_ id: PendingID, _ outcome: MutationOutcome) {
        gate.complete(id, outcome)
        var s = state.withLock { $0 }
        guard let flight = s.inFlight, flight.id == id else { return }
        s.inFlight = nil
        s.envelope.attempting = nil
        let wall = clocks.wall()
        let now = Int64(wall.timeIntervalSince1970.rounded(.down))
        let parked = clocks.continuous() - flight.at.continuous > parkedAfter

        let disposition = dispose(outcome, plan: flight.plan, now: now, wall: wall, state: &s)
        let quietEpisode = disposition == .borrowHold || disposition == .lockContended || disposition == .refused
        let code = Self.code(outcome)
        if !quietEpisode || s.faultEpisode != code {
            audit.append(event: "scheduler_outcome", actor: .scheduler,
                         fields: ["outcome": .string(code), "target": .string(flight.plan.target),
                                  "disposition": .string(disposition.rawValue), "parked": .bool(parked)])
        }
        s.faultEpisode = quietEpisode ? code : nil
        if disposition == .unexpected {
            audit.append(event: "unexpected_outcome", actor: .scheduler,
                         fields: ["outcome": .string(code), "target": .string(flight.plan.target)])
        }

        if let ledger = notices.takeDirtyLedger() { s.envelope.noticeLedger = ledger }
        persist(&s, now: now)
        let final = s
        state.withLock { $0 = final }
    }

    /// 결과 표. `default` 를 두지 않는다 — 새 결과나 fault 가 생기면 여기서 컴파일 오류가 난다.
    private func dispose(_ outcome: MutationOutcome, plan: SwapPlan, now: Int64, wall: Date,
                         state s: inout TickState) -> OutcomeDisposition {
        switch outcome {
        case .applied(let binding):
            notices.post(.swapApplied(from: plan.fromSlug, to: binding.slug))
            s.envelope.recordSwap(from: plan.fromSlug, to: binding.slug, generation: binding.generationAfter, at: now)
            recheck(binding: binding, plan: plan)
            return .swapped
        case .droppedPreconditionMismatch:
            return .quiet
        case .autoRolledBack:
            notices.post(.swapRolledBack(target: plan.target))
            s.envelope.startCooldown(at: now)
            s.envelope.bumpTargetBackoff(plan.target, now: now)
            return .rolledBack
        case .refreshed, .rolledBack, .borrowTransitioned:
            s.envelope.bumpTargetBackoff(plan.target, now: now)
            return .unexpected
        case .fault(let fault):
            switch fault {
            case .unreapableChildLockRetained, .lockHeldByStuckHolder, .rollbackFailedStateUnknown:
                return .latched
            case .rollbackRefusedLaneDrifted:
                notices.post(.swapRefusedDrift(target: plan.target))
                s.envelope.startCooldown(at: now)
                s.envelope.sustainTargetBackoff(plan.target, now: now)
                return .drifted
            case .laneHeldByBorrow:
                s.envelope.bumpSubmitBackoff(now: now)
                return .borrowHold
            case .borrowSlotDisputed, .borrowRefused, .borrowStepFailed, .refreshFailed:
                s.envelope.bumpSubmitBackoff(now: now)
                return .unexpected
            case .lockHeldByOtherProcess(let contention):
                let code = fault.errorCode
                if s.faultEpisode != code, let contention,
                   wall.timeIntervalSince(contention.heldSince) > longHold.schedulerSeconds {
                    notices.post(.laneLockHeldLong)
                }
                s.envelope.bumpSubmitBackoff(now: now)
                return .lockContended
            case .keychainLocked, .laneLockUnavailable, .configCorrupt, .store:
                s.envelope.bumpSubmitBackoff(now: now)
                return .refused
            }
        }
    }

    /// 사후 재확인. 레인 루트와 대상이 여전히 한가한지 본다. 위반이면 감사와 배너만 남기고 되돌리지 않는다.
    private func recheck(binding: LaneBinding, plan: SwapPlan) {
        let safety = facts.safety(laneRoot: BorrowGroupMember(id: binding.slug, configDir: laneRoot),
                                  candidates: [BorrowGroupMember(id: plan.target, configDir: plan.targetConfigDir)])
        let target = safety.candidates[plan.target] ?? .undecidable
        guard safety.laneRoot != .idle || target != .idle else { return }
        audit.append(event: "scheduler_post_swap_violation", actor: .scheduler,
                     fields: ["target": .string(plan.target),
                              "lane_root": .string(String(describing: safety.laneRoot)),
                              "target_dir": .string(String(describing: target))])
        notices.post(.postSwapViolation(target: plan.target))
    }

    static func code(_ outcome: MutationOutcome) -> String {
        switch outcome {
        case .applied: return "applied"
        case .refreshed: return "refreshed"
        case .droppedPreconditionMismatch: return "dropped_precondition_mismatch"
        case .autoRolledBack: return "auto_rolled_back"
        case .rolledBack: return "rolled_back"
        case .borrowTransitioned: return "borrow_transitioned"
        case .fault(let fault): return fault.errorCode
        }
    }
}
