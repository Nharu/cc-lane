import Foundation
import CCLaneKit

// 테스트 타깃 내부 페이크 — 엔진 바이너리에 미탑재. 하류는 동결 프로토콜에 자기 conformer를 제공한다.

/// 설정 가능한 MutationMechanism 페이크. 호출 카운트를 기록해 "CAS 불일치 시 apply 미호출" 같은 단언을 지원.
final class FakeMutationMechanism: MutationMechanism, @unchecked Sendable {
    final class State: @unchecked Sendable {
        var observation = LaneObservation(lane: .cc, boundSlug: "slug-a", boundAccountUuid: "uuid-a", laneGeneration: 1)
        var observeError: Error?
        var applyResult: MutationApplyResult = .rebound(LaneBinding(lane: .cc, slug: "slug-b", boundAccountUuid: "uuid-b", generationAfter: 2))
        var applyError: Error?
        var applyDelay: Duration?
        var verifyError: Error?
        var rollback = RollbackReport(lane: .cc, restoredGeneration: 1, reason: .verifyFailed)
        var rollbackError: Error?
        var applyCount = 0
        /// apply가 지연을 다 소모하고 **끝까지 완주한** 횟수. 유기된 스텝이 뒤늦게 완료됨을 관측한다.
        var applyCompletedCount = 0
        var observeCount = 0
        var verifyCount = 0
        var rollbackCount = 0
    }

    private let lock = NSLock()
    private let state = State()

    func configure(_ body: (State) -> Void) { lock.lock(); body(state); lock.unlock() }
    func read<T>(_ body: (State) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(state) }

    func observe(_ lane: LaneID) throws -> LaneObservation {
        lock.lock(); defer { lock.unlock() }
        state.observeCount += 1
        if let error = state.observeError { throw error }
        return state.observation
    }

    func apply(_ intent: MutationIntent, spawn: any ChildProcessSpawning) async throws -> MutationApplyResult {
        let (delay, error, result): (Duration?, Error?, MutationApplyResult) = {
            lock.lock(); defer { lock.unlock() }
            state.applyCount += 1
            return (state.applyDelay, state.applyError, state.applyResult)
        }()
        // 취소 체크포인트 없는 폴 루프. Task.sleep으로 두면 페이크가 취소에 즉시 응답해
        // 데드라인 테스트가 "잘못된 이유로" 통과한다 — 실제 mechanism의 blocking spawn은
        // 취소에 응답하지 않으므로, 유기 경로를 재현하려면 페이크도 응답하지 않아야 한다.
        if let delay { Self.blockUncancellably(for: delay) }
        configure { $0.applyCompletedCount += 1 }
        if let error { throw error }
        return result
    }

    /// 취소를 관측하지 않는 동기 대기.
    private static func blockUncancellably(for duration: Duration) {
        let seconds = Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000_000
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { usleep(2000) }
    }

    func rollback(_ lane: LaneID, spawn: any ChildProcessSpawning) async throws -> RollbackReport {
        let (error, report): (Error?, RollbackReport) = {
            lock.lock(); defer { lock.unlock() }
            state.rollbackCount += 1
            return (state.rollbackError, state.rollback)
        }()
        if let error { throw error }
        return report
    }

    func verify(_ intent: MutationIntent, spawn: any ChildProcessSpawning) async throws {
        let error: Error? = {
            lock.lock(); defer { lock.unlock() }
            state.verifyCount += 1
            return state.verifyError
        }()
        if let error { throw error }
    }
}

/// 아무 것도 하지 않는 ChildProcessSpawning 페이크(메커니즘 페이크가 실제 동작을 담당).
struct NoopChildSpawner: ChildProcessSpawning {
    func run(_ launchPath: String, arguments: [String], timeout: Duration) throws -> ChildProcessResult {
        ChildProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), pid: 0)
    }
}

/// append/rotate 호출을 기록하는 AuditLogWriting 페이크.
final class InMemoryAuditLog: AuditLogWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [AuditEvent] = []
    private var rotateCount = 0

    func append(_ event: AuditEvent) { lock.lock(); events.append(event); lock.unlock() }
    func rotateIfNeeded() { lock.lock(); rotateCount += 1; lock.unlock() }

    func recorded() -> [AuditEvent] { lock.lock(); defer { lock.unlock() }; return events }
    func rotations() -> Int { lock.lock(); defer { lock.unlock() }; return rotateCount }
}

/// writeAtomic 호출을 기록하는 AtomicFileWriting 페이크.
final class InMemoryAtomicWriter: AtomicFileWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var writes: [(url: URL, data: Data)] = []
    private var shouldFail = false

    func failNextWrite() { lock.lock(); shouldFail = true; lock.unlock() }

    func writeAtomic(_ data: Data, to url: URL) throws {
        lock.lock(); defer { lock.unlock() }
        if shouldFail { shouldFail = false; throw StoreError.writeFailed(errno: 1) }
        writes.append((url, data))
    }

    func recorded() -> [(url: URL, data: Data)] { lock.lock(); defer { lock.unlock() }; return writes }
}
