import Darwin
import Foundation
import os

/// submit이 반환하는 핸들. outcome은 continuation 기반으로 non-blocking await한다.
public struct MutationHandle: Sendable {
    public let id: UUID
    private let box: OutcomeBox

    init(id: UUID, box: OutcomeBox) {
        self.id = id
        self.box = box
    }

    public var outcome: MutationOutcome {
        get async { await box.value() }
    }
}

/// MutationHandle의 결과 전달 상자. 프로듀서 1(코디네이터)·컨슈머 N(await) 안전.
final class OutcomeBox: Sendable {
    private struct Waiting {
        var resolved: MutationOutcome?
        var waiters: [CheckedContinuation<MutationOutcome, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: Waiting())

    func fulfill(_ outcome: MutationOutcome) {
        let pending: [CheckedContinuation<MutationOutcome, Never>] = state.withLock { s in
            if s.resolved != nil { return [] }
            s.resolved = outcome
            let waiting = s.waiters
            s.waiters = []
            return waiting
        }
        for waiter in pending { waiter.resume(returning: outcome) }
    }

    func value() async -> MutationOutcome {
        await withCheckedContinuation { continuation in
            let settled: MutationOutcome? = state.withLock { s in
                if let outcome = s.resolved { return outcome }
                s.waiters.append(continuation)
                return nil
            }
            if let settled { continuation.resume(returning: settled) }
        }
    }
}

/// 단일 직렬 실행자 액터. 정확히 하나의 LaneLock을 소유해 모든 forward 변형·롤백·리프레시가 하나의
/// open file description을 통과한다.
///
/// 전용 DispatchSerialQueue 실행자가 덮는 것은 **액터 상태 전이와 코디네이터 자신이 발행하는
/// blocking**(flock, 동기 observe)이다. 자격증명 서브프로세스의 blocking은 nonisolated 데드라인
/// 헬퍼 안에서 협력 스레드풀 위에 실행되므로 이 실행자가 덮지 않는다. 동시 blocking을 1로 묶는 것은
/// 실행자가 아니라 아래 in-process 게이트다 — actor isolation은 await 경계를 가로지르는 상호배제를
/// 주지 않기 때문이다.
public actor MutationCoordinator {
    private let laneLock: LaneLock
    private let mechanism: any MutationMechanism
    /// 자격증명 서브프로세스 seam. timeout이 값에 바인딩돼 있어 mechanism은 그것을 공급할 수 없다.
    private let boundSpawner: BoundChildSpawner
    /// 유기 시점에 어떤 자식이 in-flight였는지 보고하기 위한 미러(보고 전용, kill 대상 아님).
    private let childTracker: ChildProcessTracker
    private let audit: any AuditLogWriting
    private let sidecarWriter: any AtomicFileWriting
    private let config: CoordinatorConfig
    private let now: @Sendable () -> Date
    private let vaultDirectory: URL
    private let _clock = MutationClock()

    private let queue = DispatchSerialQueue(label: "cc-lane.coordinator")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// 직전 변형이 자식 수확 불가로 락을 의도적으로 보유 중이면 세팅. 이후 변형은 즉시
    /// .lockHeldByStuckHolder로 거부된다.
    ///
    /// **종단이다 — 한 번 세팅되면 nil로 돌아가지 않는다.** 유기된 오퍼레이션이 아직 자식을 쥔 채
    /// 실행 중일 수 있으므로 in-process 해제 경로를 두지 않으며, 회복은 프로세스 종료로만 일어난다
    /// (커널이 flock을 해제한다). 게이트 봉인이 이 종단성 위에 서 있다.
    private var stuckHolder: StuckHolderReport?
    /// 디바운스 원장(메뉴바 submit 한정).
    private var debounceTable: [CoalescingKey: DebounceEntry] = [:]

    // MARK: - in-process 큐잉 게이트
    //
    // 액터 격리는 `await`를 가로지르는 상호배제를 주지 않고, flock은 같은 open file description
    // 재취득에서 rc=0 no-op이다. 따라서 변형 **라이프사이클 전체**를 감싸는 비재진입 async 게이트가
    // 필요하다 — 이것이 in-process 배제의 유일한 원천이며 레인 락은 cross-process 전용이다.
    //
    // 비-async 락은 불가하다(반증됨): NSLock·os_unfair_lock은 `noasync`라 `await`를 가로질러
    // 보유하면 컴파일되지 않고, 비-async 래퍼로 우회하면 코디네이터의 단일 DispatchSerialQueue가
    // 보유자와 재진입자를 같은 스레드에 올려 즉시 하드 교착한다. 미래의 "정리"가 게이트를 다시
    // 락으로 되돌리지 않도록 이 사실을 여기 남긴다.

    /// 현재 게이트 소유자. 봉인 시에는 wedge된 변형 id에 고정된다.
    private var gateHolder: UUID?
    /// FIFO 대기열. 병합 술어가 요청을 읽어야 하므로 요청을 함께 보유한다.
    private var gateWaiters: [GateWaiter] = []

    private struct GateWaiter {
        let id: UUID
        let request: MutationRequest
        let continuation: CheckedContinuation<GateAdmission, Never>
    }

    /// 파킹 continuation의 페이로드. 축약은 파킹 **이전에만** 일어나므로 여기 들어가지 않는다.
    private enum GateAdmission: Sendable {
        case admitted
        case refusedStuckHolder
    }

    private enum GateOutcome {
        case admitted
        case refusedStuckHolder
        case coalesced(into: UUID)
    }

    private struct DebounceEntry {
        let id: UUID
        let at: Date
        let intent: MutationIntent
        let precondition: MutationPrecondition
    }

    /// 변형의 종단 처리 분류. 케이스마다 종단 동작이 다르다.
    private enum Disposition {
        /// 락을 보유한 정상 경로.
        case completed
        /// 게이트는 보유했으나 락 취득에 실패한 경로.
        case abortedBeforeLock
        /// 게이트를 한 번도 소유하지 못한 경로(봉인 상태의 거부).
        case refusedAtGate
        /// 자식 수확 불가로 락을 의도적으로 보유하는 stuck 종단.
        case lockRetained
    }

    private struct Step {
        let outcome: MutationOutcome
        let disposition: Disposition
        init(_ outcome: MutationOutcome, _ disposition: Disposition = .completed) {
            self.outcome = outcome
            self.disposition = disposition
        }
    }

    /// vaultDirectory는 holder 사이드카(cc-lane.lock.holder) 경로를 도출하는 데 쓴다.
    public init(vaultDirectory: URL,
                laneLock: LaneLock,
                mechanism: any MutationMechanism,
                childSpawner: any ChildProcessSpawning,
                audit: any AuditLogWriting,
                sidecarWriter: any AtomicFileWriting,
                config: CoordinatorConfig = .init(),
                now: @escaping @Sendable () -> Date = Date.init) {
        self.vaultDirectory = vaultDirectory
        self.laneLock = laneLock
        self.mechanism = mechanism
        let tracker = ChildProcessTracker()
        self.childTracker = tracker
        self.boundSpawner = BoundChildSpawner(spawner: childSpawner,
                                              timeout: config.securitySpawnTimeout,
                                              tracker: tracker)
        self.audit = audit
        self.sidecarWriter = sidecarWriter
        self.config = config
        self.now = now
    }

    // MARK: - 진입점

    /// 앱 진입: enqueue, 즉시 반환. nonisolated ⇒ 호출자가 락 취득에 절대 suspend 안 됨.
    @discardableResult
    public nonisolated func submit(_ request: MutationRequest) -> MutationHandle {
        let id = UUID()
        let box = OutcomeBox()
        Task.detached { [self] in
            let outcome = await run(request, id: id, allowDebounce: true)
            box.fulfill(outcome)
        }
        return MutationHandle(id: id, box: box)
    }

    /// CLI 진입: 취득까지 대기 후 실행. 같은 직렬 execute. 디바운스 우회.
    public func runBlocking(_ request: MutationRequest) async -> MutationOutcome {
        await run(request, id: UUID(), allowDebounce: false)
    }

    /// out-of-actor 타임스탬프 미러. watchdog·종료 경로가 non-blocking으로 읽는다.
    public nonisolated var clock: MutationClock { _clock }

    // MARK: - 디바운스 + 디스패치

    private func run(_ request: MutationRequest, id: UUID, allowDebounce: Bool) async -> MutationOutcome {
        if allowDebounce {
            let t = now()
            pruneDebounceTable(asOf: t)
            // 히트 조건은 키 동일성만으로는 부족하다 — CoalescingKey는 rebind/rollback에서 대상을
            // 담지 않으므로, 키만 비교하면 레인 A를 B로 바꾸는 요청과 C로 바꾸는 요청이 같은 키가
            // 되어 사용자의 최신 의도가 exit 0으로 조용히 사라진다.
            if let prior = debounceTable[request.coalescingKey],
               t.timeIntervalSince(prior.at) < config.debounceWindow.asTimeInterval,
               prior.intent == request.intent,
               prior.precondition == request.precondition {
                return .debounced(coalescedInto: prior.id)
            }
            debounceTable[request.coalescingKey] = DebounceEntry(
                id: id, at: t, intent: request.intent, precondition: request.precondition)
        }
        return await execute(request, id: id, allowDebounce: allowDebounce)
    }

    /// 만료 항목 정리. 장기 데몬에서 서로 다른 refresh(slug:) 키가 무한 누적되는 것을 막는다.
    private func pruneDebounceTable(asOf t: Date) {
        let window = config.debounceWindow.asTimeInterval
        debounceTable = debounceTable.filter { t.timeIntervalSince($0.value.at) < window }
    }

    // MARK: - 상태 기계

    private func execute(_ request: MutationRequest, id: UUID, allowDebounce: Bool) async -> MutationOutcome {
        // 게이트 취득은 **디바운스 검사 이후**여야 한다. 앞으로 옮기면 디바운스 조기 반환이
        // hand-off 없이 게이트를 들고 나가 이후 모든 변형이 영구 파킹된다(컴파일 신호 없음).
        switch await acquireGate(request, id: id, allowDebounce: allowDebounce) {
        case .coalesced(let into):
            // 게이트를 취득하지 않았으므로 Disposition 대상이 아니다.
            return .debounced(coalescedInto: into)
        case .refusedStuckHolder:
            return terminate(Step(.fault(.lockHeldByStuckHolder), .refusedAtGate), owner: id)
        case .admitted:
            break
        }

        do {
            try laneLock.acquireExclusive()
        } catch {
            return terminate(Step(.fault(.lockHeldByStuckHolder), .abortedBeforeLock), owner: id)
        }
        let startedAt = now()
        _clock.markStarted(startedAt)
        writeSidecar(request, startedAt: startedAt)

        let step: Step
        switch request.intent {
        case .rollback(let lane):
            step = await userRollbackPath(lane: lane, request: request, startedAt: startedAt)
        case .rebind, .refresh:
            step = await forwardPath(request: request, startedAt: startedAt)
        }
        return terminate(step, owner: id)
    }

    private func forwardPath(request: MutationRequest, startedAt: Date) async -> Step {
        // S1 forward CAS — rebind + .expect일 때만. refresh/.none은 laneless라 observe 미호출.
        if case .rebind(let lane, _) = request.intent, case .expect(let expectSlug, let expectGen) = request.precondition {
            let observation: LaneObservation
            do {
                observation = try mechanism.observe(lane)
            } catch let fault as MutationFault {
                return Step(.fault(fault))
            } catch let error as StoreError {
                return Step(.fault(.store(error)))
            } catch {
                return Step(.fault(.configCorrupt))
            }
            if observation.boundSlug != expectSlug || observation.laneGeneration != expectGen {
                return Step(.droppedPreconditionMismatch(expected: request.precondition, observed: observation))
            }
        }

        // S3 apply(각 spawn은 mechanism이 securitySpawnTimeout으로 감쌈).
        let intent = request.intent
        let applyStep = await withDeadline(config.stuckDeadline) { [mechanism, boundSpawner] in
            do { return .value(try await mechanism.apply(intent, spawn: boundSpawner)) }
            catch let fault as MutationFault { return .fault(fault) }
            catch { return .failed(Self.redactedDescription(of: error)) }
        }
        switch applyStep {
        case .none:
            return stuckExit(lane: lane(of: intent), request: request, startedAt: startedAt)
        case .fault(let fault):
            return Step(.fault(fault))
        case .failed(let reason):
            return await forwardFailure(reason: reason, request: request, startedAt: startedAt, trigger: .applyThrew)
        case .value(let applied):
            // S4 verify.
            let verifyStep = await withDeadline(config.stuckDeadline) { [mechanism, boundSpawner] in
                do { try await mechanism.verify(intent, spawn: boundSpawner); return .value(()) }
                catch let fault as MutationFault { return .fault(fault) }
                catch { return .failed(Self.redactedDescription(of: error)) }
            }
            switch verifyStep {
            case .none:
                return stuckExit(lane: lane(of: intent), request: request, startedAt: startedAt)
            case .fault(let fault):
                return Step(.fault(fault))
            case .failed(let reason):
                return await forwardFailure(reason: reason, request: request, startedAt: startedAt, trigger: .verifyFailed)
            case .value:
                switch applied {
                case .rebound(let binding): return Step(.applied(binding))
                case .refreshed(let slug): return Step(.refreshed(slug: slug))
                }
            }
        }
    }

    /// forward apply/verify 실패 복구. rebind → auto-rollback(S5), refresh → .refreshFailed(S5′, laneless).
    private func forwardFailure(reason: String, request: MutationRequest, startedAt: Date, trigger: RollbackTrigger) async -> Step {
        switch request.intent {
        case .refresh(let slug):
            return Step(.fault(.refreshFailed(slug: slug, underlying: reason)))
        case .rebind(let lane, _):
            return await autoRollback(lane: lane, request: request, startedAt: startedAt, trigger: trigger)
        case .rollback:
            return Step(.fault(.rollbackFailedStateUnknown(RollbackFailure(lane: .cc, stage: "forward", underlying: reason))))
        }
    }

    /// S5 auto-rollback(rebind 실패 복구). 드리프트 단언 실패는 mechanism.rollback이 .rollbackRefusedLaneDrifted를 던진다.
    private func autoRollback(lane: LaneID, request: MutationRequest, startedAt: Date, trigger: RollbackTrigger) async -> Step {
        let step = await withDeadline(config.stuckDeadline) { [mechanism, boundSpawner] in
            do { return .value(try await mechanism.rollback(lane, spawn: boundSpawner)) }
            catch let fault as MutationFault { return .fault(fault) }
            catch { return .failed(Self.redactedDescription(of: error)) }
        }
        switch step {
        case .none:
            return stuckExit(lane: lane, request: request, startedAt: startedAt)
        case .fault(let fault):
            return Step(.fault(fault))   // .rollbackRefusedLaneDrifted → 스냅샷 보존, health 무변경
        case .failed(let reason):
            return Step(.fault(.rollbackFailedStateUnknown(RollbackFailure(lane: lane, stage: "auto_rollback", underlying: reason))))
        case .value(let report):
            return Step(.autoRolledBack(RollbackReport(lane: report.lane, restoredGeneration: report.restoredGeneration, reason: trigger)))
        }
    }

    /// RB 경로(사용자 undo). forward S1/S3/S4 우회. rollback → verify(.rollback).
    private func userRollbackPath(lane: LaneID, request: MutationRequest, startedAt: Date) async -> Step {
        let rollbackStep = await withDeadline(config.stuckDeadline) { [mechanism, boundSpawner] in
            do { return .value(try await mechanism.rollback(lane, spawn: boundSpawner)) }
            catch let fault as MutationFault { return .fault(fault) }
            catch { return .failed(Self.redactedDescription(of: error)) }
        }
        switch rollbackStep {
        case .none:
            return stuckExit(lane: lane, request: request, startedAt: startedAt)
        case .fault(let fault):
            return Step(.fault(fault))
        case .failed(let reason):
            return Step(.fault(.rollbackFailedStateUnknown(RollbackFailure(lane: lane, stage: "user_rollback", underlying: reason))))
        case .value(let report):
            let verifyStep = await withDeadline(config.stuckDeadline) { [mechanism, boundSpawner] in
                do { try await mechanism.verify(.rollback(lane: lane), spawn: boundSpawner); return .value(()) }
                catch let fault as MutationFault { return .fault(fault) }
                catch { return .failed(Self.redactedDescription(of: error)) }
            }
            switch verifyStep {
            case .none:
                return stuckExit(lane: lane, request: request, startedAt: startedAt)
            case .fault(let fault):
                return Step(.fault(fault))
            case .failed(let reason):
                return Step(.fault(.rollbackFailedStateUnknown(RollbackFailure(lane: lane, stage: "user_rollback_verify", underlying: reason))))
            case .value:
                return Step(.rolledBack(RollbackReport(lane: report.lane, restoredGeneration: report.restoredGeneration, reason: .userRequested)))
            }
        }
    }

    // MARK: - 게이트 연산

    /// 게이트 입장. 진행 중이면 FIFO로 파킹하고 자기 차례에 **전체 본문**을 실행한다.
    /// 파킹 continuation의 실패 타입은 `Never`이고 취소 핸들러를 달지 않는다 — 취소가 여기로
    /// 전달되면 자격증명 변형이 반쯤 적용된 채 끊길 수 있고, 그 보장에는 컴파일 신호가 없다.
    private func acquireGate(_ request: MutationRequest, id: UUID, allowDebounce: Bool) async -> GateOutcome {
        if stuckHolder != nil { return .refusedStuckHolder }

        if gateHolder == nil {
            gateHolder = id
            return .admitted
        }

        // 큐 내 동일 키 축약. CLI(runBlocking)는 디바운스를 의도적으로 우회하는 진입점이므로
        // 축약도 걸지 않는다 — 걸면 명시적 CLI 변형이 무동작 exit 0이 되어 계약이 뚫린다.
        if allowDebounce, let target = coalescingTarget(for: request) {
            // 실행되지 않는 변형의 id가 후속 .debounced의 대상이 되지 않도록 원장을 병합 대상으로
            // 다시 쓴다(타임스탬프는 최신 도착 시각 유지).
            debounceTable[request.coalescingKey] = DebounceEntry(
                id: target, at: now(), intent: request.intent, precondition: request.precondition)
            return .coalesced(into: target)
        }

        let admission = await withCheckedContinuation { (continuation: CheckedContinuation<GateAdmission, Never>) in
            gateWaiters.append(GateWaiter(id: id, request: request, continuation: continuation))
        }
        switch admission {
        case .admitted: return .admitted
        case .refusedStuckHolder: return .refusedStuckHolder
        }
    }

    /// 축약 대상 waiter를 찾는다. 술어는 키 동일성이 아니라 **요청 동일성**이다.
    ///
    /// 키만 비교하면 대상이 다른 스왑이 조용히 삼켜진다(CoalescingKey는 rebind/rollback에서 대상을
    /// 담지 않는다). 술어를 요청 동일성으로 좁힌 결과 같은 키를 가진 waiter가 여럿 파킹돼 있는 것이
    /// 정상 상태이므로, 판정은 인덱스 조회 1회가 아니라 **대기열 전체 스캔**이어야 한다 — 인덱스
    /// 하나로는 큐 뒤쪽의 일치 waiter를 놓쳐 같은 스왑이 두 번 실행된다(둘 다 exit 0이라 무신호).
    ///
    /// `actor`는 술어에서 제외한다 — 포함하면 같은 스왑을 앱과 CLI가 각각 요청했을 때 병합되지 않아
    /// 축약의 목적이 무너진다.
    ///
    /// `.rollback`은 병합하지 않는다: 병합 술어의 숨은 전제는 intent가 **멱등**이라는 것인데 롤백은
    /// 상태 상대적이고 레인 외에 구분자가 없어 연속된 두 롤백이 항상 동일하게 비교되어 항상 병합된다.
    /// 롤백의 멱등성은 mechanism 소관이라 여기서 정산할 수 없으므로 보수적으로 제외한다.
    /// **이 제외는 큐 축약에만 적용되고 400ms 디바운스 조회에는 적용하지 않는다** — 제외의 근거가
    /// "병합 창이 무상한 게이트 대기로 넓어졌다"는 것인데 디바운스 창은 더블클릭 규모라 그 근거가
    /// 성립하지 않고, 오히려 짧은 창 안의 롤백 두 번은 병합하는 편이 안전하다.
    private func coalescingTarget(for request: MutationRequest) -> UUID? {
        if case .rollback = request.intent { return nil }
        // 현재 holder는 병합 대상이 아니다 — 이미 실행 중인 변형이 그 뒤에 제출된 요청까지
        // 대변한다고 볼 수 없다. 여럿이 일치하면 가장 앞(가장 오래 기다린) waiter로 병합한다.
        return gateWaiters.first {
            $0.request.coalescingKey == request.coalescingKey
                && $0.request.intent == request.intent
                && $0.request.precondition == request.precondition
        }?.id
    }

    /// 다음 waiter에게 게이트를 넘긴다. **direct hand-off** — resume 이전에 `gateHolder`를 대입해
    /// free 상태를 거치지 않는다.
    private func handOffGate(from owner: UUID) {
        // 소유한 적 없는 변형의 hand-off가 봉인을 푸는 경로를 구조적으로 막는다.
        precondition(owner == gateHolder, "hand-off는 게이트 소유자만 호출할 수 있다")
        guard !gateWaiters.isEmpty else {
            gateHolder = nil
            return
        }
        let next = gateWaiters.removeFirst()
        gateHolder = next.id
        next.continuation.resume(returning: .admitted)
    }

    /// stuck 종단의 봉인. `gateHolder`를 wedge된 변형 id에 고정한 채 파킹된 waiter를 전원 거부한다 —
    /// 아니면 그들의 `handle.outcome`이 영구 미해소로 남아 고치려던 증상 그 자체가 된다.
    private func sealGate(owner: UUID) {
        precondition(owner == gateHolder, "봉인은 게이트 소유자만 호출할 수 있다")
        let parked = gateWaiters
        gateWaiters = []
        for waiter in parked { waiter.continuation.resume(returning: .refusedStuckHolder) }
    }

    // MARK: - teardown / 종료 헬퍼

    /// 데드라인 초과: 자식을 수확할 수 없으므로 락을 의도적으로 보유(release·markFinished 안 함).
    /// clock non-nil 유지 → watchdog가 시끄럽게. 이후 변형은 .lockHeldByStuckHolder로 거부.
    private func stuckExit(lane: LaneID?, request: MutationRequest, startedAt: Date) -> Step {
        // 가장 오래된 in-flight 자식을 싣는다. 한 스텝이 여러 번 spawn할 수 있으므로 원소가 여럿인
        // 상황은 배제되지 않는다. 목록이 비면 0이며, 그 0은 "유기 시점에 in-flight 자식 없음"을
        // 뜻한다(동결 필드라 sentinel을 바꿀 수 없다).
        let childPid = childTracker.inFlightPids().first ?? 0
        let report = StuckHolderReport(lane: lane ?? .cc, childPid: childPid, heldSince: startedAt)
        stuckHolder = report
        audit.append(event: "stuck_holder_lock_retained",
                     actor: request.actor,
                     fields: ["lane": .string((lane ?? .cc).rawValue),
                              "held_since": .string(Self.iso(startedAt))])
        return Step(.fault(.unreapableChildLockRetained(report)), .lockRetained)
    }

    /// 접힌 단일 종단 처리. **`laneLock.release()` 호출부는 이 함수 한 곳뿐이며 게이트 소유자만
    /// 도달한다.** 케이스별 동작이 다르므로 한 줄씩 대조할 것.
    @discardableResult
    private func terminate(_ step: Step, owner: UUID) -> MutationOutcome {
        switch step.disposition {
        case .completed:
            // 순서 고정: 회전 → release → 미러·사이드카 → hand-off.
            //
            // hand-off가 release보다 앞서면 다음 변형이 같은 프로세스에서 acquireExclusive()를
            // 호출하는데, 그것은 **같은 open file description 재취득이라 rc=0 no-op**이다. 두 변형이
            // 임계 구역에 동시에 들어가고, 이어지는 두 번의 LOCK_UN 중 첫 번째가 description 전체를
            // 해제해 cross-process 배제까지 무너진다 — 이 커밋이 닫은 재진입 결함의 재구성이며
            // 컴파일 신호가 전혀 없다. 리팩터가 release를 위로 올리지 않도록 주석으로 못박는다.
            //
            // 회전이 락 보유 구간 안에 있어야 하는 이유도 같은 축이다: 회전 자체가 내재 배제를
            // 갖추기 전까지는 레인 락이 유일한 교차프로세스 회전 가드다.
            audit.rotateIfNeeded()
            try? laneLock.release()
            _clock.markFinished()
            clearSidecar()
            handOffGate(from: owner)
        case .abortedBeforeLock:
            // 게이트는 보유했으나 락을 취득하지 못한 경로. 여기서 rotateIfNeeded()를 부르면
            // 락 미보유 회전이 되어 가드가 조용히 사라지고, 취득한 적 없는 락에 LOCK_UN을
            // 발행하게 된다. markStarted·사이드카 쓰기 이전이라 미러·사이드카 정리도 불필요하다.
            // 반면 게이트는 정상 취득된 상태이므로 hand-off는 **필수**다 — 빠뜨리면 후속 변형이
            // 영구 파킹된다.
            handOffGate(from: owner)
        case .refusedAtGate:
            // 이 변형은 게이트를 한 번도 소유한 적이 없다(봉인 상태에서는 gateHolder가 wedge된
            // 변형 id에 고정돼 있고 direct hand-off의 대입이 일어나지 않는다). 여기서 hand-off하면
            // 봉인이 풀려 락이 의도적으로 보유된 레인에 새 변형이 입장한다. 파킹된 waiter는
            // sealGate가 이미 전원 거부로 해소했으므로 영구 파킹 우려도 없다.
            break
        case .lockRetained:
            // stuck 종단. 락을 의도적으로 보유하므로 회전·release를 하지 않는다.
            sealGate(owner: owner)
        }
        return step.outcome
    }

    private func writeSidecar(_ request: MutationRequest, startedAt: Date) {
        var slug = ""
        var laneRaw = ""
        switch request.intent {
        case .rebind(let lane, let targetSlug): laneRaw = lane.rawValue; slug = targetSlug
        case .rollback(let lane): laneRaw = lane.rawValue
        case .refresh(let s): slug = s
        }
        let holder: [String: AuditValue] = [
            "slug": .string(slug),
            "lane": .string(laneRaw),
            "actor": .string(request.actor.rawValue),
            "startedAt": .string(Self.iso(startedAt)),
            "pid": .int(Int(getpid())),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(holder) else { return }
        try? sidecarWriter.writeAtomic(data, to: sidecarURL)
    }

    private func clearSidecar() {
        try? FileManager.default.removeItem(at: sidecarURL)
    }

    private var sidecarURL: URL { vaultDirectory.appendingPathComponent("cc-lane.lock.holder") }

    private func lane(of intent: MutationIntent) -> LaneID? {
        switch intent {
        case .rebind(let lane, _): return lane
        case .rollback(let lane): return lane
        case .refresh: return nil
        }
    }

    /// 감사 로그·CLI에 실리기 전에 에러 서술을 정리한다.
    ///
    /// mechanism 에러에는 자격증명이 섞여 들어올 수 있다(토큰을 담은 서브프로세스 출력이 그대로
    /// 감싸이는 경우). 이 문자열은 감사 jsonl에 영속되고 CLI stderr로 나가므로, 알려진 비밀 형태를
    /// 가리고 길이를 제한한다. 완전한 해법은 mechanism 에러의 타입화이며 그것은 별도 과제다.
    static func redactedDescription(of error: Error) -> String {
        var text = String(describing: error)
        for pattern in Self.secretPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern.expression) else { continue }
            text = regex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: pattern.template)
        }
        if text.count > Self.maxDescriptionLength {
            text = String(text.prefix(Self.maxDescriptionLength)) + "…(truncated)"
        }
        return text
    }

    private static let maxDescriptionLength = 512
    private static let secretPatterns: [(expression: String, template: String)] = [
        ("(?i)(bearer\\s+)[A-Za-z0-9._~+/=-]{8,}", "$1<redacted>"),
        ("(?i)((?:password|passwd|secret|token|api[_-]?key)\\s*[:=]\\s*)\\S+", "$1<redacted>"),
        ("[A-Za-z0-9_-]{32,}", "<redacted>"),
    ]

    private static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    // MARK: - 데드라인 레이스

    private enum StepResult<T: Sendable>: Sendable {
        case value(T)
        case fault(MutationFault)
        case failed(String)
    }

    /// 1-producer/1-consumer 단일-resume relay. 프로듀서는 둘(오퍼레이션 완료·데드라인 만료)이지만
    /// 먼저 도착한 쪽만 승자가 되고, continuation은 락 **밖**에서 승자만 resume하며 같은 임계 구역에서
    /// 치워지므로 2중 resume이 구조적으로 불가능하다.
    ///
    /// **취소 불응이 이 타입의 계약이다**: 대기 continuation의 실패 타입은 `Never`이고 취소 핸들러를
    /// 달지 않는다. 취소가 relay를 통해 전달되면 실행 중인 자격증명 변형이 반쯤 적용된 채 끊길 수
    /// 있으므로, "취소 응답성 개선"으로 `withTaskCancellationHandler`를 얹는 것이 정확히 그 회귀다.
    private final class StepRelay<T: Sendable>: Sendable {
        private struct Settlement {
            var isSettled = false
            var value: StepResult<T>?
            var waiter: CheckedContinuation<StepResult<T>?, Never>?
        }
        private let state = OSAllocatedUnfairLock(initialState: Settlement())

        /// 오퍼레이션 완료. 이미 승자가 있으면(유기된 태스크의 뒤늦은 도착) 조용히 버린다.
        func fulfill(_ value: StepResult<T>) { settle(value) }
        /// 데드라인 만료.
        func timedOut() { settle(nil) }

        private func settle(_ value: StepResult<T>?) {
            let pending: CheckedContinuation<StepResult<T>?, Never>? = state.withLock { s in
                if s.isSettled { return nil }
                s.isSettled = true
                s.value = value
                let waiting = s.waiter
                s.waiter = nil
                return waiting
            }
            pending?.resume(returning: value)
        }

        func wait() async -> StepResult<T>? {
            await withCheckedContinuation { (continuation: CheckedContinuation<StepResult<T>?, Never>) in
                let settled: StepResult<T>?? = state.withLock { s in
                    if s.isSettled { return .some(s.value) }
                    s.waiter = continuation
                    return nil
                }
                if let settled { continuation.resume(returning: settled) }
            }
        }
    }

    /// mechanism 비동기 스텝을 코디네이터 내부 데드라인과 경쟁시킨다. 타임아웃이면 nil을 돌려주고
    /// 오퍼레이션 태스크는 **취소하지 않고 버린다(abandon)** — 취소는 협력적일 뿐이라 blocking
    /// 시스콜 안의 스텝을 선점하지 못하며, 억지로 끊으면 자격증명 변형이 반쯤 적용된 채 남는다.
    /// 유기된 태스크는 뒤늦게 자기 I/O를 마치며, 그때 락은 여전히 보유·게이트는 봉인 상태라
    /// 그것이 프로세스·시스템 통틀어 유일한 writer다.
    ///
    /// 변형 본문에는 **취소를 전파하는 suspension point가 없어야 한다** — mechanism 스텝을 감싸는
    /// 유일한 대기 지점이 이 relay여야 하며, 취소 전파형 await(`Task.sleep`·취소 인지 I/O)를
    /// 본문에 추가하면 위 보장이 컴파일 신호 없이 깨진다.
    ///
    /// nonisolated — 코디네이터의 전용 직렬 실행자에 올라타지 않는다. operation 파라미터 타입은
    /// `@escaping @Sendable`로 고정한다(`sending`으로 완화하면 캡처에 걸린 `Sendable` 강제가
    /// 조용히 사라진다).
    private nonisolated func withDeadline<T: Sendable>(
        _ timeout: Duration,
        _ operation: @escaping @Sendable () async -> StepResult<T>
    ) async -> StepResult<T>? {
        let relay = StepRelay<T>()
        Task.detached { relay.fulfill(await operation()) }
        Task.detached {
            try? await Task.sleep(for: timeout)
            relay.timedOut()
        }
        return await relay.wait()
    }
}
