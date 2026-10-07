import Darwin
import Foundation
import os

/// 래치 사건의 종류. 원시값은 래치 파일의 `kind` 다.
package enum LatchKind: String, Sendable, Codable {
    case stuckMutation = "stuck_mutation"
    case sealedOutcome = "sealed_outcome"
    case rollbackStateUnknown = "rollback_state_unknown"
    case stalledTick = "stalled_tick"
    case unreadableStore = "unreadable_store"
    case interruptedMutation = "interrupted_mutation"

    /// engage 순간 이 프로세스에 증거가 남아 있는가.
    ///
    /// 봉인은 프로세스가 사는 동안, 멈춘 변형은 같은 미러 토큰이 있는 동안, 멈춘 틱은 같은 틱이
    /// 도는 동안 증거가 남는다. 나머지는 사람이 레인을 판단한 뒤 재시작 없이 풀 수 있다.
    var evidenceAtEngage: Bool {
        switch self {
        case .sealedOutcome, .stuckMutation, .stalledTick: return true
        case .rollbackStateUnknown, .unreadableStore, .interruptedMutation: return false
        }
    }
}

/// 래치 사건 하나.
package struct LatchIncident: Sendable, Equatable {
    package let id: UUID
    package let kind: LatchKind
    package let evidenceKey: String
    package let latchedAt: Date

    init(id: UUID, kind: LatchKind, evidenceKey: String, latchedAt: Date) {
        self.id = id
        self.kind = kind
        self.evidenceKey = evidenceKey
        self.latchedAt = latchedAt
    }
}

package enum GateState: Sendable, Equatable {
    case clear
    case engaged(LatchIncident, ongoingHere: Bool, persisted: Bool)
}

package enum LatchRelease: Sendable, Equatable {
    case released
    case notLatched
    case staleIncident(current: UUID)
    case refusedEvidencePersists(LatchKind)
    case unreadableLatch
    case writeFailed
}

/// 게이트가 받아들인 제출의 식별자.
struct PendingID: Sendable, Hashable {
    let raw: UUID
    init() { raw = UUID() }
}

/// 받아들인 제출. 결과가 올 때까지 게이트에 남는다.
struct PendingSubmission: Sendable, Equatable {
    let id: PendingID
    let target: String
    let handleID: UUID
}

/// 신선도 가드가 제출을 멈춘 이유.
enum GateAbort: String, Sendable, Equatable {
    /// 입력을 모은 뒤 잠을 세는 시계로 가드보다 오래 지났다.
    case stale
    /// 입력을 모은 뒤 깨어났다.
    case woke
}

/// `admit` 클로저가 게이트 잠금 아래에서 돌려주는 값.
enum GateAttempt {
    case submitted(MutationHandle, target: String)
    case aborted(GateAbort)
}

enum GateAdmission {
    /// 래치가 걸려 있다.
    case held
    /// 이미 받아들인 제출이 결과를 기다린다.
    case inFlight
    case aborted(GateAbort)
    case submitted(MutationHandle, PendingID)
}

/// 래치 io 를 도는 직렬 실행기. 제품은 디스패치 직렬 큐 하나이고, 시험은 손으로 한 단계씩 돌리는
/// 가짜로 바꿔 io 단계와 잠금 단계의 교차 순서를 고른다.
protocol LatchIOExecutor: Sendable {
    /// 일을 큐 끝에 넣고 곧바로 돌아온다.
    func enqueue(_ work: @escaping @Sendable () -> Void)
    /// 큐에 쌓인 일이 모두 끝날 때까지 기다린다.
    func drain()
    /// release 의 io 단계와 메모리 단계 사이. 제품 큐에서는 아무것도 하지 않는다 — 그 사이에
    /// 끼어드는 것은 잠금만 잡는 쪽(engage·증거 종료)뿐이고, 시험 가짜가 여기서 그것을 흉내 낸다.
    func betweenReleaseStages()
}

struct SerialLatchIO: LatchIOExecutor {
    private let queue = DispatchQueue(label: "cc-lane.safe-idle.io")

    init() {}

    func enqueue(_ work: @escaping @Sendable () -> Void) { queue.async(execute: work) }
    func drain() { queue.sync {} }
    func betweenReleaseStages() {}
}

/// safe-idle 래치와 스케줄러 제출의 관문.
///
/// 메모리 상태는 잠금 뒤에 있고, 래치 파일 입출력과 감사 쓰기는 모두 래치가 소유한 직렬 io 큐
/// 하나에서 한다. 게이트 잠금 아래에서는 파일을 만지지 않는다 — `admit` 과 `engage` 는 잠금만
/// 잡는다. 해제는 completion 기반이고 completion 은 io 큐에서 불린다.
package final class SafeIdleGate: Sendable {
    private struct Latch: Sendable {
        var incident: LatchIncident
        var ongoingHere: Bool
        var persisted: Bool
        var detail: LatchDetail
        var notPersistedNoticed = false
    }

    private struct State: Sendable {
        var latch: Latch?
        /// 이 래치가 걸린 뒤 본 증거 키. Clear 로 가면 비운다.
        var engagedKeys: Set<String> = []
        /// 이 프로세스가 쓰거나 채택한 사건 id. 이 집합 밖의 유효한 파일이 「남의 사건」이다.
        var known: Set<UUID> = []
        var pending: PendingSubmission?
    }

    private let memory: OSAllocatedUnfairLock<State>
    private let store: SafeIdleLatchStore
    private let audit: any AuditLogWriting
    private let notices: NoticeGate
    private let now: @Sendable () -> Date
    private let io: any LatchIOExecutor

    private init(store: SafeIdleLatchStore, audit: any AuditLogWriting, notices: NoticeGate,
                 now: @escaping @Sendable () -> Date, io: any LatchIOExecutor, initial: State) {
        self.store = store
        self.audit = audit
        self.notices = notices
        self.now = now
        self.io = io
        self.memory = OSAllocatedUnfairLock(initialState: initial)
    }

    // MARK: - load

    /// 래치 파일을 동기로 읽어 게이트를 만든다. 스케줄러보다 먼저 부른다.
    static func load(paths: SchedulerPaths, audit: any AuditLogWriting, notices: NoticeGate) -> SafeIdleGate {
        load(store: SafeIdleLatchStore(paths: paths), audit: audit, notices: notices, now: Date.init,
             io: SerialLatchIO())
    }

    static func load(store: SafeIdleLatchStore, audit: any AuditLogWriting, notices: NoticeGate,
                     now: @escaping @Sendable () -> Date, io: any LatchIOExecutor) -> SafeIdleGate {
        var initial = State()
        var banner: InteractiveNotice?
        var event: AuditEvent?
        switch store.read() {
        case .absent:
            break
        case .valid(let record):
            let incident = LatchIncident(id: record.incident, kind: record.kind, evidenceKey: record.evidenceKey,
                                         latchedAt: Date(timeIntervalSince1970: record.latchedAt))
            initial.latch = Latch(incident: incident, ongoingHere: false, persisted: true, detail: record.detail)
            initial.engagedKeys = [record.evidenceKey]
            initial.known = [record.incident]
            banner = .stillLatched(incident: record.incident, kind: record.kind)
            event = AuditEvent(event: "scheduler_safe_idle_still_latched", actor: .watchdog,
                               fields: ["incident": .string(record.incident.uuidString), "kind": .string(record.kind.rawValue)])
        case .unreadable(let fault):
            // 읽을 수 없는 파일은 걸린 것으로 닫는다. 그 사이 Clear 를 거치지 않는다.
            let incident = LatchIncident(id: UUID(), kind: .unreadableStore,
                                         evidenceKey: "unreadable_store", latchedAt: now())
            initial.latch = Latch(incident: incident, ongoingHere: false, persisted: false, detail: LatchDetail())
            initial.engagedKeys = [incident.evidenceKey]
            initial.known = [incident.id]
            banner = .latched(incident: incident.id, kind: .unreadableStore)
            event = AuditEvent(event: "scheduler_safe_idle_latched", actor: .watchdog,
                               fields: ["incident": .string(incident.id.uuidString),
                                        "kind": .string(LatchKind.unreadableStore.rawValue),
                                        "fault": .string(String(describing: fault))])
        }
        let gate = SafeIdleGate(store: store, audit: audit, notices: notices, now: now, io: io, initial: initial)
        if initial.latch != nil { notices.setLatched(true) }
        if let banner { notices.post(banner) }
        if let event { io.enqueue { audit.append(event) } }
        if initial.latch?.persisted == false { io.enqueue { gate.reconcileOnQueue() } }
        return gate
    }

    // MARK: - 상태

    package var state: GateState { snapshotState() }

    private func snapshotState() -> GateState {
        memory.withLock { s in
            guard let latch = s.latch else { return .clear }
            return .engaged(latch.incident, ongoingHere: latch.ongoingHere, persisted: latch.persisted)
        }
    }

    /// 받아들인 제출. watchdog 의 「진전 없는 대기」가 읽는다.
    func pendingSubmission() -> PendingSubmission? { memory.withLock { $0.pending } }

    // MARK: - 제출 관문

    /// 래치와 pending 을 확인하고, 둘 다 비어 있으면 게이트 잠금 아래에서 `attempt` 를 부른다.
    ///
    /// `attempt` 는 신선도 가드를 마지막 문장으로 평가하고 곧바로 `coordinator.submit` 을 부른다.
    /// `submit` 은 할당하고 큐에 넣은 뒤 돌아오므로 잠금 아래에서 불러도 막히지 않는다.
    func admit(_ attempt: () -> GateAttempt) -> GateAdmission {
        memory.withLockUnchecked { s in
            if s.latch != nil { return .held }
            if s.pending != nil { return .inFlight }
            switch attempt() {
            case .aborted(let reason):
                return .aborted(reason)
            case .submitted(let handle, let target):
                let id = PendingID()
                s.pending = PendingSubmission(id: id, target: target, handleID: handle.id)
                return .submitted(handle, id)
            }
        }
    }

    /// 제출의 결과. 래치할 결과는 pending 을 지우기 **전에** 래치한다.
    func complete(_ id: PendingID, _ outcome: MutationOutcome) {
        let target = memory.withLock { $0.pending?.id == id ? $0.pending?.target : nil }
        if let kind = Self.latchKind(for: outcome), case .fault(let fault) = outcome {
            let key = kind == .sealedOutcome ? "sealed_outcome" : "\(kind.rawValue):\(id.raw.uuidString)"
            engage(kind, evidenceKey: key, detail: LatchDetail(faultCode: fault.errorCode, pendingTarget: target))
        }
        memory.withLock { s in
            if s.pending?.id == id { s.pending = nil }
        }
    }

    /// 같은 프로세스의 다른 정문이 받은 결과를 들이는 입구.
    package func report(_ outcome: MutationOutcome, from actor: AuditActor) {
        guard let kind = Self.latchKind(for: outcome), case .fault(let fault) = outcome else { return }
        let key = kind == .sealedOutcome ? "sealed_outcome" : "\(kind.rawValue):\(UUID().uuidString)"
        engage(kind, evidenceKey: key, detail: LatchDetail(faultCode: fault.errorCode), reportedBy: actor)
    }

    /// 래치할 결과인가. `default` 를 두지 않는다 — 새 fault 가 생기면 여기서 컴파일 오류가 난다.
    static func latchKind(for outcome: MutationOutcome) -> LatchKind? {
        switch outcome {
        case .applied, .refreshed, .droppedPreconditionMismatch, .autoRolledBack, .rolledBack, .borrowTransitioned:
            return nil
        case .fault(let fault):
            switch fault {
            case .unreapableChildLockRetained, .lockHeldByStuckHolder:
                return .sealedOutcome
            case .rollbackFailedStateUnknown:
                return .rollbackStateUnknown
            case .rollbackRefusedLaneDrifted, .keychainLocked, .lockHeldByOtherProcess, .laneLockUnavailable,
                 .configCorrupt, .store, .refreshFailed, .borrowRefused, .laneHeldByBorrow,
                 .borrowStepFailed, .borrowSlotDisputed:
                return nil
            }
        }
    }

    // MARK: - engage

    /// 래치를 건다. 잠금만 잡고, 파일 쓰기는 io 큐로 보낸다.
    ///
    /// Clear 에서는 새 사건을 만든다. 이 래치에서 이미 본 증거 키면 아무것도 하지 않는다. 새 증거
    /// 키면 새 id 가 현재 사건을 대체하고, 감사 행에 두 id 를 함께 적는다.
    func engage(_ kind: LatchKind, evidenceKey: String, detail: LatchDetail) {
        engage(kind, evidenceKey: evidenceKey, detail: detail, reportedBy: nil)
    }

    private func engage(_ kind: LatchKind, evidenceKey: String, detail: LatchDetail, reportedBy: AuditActor?) {
        let at = now()
        let event: AuditEvent? = memory.withLock { s in
            if s.engagedKeys.contains(evidenceKey) { return nil }
            let replaced = s.latch?.incident.id
            let incident = LatchIncident(id: UUID(), kind: kind, evidenceKey: evidenceKey, latchedAt: at)
            s.latch = Latch(incident: incident, ongoingHere: kind.evidenceAtEngage, persisted: false, detail: detail)
            s.engagedKeys.insert(evidenceKey)
            s.known.insert(incident.id)
            notices.setLatched(true)
            notices.post(.latched(incident: incident.id, kind: kind))
            var fields: [String: AuditValue] = [
                "incident": .string(incident.id.uuidString),
                "kind": .string(kind.rawValue),
                "evidence_key": .string(evidenceKey),
            ]
            if let replaced { fields["replaced_incident"] = .string(replaced.uuidString) }
            if let code = detail.faultCode { fields["fault_code"] = .string(code) }
            if let target = detail.pendingTarget { fields["pending_target"] = .string(target) }
            if let reportedBy { fields["reported_by"] = .string(reportedBy.rawValue) }
            return AuditEvent(event: "scheduler_safe_idle_latched", actor: .watchdog, fields: fields)
        }
        guard let event else { return }
        let audit = self.audit
        io.enqueue {
            audit.append(event)
            self.reconcileOnQueue()
        }
    }

    /// 증거가 이 프로세스에서 사라졌다(미러 토큰이 바뀌었거나 멈춘 틱이 끝났다).
    func evidenceEnded(evidenceKey: String) {
        memory.withLock { s in
            guard var latch = s.latch, latch.incident.evidenceKey == evidenceKey,
                  latch.incident.kind != .sealedOutcome else { return }
            latch.ongoingHere = false
            s.latch = latch
        }
    }

    // MARK: - 재주장·채택

    /// 재주장과 채택을 io 큐에 넣는다. watchdog 이 패스마다 부른다.
    func reconcile() {
        io.enqueue { self.reconcileOnQueue() }
    }

    /// io 큐 위에서만 부른다.
    private func reconcileOnQueue() {
        let file = store.read()
        enum Action {
            case none
            case write(LatchFileRecord, restored: Bool)
        }
        var events: [AuditEvent] = []
        var banner: InteractiveNotice?
        let action: Action = memory.withLockUnchecked { s in
            guard let latch = s.latch else {
                switch file {
                case .absent:
                    return .none
                case .valid(let record):
                    // Clear 에서 만난 유효한 파일은 그 사건 그대로 채택한다.
                    let incident = LatchIncident(id: record.incident, kind: record.kind,
                                                 evidenceKey: record.evidenceKey,
                                                 latchedAt: Date(timeIntervalSince1970: record.latchedAt))
                    s.latch = Latch(incident: incident, ongoingHere: false, persisted: true, detail: record.detail)
                    s.engagedKeys = [record.evidenceKey]
                    s.known.insert(record.incident)
                    banner = .latched(incident: record.incident, kind: record.kind)
                    events.append(AuditEvent(event: "scheduler_safe_idle_adopted", actor: .watchdog,
                                             fields: ["incident": .string(record.incident.uuidString),
                                                      "kind": .string(record.kind.rawValue)]))
                    return .none
                case .unreadable(let fault):
                    let incident = LatchIncident(id: UUID(), kind: .unreadableStore,
                                                 evidenceKey: "unreadable_store", latchedAt: now())
                    let latch = Latch(incident: incident, ongoingHere: false, persisted: false, detail: LatchDetail())
                    s.latch = latch
                    s.engagedKeys = [incident.evidenceKey]
                    s.known.insert(incident.id)
                    banner = .latched(incident: incident.id, kind: .unreadableStore)
                    events.append(AuditEvent(event: "scheduler_safe_idle_latched", actor: .watchdog,
                                             fields: ["incident": .string(incident.id.uuidString),
                                                      "kind": .string(LatchKind.unreadableStore.rawValue),
                                                      "fault": .string(String(describing: fault))]))
                    return .write(record(for: latch), restored: false)
                }
            }
            switch file {
            case .absent:
                return .write(record(for: latch), restored: latch.persisted)
            case .valid(let record) where record.incident == latch.incident.id:
                s.latch?.persisted = true
                return .none
            case .valid(let record) where s.known.contains(record.incident):
                // 이 프로세스가 쓰거나 채택한 옛 사건이다. 현재 사건으로 다시 쓴다.
                return .write(self.record(for: latch), restored: true)
            case .valid(let record):
                // 남의 사건. 덮어쓰지 않고, 새 증거 키로 다뤄 새 id 를 만든다. 다음 패스는 그 사건을
                // 아는 사건으로 보고 현재 사건을 쓴다.
                let key = "adopted:\(record.incident.uuidString)"
                s.known.insert(record.incident)
                guard !s.engagedKeys.contains(key) else { return .none }
                let incident = LatchIncident(id: UUID(), kind: record.kind, evidenceKey: key, latchedAt: now())
                s.latch = Latch(incident: incident, ongoingHere: false, persisted: false, detail: record.detail)
                s.engagedKeys.insert(key)
                s.known.insert(incident.id)
                banner = .latched(incident: incident.id, kind: record.kind)
                events.append(AuditEvent(event: "scheduler_safe_idle_adopted", actor: .watchdog,
                                         fields: ["incident": .string(incident.id.uuidString),
                                                  "foreign_incident": .string(record.incident.uuidString),
                                                  "replaced_incident": .string(latch.incident.id.uuidString),
                                                  "kind": .string(record.kind.rawValue)]))
                return .none
            case .unreadable:
                return .write(record(for: latch), restored: true)
            }
        }
        if let banner {
            notices.setLatched(true)
            notices.post(banner)
        }
        for event in events { audit.append(event) }
        guard case .write(let record, let restored) = action else { return }
        do {
            try store.write(record)
            memory.withLock { s in
                if s.latch?.incident.id == record.incident { s.latch?.persisted = true }
            }
            if restored {
                audit.append(AuditEvent(event: "latch_file_restored", actor: .watchdog,
                                        fields: ["incident": .string(record.incident.uuidString)]))
            }
        } catch {
            let first: Bool = memory.withLock { s in
                guard s.latch?.incident.id == record.incident, s.latch?.notPersistedNoticed == false else { return false }
                s.latch?.notPersistedNoticed = true
                return true
            }
            if first {
                notices.post(.latchNotPersisted(incident: record.incident))
                audit.append(AuditEvent(event: "scheduler_safe_idle_not_persisted", actor: .watchdog,
                                        fields: ["incident": .string(record.incident.uuidString),
                                                 "error": .string(String(describing: error))]))
            }
        }
    }

    private func record(for latch: Latch) -> LatchFileRecord {
        LatchFileRecord(incident: latch.incident.id, kind: latch.incident.kind,
                        evidenceKey: latch.incident.evidenceKey,
                        latchedAt: latch.incident.latchedAt.timeIntervalSince1970,
                        pid: getpid(), bootEpoch: BootClock.epochSecond(), detail: latch.detail)
    }

    // MARK: - 해제

    /// 사람이 사건 하나를 인정하고 푼다. completion 은 잠금을 놓은 뒤 io 큐에서 불린다.
    package func release(acknowledging id: UUID, by actor: AuditActor,
                         completion: @escaping @Sendable (LatchRelease) -> Void) {
        let immediate: LatchRelease? = memory.withLock { s in
            guard let latch = s.latch else { return .notLatched }
            if latch.incident.id != id { return .staleIncident(current: latch.incident.id) }
            if latch.ongoingHere { return .refusedEvidencePersists(latch.incident.kind) }
            return nil
        }
        io.enqueue {
            if let immediate {
                completion(immediate)
                return
            }
            let result: LatchRelease
            let unlinked = self.store.unlink(ifIncident: id)
            self.io.betweenReleaseStages()
            switch unlinked {
            case .removed, .absent:
                result = .released
            case .otherIncident(let other):
                result = .staleIncident(current: other)
            case .unreadable:
                result = .unreadableLatch
            case .failed:
                result = .writeFailed
            }
            if result == .released {
                let cleared: Bool = self.memory.withLock { s in
                    guard let latch = s.latch else { return true }
                    if latch.incident.id == id && !latch.ongoingHere {
                        s.latch = nil
                        s.engagedKeys = []
                        return true
                    }
                    s.latch?.persisted = false
                    return false
                }
                if cleared {
                    self.notices.setLatched(false)
                } else {
                    self.reconcileOnQueue()
                }
                self.audit.append(AuditEvent(event: "scheduler_safe_idle_released", actor: actor,
                                             fields: ["incident": .string(id.uuidString),
                                                      "cleared": .bool(cleared)]))
            }
            completion(result)
        }
    }

    /// 감사 행 하나를 io 큐에서 쓴다. watchdog 이 자기 큐에서 파일을 만지지 않게 한다.
    func appendAudit(_ event: AuditEvent) {
        let audit = self.audit
        io.enqueue { audit.append(event) }
    }

    /// io 큐에 쌓인 일이 모두 끝날 때까지 기다린다. 시험과 종료 경로가 쓴다.
    func drainIO() {
        io.drain()
    }
}
