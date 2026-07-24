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
    private let childSpawner: any ChildProcessSpawning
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
        self.childSpawner = childSpawner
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
        let applyStep = await race(config.stuckDeadline) { [mechanism, childSpawner] in
            do { return .value(try await mechanism.apply(intent, spawn: childSpawner)) }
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
            let verifyStep = await race(config.stuckDeadline) { [mechanism, childSpawner] in
                do { try await mechanism.verify(intent, spawn: childSpawner); return .value(()) }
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
        let step = await race(config.stuckDeadline) { [mechanism, childSpawner] in
            do { return .value(try await mechanism.rollback(lane, spawn: childSpawner)) }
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
        let rollbackStep = await race(config.stuckDeadline) { [mechanism, childSpawner] in
            do { return .value(try await mechanism.rollback(lane, spawn: childSpawner)) }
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
            let verifyStep = await race(config.stuckDeadline) { [mechanism, childSpawner] in
                do { try await mechanism.verify(.rollback(lane: lane), spawn: childSpawner); return .value(()) }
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
        let report = StuckHolderReport(lane: lane ?? .cc, childPid: 0, heldSince: startedAt)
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

    private enum RaceOutcome<T: Sendable>: Sendable {
        case completed(StepResult<T>)
        case timedOut
    }

    /// mechanism 비동기 스텝을 코디네이터 내부 데드라인과 레이스. 타임아웃 시 nil.
    /// nonisolated — 레이스는 Sendable 캡처만 쓰므로 코디네이터의 전용 직렬 실행자에 올라타지 않는다
    /// (자식 태스크의 타임아웃 슬립이 긴 오퍼레이션에 선점당하지 않게).
    private nonisolated func race<T: Sendable>(_ timeout: Duration,
                                               _ operation: @escaping @Sendable () async -> StepResult<T>) async -> StepResult<T>? {
        await withTaskGroup(of: RaceOutcome<T>.self, returning: (StepResult<T>?).self) { group in
            group.addTask { .completed(await operation()) }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return .timedOut
            }
            defer { group.cancelAll() }
            for await outcome in group {
                switch outcome {
                case .completed(let result): return result
                case .timedOut: return nil
                }
            }
            return nil
        }
    }
}
