import Foundation
import os

/// 제출 관문 한 번의 결과.
enum SubmitResult {
    /// 레거시 도구가 사실을 모은 뒤 레인을 움직였거나, 그것을 판정할 수 없다. 선기록 전이다.
    case refusedLegacy(LegacyInterlockVerdict)
    /// 선기록 쓰기가 던졌다. 행이 커밋됐을 수 있으므로 제출하지 않고, 메모리 봉투에 행을 남긴다.
    case preWriteFailed
    case held
    case inFlight
    case aborted(GateAbort)
    /// 제출했다. `at` 은 제출 직전의 시계 쌍이다.
    case submitted(MutationHandle, PendingID, at: ClockMark)
}

/// 깨어남 힌트 상자. 스케줄러 잠금과 따로 둔다 — 관문은 게이트 잠금 아래에서 이 값을 읽으므로,
/// 스케줄러 잠금을 잡으면 두 잠금의 순서가 생긴다.
final class WakeHint: Sendable {
    private let raised = OSAllocatedUnfairLock(initialState: false)

    init() {}

    func raise() { raised.withLock { $0 = true } }
    /// 틱이 입력을 모으기 직전에 지운다.
    func clear() { raised.withLock { $0 = false } }
    var isRaised: Bool { raised.withLock { $0 } }
}

/// 정문의 부분을 직접 합성한 제출 관문.
///
/// 순서가 계약이다.
/// 1. 레거시 인터록의 `admit` — 제출 전 마지막 파일 읽기다.
/// 2. 봉투에 `attempting` 을 `.full` 로 선기록한다.
/// 3. 게이트 잠금 아래에서 래치와 pending 을 보고, 신선도 가드를 `submit` 직전의 마지막 문장으로
///    평가한 뒤 제출한다. 가드는 입력을 모은 시각부터 잠을 세는 시계로 5초 이내이고 그 뒤 깨어남이
///    없어야 통과한다. 선기록이 멈추거나 그 사이에 잠들어도 낡은 입력으로 제출하지 않는다.
///
/// 제출 없이 돌아오면 같은 패스에서 `attempting` 을 지운 봉투를 다시 쓰고 감사 사유를 남긴다. 돌지
/// 않은 변형에 시작 시 규칙의 쿨다운이 매겨지지 않게 하기 위해서다.
struct GatedRebindSubmitter: Sendable {
    /// 신선도 가드. 조정자 자신의 락 대기 몫과 같은 크기다.
    static let freshness: Duration = .seconds(5)

    let gate: SafeIdleGate
    let interlock: LegacyCoexistenceInterlock
    let store: SchedulerEnvelopeStore
    let clocks: any SchedulerClocks
    let audit: any AuditLogWriting
    let wakeHint: WakeHint
    let submitRequest: @Sendable (MutationRequest) -> MutationHandle

    init(gate: SafeIdleGate, interlock: LegacyCoexistenceInterlock, store: SchedulerEnvelopeStore,
         clocks: any SchedulerClocks, audit: any AuditLogWriting, wakeHint: WakeHint,
         submitRequest: @escaping @Sendable (MutationRequest) -> MutationHandle) {
        self.gate = gate
        self.interlock = interlock
        self.store = store
        self.clocks = clocks
        self.audit = audit
        self.wakeHint = wakeHint
        self.submitRequest = submitRequest
    }

    /// 레인 `cc` 를 `.expect` 리바인드로 제출하는 요청.
    static func request(for plan: SwapPlan) -> MutationRequest {
        MutationRequest(intent: .rebind(lane: .cc, targetSlug: plan.target),
                        precondition: .expect(slug: plan.fromSlug, generation: plan.laneGeneration),
                        actor: .scheduler, coalescingKey: .rebind(.cc))
    }

    func submit(_ plan: SwapPlan, documentFile: URL, legacy: LegacyGenerationReading, inputsAt t0: ClockMark,
                envelope: inout TimingEnvelope, now: Int64) -> SubmitResult {
        let verdict = interlock.admit(documentFile: documentFile, since: legacy)
        guard verdict == .allow else {
            audit.append(event: "scheduler_submit_refused", actor: .scheduler,
                         fields: ["reason": .string("legacy_interlock"), "target": .string(plan.target),
                                  "verdict": .string(String(describing: verdict))])
            return .refusedLegacy(verdict)
        }

        let row = AttemptingRow(target: plan.target, fromSlug: plan.fromSlug,
                                laneGeneration: plan.laneGeneration, atEpoch: now)
        envelope.attempting = row
        do {
            try store.write(envelope)
        } catch {
            audit.append(event: "scheduler_prewrite_failed", actor: .scheduler,
                         fields: ["target": .string(plan.target), "error": .string(String(describing: error))])
            return .preWriteFailed
        }

        let request = Self.request(for: plan)
        var submittedAt: ClockMark?
        let admission = gate.admit {
            let mark = ClockMark.read(clocks)
            if mark.slept(since: t0) || wakeHint.isRaised { return .aborted(.woke) }
            if mark.continuous - t0.continuous > Self.freshness { return .aborted(.stale) }
            submittedAt = mark
            return .submitted(submitRequest(request), target: plan.target)
        }

        let reason: String
        switch admission {
        case .submitted(let handle, let id):
            return .submitted(handle, id, at: submittedAt ?? t0)
        case .held:
            reason = "latched"
        case .inFlight:
            reason = "in_flight"
        case .aborted(let abort):
            reason = abort.rawValue
        }
        envelope.attempting = nil
        var fields: [String: AuditValue] = ["reason": .string(reason), "target": .string(plan.target)]
        do {
            try store.write(envelope)
        } catch {
            // 지우기에 성공할 때까지 행을 메모리에 남긴다. 다음 틱이 다시 지운다.
            envelope.attempting = row
            fields["clear_failed"] = .string(String(describing: error))
        }
        audit.append(event: "scheduler_submit_aborted", actor: .scheduler, fields: fields)
        switch admission {
        case .held: return .held
        case .inFlight: return .inFlight
        case .aborted(let abort): return .aborted(abort)
        case .submitted(let handle, let id): return .submitted(handle, id, at: submittedAt ?? t0)
        }
    }
}
