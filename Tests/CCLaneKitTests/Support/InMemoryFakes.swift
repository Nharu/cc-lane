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
        /// true면 apply가 실제로 spawn seam을 통과한다 — tracker에 pid가 등록돼
        /// 유기 시점의 in-flight 자식 보고를 관측할 수 있다.
        var spawnsDuringApply = false
        var verifyError: Error?
        var rollback = RollbackReport(lane: .cc, restoredGeneration: 1, reason: .verifyFailed)
        var rollbackError: Error?
        var rollbackDelay: Duration?
        /// apply에 동시에 들어와 있는 변형 수와 그 최대치. 게이트가 실제로 동시성을 1로
        /// 만드는지 관측한다(재진입 결함에서는 2가 관측된다).
        var concurrentApply = 0
        var peakApply = 0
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

    func apply(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws -> MutationApplyResult {
        let (delay, error, result, spawns): (Duration?, Error?, MutationApplyResult, Bool) = {
            lock.lock(); defer { lock.unlock() }
            state.applyCount += 1
            return (state.applyDelay, state.applyError, state.applyResult, state.spawnsDuringApply)
        }()
        configure {
            $0.concurrentApply += 1
            $0.peakApply = max($0.peakApply, $0.concurrentApply)
        }
        defer { configure { $0.concurrentApply -= 1 } }
        if spawns { _ = try? spawn.run("/usr/bin/true", arguments: []) }
        // 취소 체크포인트 없는 폴 루프. Task.sleep으로 두면 페이크가 취소에 즉시 응답해
        // 데드라인 테스트가 "잘못된 이유로" 통과한다 — 실제 mechanism의 blocking spawn은
        // 취소에 응답하지 않으므로, 유기 경로를 재현하려면 페이크도 응답하지 않아야 한다.
        if let delay { blockUncancellably(for: delay) }
        configure { $0.applyCompletedCount += 1 }
        if let error { throw error }
        return result
    }

    func rollback(_ lane: LaneID, spawn: BoundChildSpawner) async throws -> RollbackReport {
        let (delay, error, report): (Duration?, Error?, RollbackReport) = {
            lock.lock(); defer { lock.unlock() }
            state.rollbackCount += 1
            return (state.rollbackDelay, state.rollbackError, state.rollback)
        }()
        if let delay { blockUncancellably(for: delay) }
        if let error { throw error }
        return report
    }

    func verify(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws {
        let error: Error? = {
            lock.lock(); defer { lock.unlock() }
            state.verifyCount += 1
            return state.verifyError
        }()
        if let error { throw error }
    }
}

/// 아무 것도 하지 않는 ChildProcessSpawning 페이크(메커니즘 페이크가 실제 동작을 담당).
/// 요구사항이 4-arg이므로 onSpawn을 실제로 호출한다 — 호출하지 않으면 tracker가 비어
/// 유기 시점 pid 보고가 다시 0이 된다.
struct NoopChildSpawner: ChildProcessSpawning {
    /// 콜백에 실어 보낼 가짜 pid. 0이 아니어야 "구조적 0 탈출"을 관측할 수 있다.
    var pid: pid_t = 4242
    func run(_ launchPath: String, arguments: [String], timeout: Duration,
             onSpawn: @Sendable (pid_t) -> Void) throws -> ChildProcessResult {
        onSpawn(pid)
        return ChildProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), pid: pid)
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

/// 취소를 관측하지 않는 동기 대기. 실제 mechanism의 blocking spawn을 흉내낸다.
func blockUncancellably(for duration: Duration) {
    let seconds = Double(duration.components.seconds)
        + Double(duration.components.attoseconds) / 1_000_000_000_000_000_000
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline { usleep(2000) }
}

/// onSpawn 후 취소 불응으로 블록하는 스포너 페이크. 코디네이터가 데드라인에 스텝을 유기하는
/// 시점에 자식이 여전히 in-flight로 남아 있는 상황을 재현한다.
struct BlockingChildSpawner: ChildProcessSpawning {
    var pid: pid_t = 4242
    var block: Duration = .seconds(2)

    func run(_ launchPath: String, arguments: [String], timeout: Duration,
             onSpawn: @Sendable (pid_t) -> Void) throws -> ChildProcessResult {
        onSpawn(pid)
        blockUncancellably(for: block)
        return ChildProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), pid: pid)
    }
}

/// onSpawn 후 throw하는 스포너 페이크 — throw 경로의 pid 해제를 관측한다.
struct ThrowingChildSpawner: ChildProcessSpawning {
    struct Boom: Error {}
    var pid: pid_t = 777

    func run(_ launchPath: String, arguments: [String], timeout: Duration,
             onSpawn: @Sendable (pid_t) -> Void) throws -> ChildProcessResult {
        onSpawn(pid)
        throw Boom()
    }
}

/// 전달받은 timeout을 기록하는 스포너 페이크 — 바인딩된 값이 실제로 흘러가는지 관측한다.
final class TimeoutRecordingSpawner: ChildProcessSpawning, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Duration] = []

    func run(_ launchPath: String, arguments: [String], timeout: Duration,
             onSpawn: @Sendable (pid_t) -> Void) throws -> ChildProcessResult {
        lock.lock(); seen.append(timeout); lock.unlock()
        onSpawn(11)
        return ChildProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), pid: 11)
    }

    var timeouts: [Duration] { lock.lock(); defer { lock.unlock() }; return seen }
}
