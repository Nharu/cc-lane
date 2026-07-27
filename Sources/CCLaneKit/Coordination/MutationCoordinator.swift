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
final class OutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved: MutationOutcome?
    private var waiters: [CheckedContinuation<MutationOutcome, Never>] = []

    func fulfill(_ outcome: MutationOutcome) {
        lock.lock()
        if resolved != nil { lock.unlock(); return }
        resolved = outcome
        let pending = waiters
        waiters = []
        lock.unlock()
        for waiter in pending { waiter.resume(returning: outcome) }
    }

    func value() async -> MutationOutcome {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let outcome = resolved {
                lock.unlock()
                continuation.resume(returning: outcome)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

/// 단일 직렬 실행자 액터. 정확히 하나의 LaneLock을 소유해 모든 forward 변형·롤백·리프레시가 하나의
/// open file description을 통과한다. 전용 DispatchSerialQueue 실행자에 고정돼 blocking 시스콜이
/// 협력 스레드풀을 굶기지 않는다.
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

    /// 직전 변형이 자식 수확 불가로 락을 의도적으로 보유 중이면 세팅. 이후 변형은 즉시 .lockHeldByStuckHolder 거부.
    private var stuckHolder: StuckHolderReport?
    /// 디바운스 원장(메뉴바 submit 한정).
    private var debounceTable: [CoalescingKey: (id: UUID, at: Date)] = [:]

    /// vaultDirectory: 사이드카(cc-lane.lock.holder) 경로 도출용. 설계 §3 init에 명시되지 않았으나
    /// S0 사이드카 쓰기가 vault 경로를 요구해 추가한 파라미터(코디네이터 생성자=앱이 이미 보유).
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
            if let prior = debounceTable[request.coalescingKey],
               t.timeIntervalSince(prior.at) < config.debounceWindow.asTimeInterval {
                return .debounced(coalescedInto: prior.id)
            }
            debounceTable[request.coalescingKey] = (id, t)
        }
        return await execute(request, id: id)
    }

    // MARK: - 상태 기계

    private func execute(_ request: MutationRequest, id: UUID) async -> MutationOutcome {
        if stuckHolder != nil {
            return .fault(.lockHeldByStuckHolder)
        }
        do {
            try laneLock.acquireExclusive()
        } catch {
            return .fault(.lockHeldByStuckHolder)
        }
        let startedAt = now()
        _clock.markStarted(startedAt)
        writeSidecar(request, startedAt: startedAt)

        switch request.intent {
        case .rollback(let lane):
            return await userRollbackPath(lane: lane, request: request, startedAt: startedAt)
        case .rebind, .refresh:
            return await forwardPath(request: request, startedAt: startedAt)
        }
    }

    private func forwardPath(request: MutationRequest, startedAt: Date) async -> MutationOutcome {
        // S1 forward CAS — rebind + .expect일 때만. refresh/.none은 laneless라 observe 미호출.
        if case .rebind(let lane, _) = request.intent, case .expect(let expectSlug, let expectGen) = request.precondition {
            let observation: LaneObservation
            do {
                observation = try mechanism.observe(lane)
            } catch let fault as MutationFault {
                finish(); return .fault(fault)
            } catch let error as StoreError {
                finish(); return .fault(.store(error))
            } catch {
                finish(); return .fault(.configCorrupt)
            }
            if observation.boundSlug != expectSlug || observation.laneGeneration != expectGen {
                finish()
                return .droppedPreconditionMismatch(expected: request.precondition, observed: observation)
            }
        }

        // S3 apply(각 spawn은 mechanism이 securitySpawnTimeout으로 감쌈).
        let intent = request.intent
        let applyStep = await withDeadline(config.stuckDeadline) { [mechanism, boundSpawner] in
            do { return .value(try await mechanism.apply(intent, spawn: boundSpawner)) }
            catch let fault as MutationFault { return .fault(fault) }
            catch { return .failed(String(describing: error)) }
        }
        switch applyStep {
        case .none:
            return stuckExit(lane: lane(of: intent), request: request, startedAt: startedAt)
        case .fault(let fault):
            finish(); return .fault(fault)
        case .failed(let reason):
            return await forwardFailure(reason: reason, request: request, startedAt: startedAt, trigger: .applyThrew)
        case .value(let applied):
            // S4 verify.
            let verifyStep = await withDeadline(config.stuckDeadline) { [mechanism, boundSpawner] in
                do { try await mechanism.verify(intent, spawn: boundSpawner); return .value(()) }
                catch let fault as MutationFault { return .fault(fault) }
                catch { return .failed(String(describing: error)) }
            }
            switch verifyStep {
            case .none:
                return stuckExit(lane: lane(of: intent), request: request, startedAt: startedAt)
            case .fault(let fault):
                finish(); return .fault(fault)
            case .failed(let reason):
                return await forwardFailure(reason: reason, request: request, startedAt: startedAt, trigger: .verifyFailed)
            case .value:
                finish()
                switch applied {
                case .rebound(let binding): return .applied(binding)
                case .refreshed(let slug): return .refreshed(slug: slug)
                }
            }
        }
    }

    /// forward apply/verify 실패 복구. rebind → auto-rollback(S5), refresh → .refreshFailed(S5′, laneless).
    private func forwardFailure(reason: String, request: MutationRequest, startedAt: Date, trigger: RollbackTrigger) async -> MutationOutcome {
        switch request.intent {
        case .refresh(let slug):
            finish()
            return .fault(.refreshFailed(slug: slug, underlying: reason))
        case .rebind(let lane, _):
            return await autoRollback(lane: lane, request: request, startedAt: startedAt, trigger: trigger)
        case .rollback:
            finish()
            return .fault(.rollbackFailedStateUnknown(RollbackFailure(lane: .cc, stage: "forward", underlying: reason)))
        }
    }

    /// S5 auto-rollback(rebind 실패 복구). 드리프트 단언 실패는 mechanism.rollback이 .rollbackRefusedLaneDrifted를 던진다.
    private func autoRollback(lane: LaneID, request: MutationRequest, startedAt: Date, trigger: RollbackTrigger) async -> MutationOutcome {
        let step = await withDeadline(config.stuckDeadline) { [mechanism, boundSpawner] in
            do { return .value(try await mechanism.rollback(lane, spawn: boundSpawner)) }
            catch let fault as MutationFault { return .fault(fault) }
            catch { return .failed(String(describing: error)) }
        }
        switch step {
        case .none:
            return stuckExit(lane: lane, request: request, startedAt: startedAt)
        case .fault(let fault):
            finish(); return .fault(fault)   // .rollbackRefusedLaneDrifted → 스냅샷 보존, health 무변경
        case .failed(let reason):
            finish()
            return .fault(.rollbackFailedStateUnknown(RollbackFailure(lane: lane, stage: "auto_rollback", underlying: reason)))
        case .value(let report):
            finish()
            return .autoRolledBack(RollbackReport(lane: report.lane, restoredGeneration: report.restoredGeneration, reason: trigger))
        }
    }

    /// RB 경로(사용자 undo). forward S1/S3/S4 우회. rollback → verify(.rollback).
    private func userRollbackPath(lane: LaneID, request: MutationRequest, startedAt: Date) async -> MutationOutcome {
        let rollbackStep = await withDeadline(config.stuckDeadline) { [mechanism, boundSpawner] in
            do { return .value(try await mechanism.rollback(lane, spawn: boundSpawner)) }
            catch let fault as MutationFault { return .fault(fault) }
            catch { return .failed(String(describing: error)) }
        }
        switch rollbackStep {
        case .none:
            return stuckExit(lane: lane, request: request, startedAt: startedAt)
        case .fault(let fault):
            finish(); return .fault(fault)
        case .failed(let reason):
            finish()
            return .fault(.rollbackFailedStateUnknown(RollbackFailure(lane: lane, stage: "user_rollback", underlying: reason)))
        case .value(let report):
            let verifyStep = await withDeadline(config.stuckDeadline) { [mechanism, boundSpawner] in
                do { try await mechanism.verify(.rollback(lane: lane), spawn: boundSpawner); return .value(()) }
                catch let fault as MutationFault { return .fault(fault) }
                catch { return .failed(String(describing: error)) }
            }
            switch verifyStep {
            case .none:
                return stuckExit(lane: lane, request: request, startedAt: startedAt)
            case .fault(let fault):
                finish(); return .fault(fault)
            case .failed(let reason):
                finish()
                return .fault(.rollbackFailedStateUnknown(RollbackFailure(lane: lane, stage: "user_rollback_verify", underlying: reason)))
            case .value:
                finish()
                return .rolledBack(RollbackReport(lane: report.lane, restoredGeneration: report.restoredGeneration, reason: .userRequested))
            }
        }
    }

    // MARK: - teardown / 종료 헬퍼

    /// 데드라인 초과: 자식을 수확할 수 없으므로 락을 의도적으로 보유(release·markFinished 안 함).
    /// clock non-nil 유지 → watchdog가 시끄럽게. 이후 변형은 .lockHeldByStuckHolder로 거부.
    private func stuckExit(lane: LaneID?, request: MutationRequest, startedAt: Date) -> MutationOutcome {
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
        return .fault(.unreapableChildLockRetained(report))
    }

    /// 성공/거부/실패 종료 공통: 락 해제 + 미러 종료 + 사이드카 삭제 + 회전 점검(txn 끝).
    private func finish() {
        audit.rotateIfNeeded()
        try? laneLock.release()
        _clock.markFinished()
        clearSidecar()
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
    private final class StepRelay<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var isSettled = false
        private var settledValue: StepResult<T>?
        private var waiter: CheckedContinuation<StepResult<T>?, Never>?

        /// 오퍼레이션 완료. 이미 승자가 있으면(유기된 태스크의 뒤늦은 도착) 조용히 버린다.
        func fulfill(_ value: StepResult<T>) { settle(value) }
        /// 데드라인 만료.
        func timedOut() { settle(nil) }

        private func settle(_ value: StepResult<T>?) {
            lock.lock()
            if isSettled { lock.unlock(); return }
            isSettled = true
            settledValue = value
            let pending = waiter
            waiter = nil
            lock.unlock()
            pending?.resume(returning: value)
        }

        func wait() async -> StepResult<T>? {
            await withCheckedContinuation { (continuation: CheckedContinuation<StepResult<T>?, Never>) in
                lock.lock()
                if isSettled {
                    let value = settledValue
                    lock.unlock()
                    continuation.resume(returning: value)
                } else {
                    waiter = continuation
                    lock.unlock()
                }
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
