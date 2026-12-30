import Darwin
import Dispatch
import Foundation
import Testing
@testable import CCLaneKit

/// 현재 코드가 도는 디스패치 큐의 레이블. 실행자 정체를 재는 테스트가 쓴다.
func currentQueueLabel() -> String {
    String(cString: __dispatch_queue_get_label(nil))
}

/// 현재 스레드의 mach 포트. 스레드 동일성 판정에 쓴다.
///
/// `Thread.current`의 객체 동일성을 쓰지 않는 이유는, Foundation 밖에서 만들어진 스레드에서는
/// 래퍼 객체가 호출마다 새로 나올 수 있어 동일성 비교가 신뢰되지 않기 때문이다.
func currentThreadIdentity() -> mach_port_t {
    pthread_mach_thread_np(pthread_self())
}

/// 세마포어가 신호될 때까지 **제자리에서** 블록한다.
///
/// 협력 워커를 점유하는 것이 목적인 자리에서 쓴다 — 그런 홀더의 해제는 새 enqueue를 요구하지
/// 않고 이미 점유한 스레드 위에서 깨어나야 하며, 완전 포화 상태에서 그 성질이 없으면 해제 자체가
/// 진행되지 않는다. 동기 함수로 감싸는 것은 async 문맥에서의 직접 호출 금지를 우회하기 위한
/// 것이며, 점유가 의도된 동작이라는 사실을 이름으로 남긴다.
func blockUntilSignalled(_ semaphore: DispatchSemaphore) {
    semaphore.wait()
}

// 테스트 타깃 내부 페이크 — 엔진 바이너리에 미탑재. 하류는 동결 프로토콜에 자기 conformer를 제공한다.

/// 테스트가 만든 임시 픽스처를 스위트 인스턴스 소멸 시 지운다.
///
/// 정리하지 않으면 실행마다 `$TMPDIR`에 디렉터리가 쌓이고, 그 누적은 픽스처 누수를 재는 CI 검사를
/// 첫 실행부터 결정적으로 실패시킨다. 각 스위트의 `tmpDir()`류 헬퍼는 그대로 두고 정리만 이 타입이
/// 맡는다 — 생성 헬퍼 통합은 별개 과제다.
///
/// 환경변수 `CC_LANE_FIXTURE_PROBE`가 파일 경로를 가리키면 추적한 경로를 그 파일에 한 줄씩
/// 덧붙인다. CI의 누수 가드는 실행 전후 `cc-lane-*` 개수만 비교하므로, 깨끗한 러너에서는 늘 0과
/// 0을 비교해 글롭이 무엇이든 잡을 수 있는지를 증언하지 못한다 — 이 기록이 「픽스처가 실제로
/// 만들어졌고, 글롭이 보는 자리에 있었고, 실행 뒤 사라졌다」를 가드가 따로 단언할 근거가 된다.
/// 변수가 없으면 아무것도 쓰지 않으므로 로컬 실행의 거동은 바뀌지 않는다.
///
/// 정리는 경로를 먼저 `<이름>.retired-<UUID>` 로 옮긴 뒤 지운다. 시험이 기다리지 않은 쓰기가 정리
/// 도중 옛 경로로 들어와도 옮긴 디렉터리에는 닿지 못하므로, 비운 디렉터리를 되살려 삭제를 실패시키는
/// 경합이 생기지 않는다. 그래도 삭제가 실패하면 삼키지 않고 `fixture-fault` 한 줄로 보고한다. 보고는
/// 늘 표준 오류에 쓰고, `CC_LANE_FIXTURE_FAULTS` 가 파일 경로를 가리키면 그 파일에도 덧붙인다 — CI 의
/// 누수 가드가 그 파일로 실패하며 원인 시험의 식별자를 출력한다. 해제는 시험 함수가 돌아온 뒤라
/// `Issue.record` 를 불러도 원인 시험에 붙지 않으므로, 보고는 시험을 실패시키지 않는 기록이다.
final class FixtureTrash: @unchecked Sendable {
    /// 트래시가 해제됐는지를 나르는 공유 표지.
    ///
    /// 트래시를 붙잡지 않으므로 쓰기 클로저가 들고 있어도 트래시의 해제를 늦추지 않는다. 시험 하네스는
    /// 이것을 쓰기 클로저에 잡아, 해제 뒤에 들어온 쓰기를 막고 보고한다.
    final class Liveness: @unchecked Sendable {
        /// 해제 뒤에 들어온 쓰기를 거절할 때 던진다.
        struct LateWrite: Error {
            let path: String
        }

        /// 표지를 만들 때의 시험 식별자. 늦은 쓰기가 어느 시험의 것인지 가른다.
        let test: String
        private let report: @Sendable (String) -> Void
        private let lock = NSLock()
        private var retired = false

        init(test: String, report: @escaping @Sendable (String) -> Void) {
            self.test = test
            self.report = report
        }

        var isRetired: Bool { lock.lock(); defer { lock.unlock() }; return retired }

        func retire() { lock.lock(); retired = true; lock.unlock() }

        /// 은퇴했으면 `late-write` 를 보고하고 던진다. 검사와 쓰기 사이의 창에 든 쓰기는 이름 바꾸기로
        /// 실패할 뿐 보고되지 않는다 — 그 창을 닫으려면 해제가 진행 중인 쓰기를 기다려야 한다.
        func checkWrite(path: String) throws {
            guard isRetired else { return }
            report(FixtureTrash.faultLine(kind: "late-write", path: path, test: test))
            throw LateWrite(path: path)
        }
    }

    private struct Entry {
        let url: URL
        let test: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let report: @Sendable (String) -> Void
    let liveness: Liveness

    /// `report` 는 `fixture-fault` 한 줄을 받는다. 기본값은 ``standardReport`` 다.
    init(report: @escaping @Sendable (String) -> Void = FixtureTrash.standardReport) {
        self.report = report
        liveness = Liveness(test: Self.currentTest(), report: report)
    }

    @discardableResult
    func track(_ url: URL) -> URL {
        let entry = Entry(url: url, test: Self.currentTest())
        lock.lock(); entries.append(entry); lock.unlock()
        Self.appendLine(url.path, toFileIn: "CC_LANE_FIXTURE_PROBE")
        return url
    }

    /// 표준 오류에 쓰고, `CC_LANE_FIXTURE_FAULTS` 가 있으면 그 파일에도 덧붙인다.
    static let standardReport: @Sendable (String) -> Void = { line in
        FileHandle.standardError.write(Data((line + "\n").utf8))
        FixtureTrash.appendLine(line, toFileIn: "CC_LANE_FIXTURE_FAULTS")
    }

    /// 시험 태스크 밖(`OffPool.run` 의 전용 스레드 등)에서는 `unknown` 이다.
    private static func currentTest() -> String {
        Test.current.map { String(describing: $0.id) } ?? "unknown"
    }

    fileprivate static func faultLine(kind: String, path: String, test: String,
                                      retired: String? = nil, error: Error? = nil) -> String {
        var line = "fixture-fault kind=\(kind) path=\(path) test=\(test)"
        if let retired { line += " retired=\(retired)" }
        if let error {
            let ns = error as NSError
            let text = "\(ns.domain) \(ns.code) \(ns.localizedDescription)"
            line += " error=" + text.replacingOccurrences(of: "\n", with: " ")
        }
        return line
    }

    private static let appendLock = NSLock()

    private static func appendLine(_ text: String, toFileIn variable: String) {
        guard let path = ProcessInfo.processInfo.environment[variable], !path.isEmpty else { return }
        appendLock.lock(); defer { appendLock.unlock() }
        guard let line = (text + "\n").data(using: .utf8) else { return }
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        guard let handle = FileHandle(forWritingAtPath: path) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    }

    deinit {
        liveness.retire()
        for entry in entries { dispose(entry) }
    }

    private func dispose(_ entry: Entry) {
        let url = entry.url
        let retired = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).retired-\(UUID().uuidString)")
        let target: URL
        if Darwin.rename(url.path, retired.path) == 0 {
            target = retired
        } else if errno == ENOENT {
            // 시험이 스스로 지운 경로다.
            return
        } else {
            target = url
        }
        do {
            try FileManager.default.removeItem(at: target)
        } catch {
            report(Self.faultLine(kind: "cleanup-failed", path: url.path, test: entry.test,
                                  retired: target == retired ? retired.path : nil, error: error))
        }
    }
}

/// 설정 가능한 MutationMechanism 페이크. 호출 카운트를 기록해 "CAS 불일치 시 apply 미호출" 같은 단언을 지원.
final class FakeMutationMechanism: MutationMechanism, @unchecked Sendable {
    final class State: @unchecked Sendable {
        var observation = LaneObservation(lane: .cc, boundSlug: "slug-a", boundAccountUuid: "uuid-a", laneGeneration: 1)
        var observeError: Error?
        var applyResult: MutationApplyResult = .rebound(LaneBinding(lane: .cc, slug: "slug-b", boundAccountUuid: "uuid-b", generationAfter: 2))
        var applyError: Error?
        var applyDelay: Duration?
        /// true면 apply의 대기가 **협력 워커 위에서** 일어난다.
        ///
        /// 기본값이 false인 이유는 프로덕션 seam이 자식 blocking을 전용 스레드로 오프로드하기
        /// 때문이다 — 페이크가 기본으로 워커를 점유하면 프로덕션보다 나쁜 형상을 재현하게 된다.
        /// 반대로 **풀 포화 자체를 재는 하네스**에서는 워커 점유가 재현하려는 조건의 일부이므로
        /// 그때만 켠다.
        var applyBlocksOnPool = false
        /// true면 apply가 실제로 spawn seam을 통과한다 — tracker에 pid가 등록돼
        /// 유기 시점의 in-flight 자식 보고를 관측할 수 있다.
        var spawnsDuringApply = false
        var verifyError: Error?
        var verifyDelay: Duration?
        var rollback = RollbackEffect(restoredGeneration: 1)
        var rollbackError: Error?
        var rollbackDelay: Duration?
        /// apply에 동시에 들어와 있는 변형 수와 그 최대치. 게이트가 실제로 동시성을 1로
        /// 만드는지 관측한다(재진입 결함에서는 2가 관측된다).
        var concurrentApply = 0
        var peakApply = 0
        var applyCount = 0
        /// apply·verify가 받은 의도. 의도별 메커니즘 선택을 관측한다.
        var appliedIntents: [MutationIntent] = []
        var verifiedIntents: [MutationIntent] = []
        /// rollback이 받은 레인.
        var rolledBackLanes: [LaneID] = []
        /// apply가 지연을 다 소모하고 **끝까지 완주한** 횟수. 유기된 스텝이 뒤늦게 완료됨을 관측한다.
        var applyCompletedCount = 0
        var observeCount = 0
        var verifyCount = 0
        var rollbackCount = 0
        /// `observe`가 실행된 디스패치 큐의 레이블. `observe`는 데드라인 밖에서 액터 격리 상태로
        /// 호출되는 유일한 **메커니즘** 훅이라, 여기서 관측한 레이블이 코디네이터 실행자의 정체다.
        /// 차용 배제 검사도 같은 자리(잠금 아래, 데드라인 밖)에서 돌지만 메커니즘을 부르지 않고
        /// 기록·풀 파일만 읽으므로 이 페이크에는 나타나지 않는다.
        var observeQueueLabels: [String] = []
        /// `apply`가 진입한 시점과 동기 지연을 마친 시점의 디스패치 큐 레이블. 스텝이 협력 풀이 아니라
        /// 코디네이터가 스텝마다 만든 전용 실행기의 큐에서 도는지를 관측한다.
        var applyQueueLabels: [String] = []
    }

    private let lock = NSLock()
    private let state = State()

    func configure(_ body: (State) -> Void) { lock.lock(); body(state); lock.unlock() }
    func read<T>(_ body: (State) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(state) }

    func observe(_ lane: LaneID) throws -> LaneObservation {
        let label = currentQueueLabel()
        lock.lock(); defer { lock.unlock() }
        state.observeCount += 1
        state.observeQueueLabels.append(label)
        if let error = state.observeError { throw error }
        return state.observation
    }

    // 세 스텝은 코디네이터가 스텝마다 만든 전용 실행기를 선호하는 태스크 안에서 돈다. 지연은 그
    // 스레드 위의 동기 블록이다 — 프로덕션 seam이 자식 blocking을 전용 스레드로 오프로드하는 것과 같은
    // 형상이며 협력 워커를 점유하지 않는다.
    func apply(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws -> MutationApplyResult {
        configure { $0.appliedIntents.append(intent) }
        // 풀 점유 분기는 본문 **전체**를 협력 워커로 넘긴다. 시작 카운트도 그 워커 위에서 올라야
        // 하네스가 시작을 관측한 시점에 워커가 이미 점유돼 있다.
        if read({ $0.applyBlocksOnPool }) { return try await applyOnCooperativeWorker(spawn: spawn) }
        return try await applyBody(spawn: spawn)
    }

    /// 우선순위 없는 분리 태스크라 본문이 협력 풀에서 돈다 — 그 위에서 지연을 동기로 블록해 워커를 쥔다.
    /// 포화 하네스의 점유 태스크도 우선순위 없는 분리 태스크이므로, 이 워커는 구성상 그들과 같은 QoS
    /// 버킷에 든다.
    private func applyOnCooperativeWorker(spawn: BoundChildSpawner) async throws -> MutationApplyResult {
        try await Task.detached { try await self.applyBody(spawn: spawn) }.value
    }

    private func applyBody(spawn: BoundChildSpawner) async throws -> MutationApplyResult {
        let entryLabel = currentQueueLabel()
        let (delay, error, result, spawns): (Duration?, Error?, MutationApplyResult, Bool) = {
            lock.lock(); defer { lock.unlock() }
            state.applyCount += 1
            state.applyQueueLabels.append(entryLabel)
            return (state.applyDelay, state.applyError, state.applyResult, state.spawnsDuringApply)
        }()
        configure {
            $0.concurrentApply += 1
            $0.peakApply = max($0.peakApply, $0.concurrentApply)
        }
        defer { configure { $0.concurrentApply -= 1 } }
        if spawns { _ = try? await spawn.run("/usr/bin/true", arguments: []) }
        if let delay { blockUncancellably(for: delay) }
        let settledLabel = currentQueueLabel()
        configure {
            $0.applyQueueLabels.append(settledLabel)
            $0.applyCompletedCount += 1
        }
        if let error { throw error }
        return result
    }

    func rollback(_ lane: LaneID, spawn: BoundChildSpawner) async throws -> RollbackEffect {
        let (delay, error, report): (Duration?, Error?, RollbackEffect) = {
            lock.lock(); defer { lock.unlock() }
            state.rollbackCount += 1
            state.rolledBackLanes.append(lane)
            return (state.rollbackDelay, state.rollbackError, state.rollback)
        }()
        if let delay { blockUncancellably(for: delay) }
        if let error { throw error }
        return report
    }

    func verify(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws {
        let (delay, error): (Duration?, Error?) = {
            lock.lock(); defer { lock.unlock() }
            state.verifyCount += 1
            state.verifiedIntents.append(intent)
            return (state.verifyDelay, state.verifyError)
        }()
        if let delay { blockUncancellably(for: delay) }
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
    private var dropped = 0

    func append(_ event: AuditEvent) { lock.lock(); events.append(event); lock.unlock() }
    func rotateIfNeeded() { lock.lock(); rotateCount += 1; lock.unlock() }

    /// 페이크는 유실하지 않으므로 0이지만, 프로토콜이 기본 구현을 주지 않으므로 여기서 명시한다.
    /// 기본값이 있었다면 이 페이크가 "유실 없음"을 검사 없이 주장하게 된다.
    var droppedAppends: Int { lock.lock(); defer { lock.unlock() }; return dropped }

    /// 유실을 인위적으로 만들어 상위 계층의 경고 경로를 관측할 때 쓴다.
    func simulateDrop(_ count: Int) { lock.lock(); dropped += count; lock.unlock() }

    func recorded() -> [AuditEvent] { lock.lock(); defer { lock.unlock() }; return events }
    func rotations() -> Int { lock.lock(); defer { lock.unlock() }; return rotateCount }

    /// 이름이 같은 마지막 이벤트. 종단 시점의 사실을 단언할 때 쓴다.
    func last(event name: String) -> AuditEvent? {
        lock.lock(); defer { lock.unlock() }
        return events.last { $0.event == name }
    }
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

/// 메모리 차용 기록 저장소. 판독 결과를 직접 놓고, 쓰기 실패를 횟수로 주입한다.
final class InMemoryBorrowRecordStore: BorrowRecordStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var current: BorrowRecordRead
    private var written: [BorrowRecord] = []
    /// 앞으로 실패시킬 쓰기 번호(1부터, 이 저장소에 들어온 쓰기 시도 순서).
    private var failingAttempts: Set<Int> = []
    private var attempts = 0

    init(_ initial: BorrowRecordRead = .absent) { current = initial }

    func failWrite(attempt: Int) { lock.lock(); failingAttempts.insert(attempt); lock.unlock() }
    func set(_ read: BorrowRecordRead) { lock.lock(); current = read; lock.unlock() }

    func read() -> BorrowRecordRead { lock.lock(); defer { lock.unlock() }; return current }

    func write(_ record: BorrowRecord) throws {
        lock.lock(); defer { lock.unlock() }
        attempts += 1
        if failingAttempts.contains(attempts) { throw StoreError.renameFailed(errno: 1) }
        written.append(record)
        current = .valid(record)
    }

    /// 성공한 쓰기들. 실패한 시도는 남지 않는다.
    var writes: [BorrowRecord] { lock.lock(); defer { lock.unlock() }; return written }
    var writeAttempts: Int { lock.lock(); defer { lock.unlock() }; return attempts }
}

/// 차용 가짜 메커니즘. 리바인드 페이크와 같은 계수·주입 표면을 쓰고 적용 결과만 차용 결과로 둔다.
///
/// 리바인드 페이크와 **다른 인스턴스**여야 의도별 선택을 관측할 수 있다 — 같은 인스턴스를 두 자리에
/// 넣으면 어느 메커니즘이 불렸는지 계수로 가를 수 없다.
func makeBorrowFakeMechanism(lane: LaneID = .cc) -> FakeMutationMechanism {
    let fake = FakeMutationMechanism()
    fake.configure {
        $0.applyResult = .borrowTransitioned(BorrowTransition(lane: lane, before: .none, after: .intent(.admit),
                                                              donorID: "u1", notBeforeEpoch: nil))
    }
    return fake
}

/// `BorrowPublishing` 페이크. 호출 수를 세고 오류를 주입한다.
final class FakeBorrowPublisher: BorrowPublishing, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var error: Error?

    func fail(with error: Error?) { lock.lock(); self.error = error; lock.unlock() }

    func publishOnce(now: Date) throws {
        lock.lock(); defer { lock.unlock() }
        count += 1
        if let error { throw error }
    }

    var publishCount: Int { lock.lock(); defer { lock.unlock() }; return count }
}

extension FakeBorrowPublisher {
    /// 발행이 던질 수 있는 모든 사례. 반환 마지막 단계가 어느 것이든 같은 재시도로 접는지를 잰다.
    static let allPublishErrors: [UsagePublishError] = [
        .inventoryUnreadable(path: "/fixture/inventory.json", reason: "unreadable"),
        .inventoryInvalid(path: "/fixture/inventory.json", violations: []),
        .invalidInterval(0),
        .lockTimedOut(path: "/fixture/usage.lock"),
        .lockFailed(path: "/fixture/usage.lock", errno: 1),
        .directoryUnavailable(path: "/fixture", reason: "absent"),
        .store(path: "/fixture/usage.json", StoreError.writeFailed(errno: 1)),
    ]
}

/// 주입 벽시계(epoch 초). 시험이 정숙·정착 기한을 넘나들며 시각을 옮긴다.
final class TestEpochClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Int64

    init(_ start: Int64) { current = start }

    var now: Int64 { lock.lock(); defer { lock.unlock() }; return current }
    func set(_ epoch: Int64) { lock.lock(); current = epoch; lock.unlock() }
    func advance(_ seconds: Int64) { lock.lock(); current += seconds; lock.unlock() }
}

/// spawn 을 세고 실패·늦은 쓰기를 주입하는 키체인 가짜. 차용 메커니즘 시험이 쓴다.
///
/// 계수는 프로덕션이 `security` 를 띄웠을 횟수다 — 읽기 1, 쓰기 2(저장과 되읽기). 주입한 쓰기 실패도
/// 2 로 센다. 상한을 재는 시험이라 실패한 쓰기를 적게 세면 예산이 낮게 보인다.
///
/// 판독 훅은 「그 슬롯의 n 번째 판독 직전」에 걸린다. 훅은 다른 슬롯에 값을 심거나(늦게 쓰는 고아
/// 자식), 문서를 바꾸는 부수 효과를 돌리거나, 그 판독 한 번만 다른 값을 돌려준다.
actor ScriptedBorrowKeychain: KeychainStore {
    struct ReadHook: Sendable {
        var plant: [KeychainSlot: Data] = [:]
        var returning: Data?
        var run: (@Sendable () -> Void)?
        /// 그 판독 한 번만 항목이 없는 것처럼 실패한다. 존재 확인은 통과한 뒤의 판독 실패를 흉내 낸다.
        var missing = false
    }

    private var store: [KeychainSlot: Data]
    private(set) var spawnCount = 0
    private var writeAttempts = 0
    private var failingWrites: Set<Int> = []
    private var readCounts: [KeychainSlot: Int] = [:]
    private var hooks: [KeychainSlot: [Int: ReadHook]] = [:]
    private var readFailures: [KeychainSlot: KeychainError] = [:]
    /// 쓰기가 일어난 슬롯의 순서. 실패한 쓰기는 남지 않는다.
    private(set) var writtenSlots: [KeychainSlot] = []

    init(seed: [KeychainSlot: Data]) { store = seed }

    /// 이 가짜에 들어온 k 번째 쓰기 시도(1부터)를 실패시킨다. 슬롯은 바뀌지 않는다.
    func failWrite(attempt: Int) { failingWrites.insert(attempt) }

    func onRead(_ slot: KeychainSlot, occurrence: Int, _ hook: ReadHook) {
        hooks[slot, default: [:]][occurrence] = hook
    }

    /// 그 슬롯의 읽기를 모두 `error` 로 실패시킨다. `nil` 이면 다시 읽힌다.
    func failReads(of slot: KeychainSlot, with error: KeychainError?) { readFailures[slot] = error }

    /// 계수 없이 들여다본다.
    func peek(_ slot: KeychainSlot) -> Data? { store[slot] }

    func plant(_ data: Data, in slot: KeychainSlot) { store[slot] = data }

    func resetSpawnCount() { spawnCount = 0 }

    var totalWriteAttempts: Int { writeAttempts }

    func reads(of slot: KeychainSlot) -> Int { readCounts[slot, default: 0] }

    // MARK: KeychainStore

    func read(_ slot: KeychainSlot) async throws(KeychainError) -> Data {
        let occurrence = readCounts[slot, default: 0] + 1
        readCounts[slot] = occurrence
        let hook = hooks[slot]?[occurrence]
        if let hook {
            for (target, data) in hook.plant { store[target] = data }
            hook.run?()
        }
        if let failure = readFailures[slot] { throw failure }
        guard hook?.missing != true, let data = store[slot] else { throw .entryMissing(slot: slot) }
        spawnCount += 1
        return hook?.returning ?? data
    }

    func write(_ blob: Data, to slot: KeychainSlot) async throws(KeychainError) {
        guard SecurityCLIKeychain.isValidService(slot.service) else { throw .serviceNameRejected(service: slot.service) }
        guard SecurityCLIKeychain.roundTrips(blob) else { throw .blobRejected(slot: slot) }
        guard store[slot] != nil else { throw .entryMissing(slot: slot) }
        writeAttempts += 1
        spawnCount += 2
        if failingWrites.contains(writeAttempts) {
            throw .securityCommandFailed(op: .write, exitCode: 1, stderr: "")
        }
        store[slot] = blob
        writtenSlots.append(slot)
    }

    func entryExists(_ slot: KeychainSlot) async throws(KeychainError) -> Bool { store[slot] != nil }

    func probeLockStatus(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainLockStatus {
        guard store[slot] != nil else { throw .entryMissing(slot: slot) }
        return .unlocked
    }

    func containingKeychain(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainRef {
        guard store[slot] != nil else { throw .entryMissing(slot: slot) }
        return KeychainRef(path: "/inmemory/login.keychain-db")
    }
}

/// 다른 키체인을 감싸, 읽기와 쓰기의 앞뒤마다 관찰자를 부르고 슬롯 이름을 바꿔 넘기는 키체인.
///
/// 관찰자는 안쪽 키체인을 직접 만질 수 있다 — 그 호출은 관찰되지 않는다. 이름 바꿈은 설정 디렉터리 경로에서 유도한
/// 슬롯을 읽는 쪽이 고정 이름의 슬롯에 심은 자격을 보게 한다.
final class ObservedKeychain: KeychainStore, @unchecked Sendable {
    enum Moment: Hashable, Sendable {
        case beforeRead(KeychainSlot), afterRead(KeychainSlot)
        case beforeWrite(KeychainSlot), afterWrite(KeychainSlot)
    }

    private let inner: any KeychainStore
    private let aliases: [KeychainSlot: KeychainSlot]
    private let lock = NSLock()
    private var observer: (@Sendable (Moment) async -> Void)?

    init(_ inner: any KeychainStore, aliases: [KeychainSlot: KeychainSlot] = [:],
         observer: (@Sendable (Moment) async -> Void)? = nil) {
        self.inner = inner
        self.aliases = aliases
        self.observer = observer
    }

    /// 관찰자를 바꾼다. `nil` 이면 더는 부르지 않는다.
    func observe(_ observer: (@Sendable (Moment) async -> Void)?) {
        lock.lock(); self.observer = observer; lock.unlock()
    }

    private func notify(_ moment: Moment) async {
        let observer = lock.withLock { self.observer }
        await observer?(moment)
    }

    private func named(_ slot: KeychainSlot) -> KeychainSlot { aliases[slot] ?? slot }

    func read(_ slot: KeychainSlot) async throws(KeychainError) -> Data {
        await notify(.beforeRead(named(slot)))
        let blob = try await inner.read(named(slot))
        await notify(.afterRead(named(slot)))
        return blob
    }

    func write(_ blob: Data, to slot: KeychainSlot) async throws(KeychainError) {
        await notify(.beforeWrite(named(slot)))
        try await inner.write(blob, to: named(slot))
        await notify(.afterWrite(named(slot)))
    }

    func entryExists(_ slot: KeychainSlot) async throws(KeychainError) -> Bool {
        try await inner.entryExists(named(slot))
    }

    func probeLockStatus(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainLockStatus {
        try await inner.probeLockStatus(named(slot))
    }

    func containingKeychain(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainRef {
        try await inner.containingKeychain(named(slot))
    }
}

/// 지금 디스크의 기록과 키체인으로 계정 하나를 수집했을 때 사용량 요청에 실리는 액세스 토큰을 본다. 갱신은 하지
/// 않으므로 기록도 키체인도 바꾸지 않는다.
struct UsageBearerProbe: Sendable {
    let owners: UsageSlotOwnerReader
    let keychain: any KeychainStore
    let keychainAccount: String
    let now: Date

    /// 요청을 보내지 않으면 `nil`.
    func bearer(for account: InventoryAccount) async -> String? {
        let transport = ScriptedHTTPTransport(replies: [UsageCollectorTests.usageReply()])
        let access = CollectFixedAccess(verdict: .readable)
        let reader = LoginKeychainReader(store: keychain, access: access)
        let now = self.now
        let clock: @Sendable () -> Date = { now }
        let attempt = UsageCollectionAttempt(
            keychainAccount: keychainAccount, reader: reader,
            refresher: OAuthTokenRefresher(reader: reader, store: keychain, access: access, transport: transport,
                                           lock: CollectTestLock(), now: clock),
            client: OAuthUsageClient(transport: transport, now: clock),
            credentialsSignal: { _, _ in }, log: { _ in }, now: clock)
        let owners = self.owners
        _ = await attempt.run(account, pending: nil, conditions: UsageCollectionAttempt.Conditions(
            readSuspension: nil, refreshDisabled: true, requestAllowed: { false },
            presenceAllowed: { true }, owner: { owners.judgement(of: account) }))
        let header = await transport.requests(to: OAuthUsageClient.endpoint).first?
            .value(forHTTPHeaderField: "Authorization")
        return header.map { String($0.dropFirst("Bearer ".count)) }
    }
}

/// 변형 도중의 순간마다 계정들을 수집해 본 결과.
actor UsageBearerSightings {
    struct Sighting: Sendable {
        let moment: ObservedKeychain.Moment
        let id: String
        let bearer: String?
    }

    private let probe: UsageBearerProbe
    private let accounts: [InventoryAccount]
    private(set) var all: [Sighting] = []

    init(probe: UsageBearerProbe, accounts: [InventoryAccount]) {
        self.probe = probe
        self.accounts = accounts
    }

    func look(at moment: ObservedKeychain.Moment) async {
        for account in accounts {
            let bearer = await probe.bearer(for: account)
            all.append(Sighting(moment: moment, id: account.id, bearer: bearer))
        }
    }

    /// 계정마다 허용한 토큰이 아닌 것으로 사용량을 물은 목격.
    func strays(allowed: [String: Set<String>]) -> [Sighting] {
        all.filter { sighting in sighting.bearer.map { !allowed[sighting.id, default: []].contains($0) } ?? false }
    }
}

/// 시험용 차용 배선. 경로는 모두 `root` 아래이고 실제 상태 디렉터리에 닿지 않는다.
func makeBorrowWiring(mechanism: any MutationMechanism, store: any BorrowRecordStoring, root: URL,
                      publisher: any BorrowPublishing = FakeBorrowPublisher()) -> BorrowWiring {
    BorrowWiring(mechanism: mechanism, recordStore: store,
                 exclusion: BorrowExclusion(),
                 recordFile: root.appendingPathComponent("borrow.json"),
                 usageFile: root.appendingPathComponent("usage.json"),
                 leasesDirectory: root.appendingPathComponent("leases", isDirectory: true),
                 publisher: publisher)
}

/// 취소를 관측하지 않는 동기 대기. 실제 mechanism의 blocking spawn을 흉내낸다.
///
/// 유기 경로의 "취소되지 않고 뒤늦게 완주"라는 성질이 이 대기에 기댄다.
func blockUncancellably(for duration: Duration) {
    let seconds = Double(duration.components.seconds)
        + Double(duration.components.attoseconds) / 1_000_000_000_000_000_000
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline { usleep(2000) }
}

/// onSpawn 후 취소 불응으로 블록하는 스포너 페이크. 코디네이터가 데드라인에 스텝을 유기하는
/// 시점에 자식이 여전히 in-flight로 남아 있는 상황을 재현한다.
///
/// **등록 시각을 기록하는 것이 전제 단언의 근거다.** 자식이 데드라인 발화보다 늦게 등록되면
/// 유기 시점에 in-flight 자식이 없었던 것이므로 `childPid`가 `nil`인 것이 옳은 동작이고, 그때
/// 값을 단언하면 부하가 걸린 러너에서 결함이 없는데도 빨개진다. 코디네이터의 감사 이벤트가 나르는
/// `step_started`로는 이것을 가를 수 없다 — 그 플래그는 `apply` 본문이 돌기 **전에** 켜지므로
/// "태스크가 시작했다"만 말하고 "자식이 등록됐다"는 말하지 않는다.
///
/// **블록은 고정 시간이 아니라 테스트가 `record.release()`로 풀 때까지이고, `block`은 그 상한이다.**
/// 고정 시간이면 데드라인을 넉넉히 잡을수록 블록도 그만큼 길어야 해 테스트 시간이 두 배로 늘고,
/// 블록이 데드라인 근처에서 끝나면 유기 시점에 자식이 이미 물러나 있을 수 있다. 풀 때까지 붙잡으면
/// 데드라인을 부하에 견딜 만큼 늘려도 자식은 단언이 끝날 때까지 in-flight로 남는다. 상한은 테스트가
/// 풀기 전에 끝나는 경로에서 오프풀 스레드가 영영 남지 않게 한다. `block: .zero`는 즉시 반환이다.
struct BlockingChildSpawner: ChildProcessSpawning {
    /// 참조 상자여야 한다 — 이 타입은 struct이고 seam을 통과하며 복사되므로, 값 저장 프로퍼티에
    /// 적으면 테스트가 들고 있는 복사본에는 기록이 남지 않는다.
    final class SpawnRecord: @unchecked Sendable {
        private let lock = NSLock()
        private var at: Date?
        private var released = false
        private var exited = false
        private let gate = DispatchSemaphore(value: 0)

        /// 첫 등록만 기록한다. 재시도로 여러 번 불려도 전제가 성립한 시점은 처음 한 번이다.
        func mark() { lock.lock(); if at == nil { at = Date() }; lock.unlock() }
        var spawnedAt: Date? { lock.lock(); defer { lock.unlock() }; return at }

        /// 블록 중인 자식을 물러나게 한다. 한 번만 신호한다 — 명시 호출과 `defer`의 호출이 겹쳐도
        /// 세마포어에 여분의 신호가 쌓여 뒤이은 `run`이 블록 없이 지나가는 일이 없다.
        func release() {
            lock.lock(); defer { lock.unlock() }
            guard !released else { return }
            released = true
            gate.signal()
        }

        /// 자식이 `run`에서 물러났는지. 물러남을 시간 추정이 아니라 관측으로 세우는 데 쓴다.
        var hasExited: Bool { lock.lock(); defer { lock.unlock() }; return exited }

        /// 상한 안에 자식이 물러나면 true, 아니면 false를 돌려준다.
        func waitForExit(upTo seconds: TimeInterval) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if hasExited { return true }
                await OffPool.pause(.milliseconds(20))
            }
            return hasExited
        }

        fileprivate func hold(upTo limit: Duration) {
            let nanoseconds = limit.components.seconds * 1_000_000_000
                + limit.components.attoseconds / 1_000_000_000
            _ = gate.wait(timeout: .now() + .nanoseconds(Int(nanoseconds)))
        }

        fileprivate func markExited() { lock.lock(); exited = true; lock.unlock() }
    }

    var pid: pid_t = 4242
    var block: Duration = .seconds(2)
    let record = SpawnRecord()

    func run(_ launchPath: String, arguments: [String], timeout: Duration,
             onSpawn: @Sendable (pid_t) -> Void) throws -> ChildProcessResult {
        record.mark()
        onSpawn(pid)
        record.hold(upTo: block)
        record.markExited()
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

/// `run`이 **어느 스레드에서** 실행됐는지 기록하는 스포너 페이크.
///
/// 「자식의 blocking이 호출자의 협력 워커를 점유하지 않는다」를 **협력 풀 폭과 무관하게** 재기
/// 위한 것이다. 벽시계나 tick 계수로는 이 성질을 잴 수 없다 — 폭이 넓은 실행에서는 오프로드가
/// 사라져도 호출자 태스크가 다른 워커에서 계속 돌아 차이가 관측되지 않으므로, 그 형태의 단언은
/// 어떤 구현에서도 통과한다. 스레드 동일성은 폭에 의존하지 않아 러너와 개발 기기가 같은 것을 잰다.
final class ThreadRecordingSpawner: ChildProcessSpawning, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: mach_port_t?
    private let block: Duration

    init(block: Duration = .zero) { self.block = block }

    func run(_ launchPath: String, arguments: [String], timeout: Duration,
             onSpawn: @Sendable (pid_t) -> Void) throws -> ChildProcessResult {
        let identity = currentThreadIdentity()
        lock.lock(); seen = identity; lock.unlock()
        onSpawn(4242)
        // 실제 conformer가 여기서 동기 blocking한다. 그 blocking이 어느 스레드를 먹는지가 논점이다.
        blockUncancellably(for: block)
        return ChildProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), pid: 4242)
    }

    var runThread: mach_port_t? { lock.lock(); defer { lock.unlock() }; return seen }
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

/// 타입 있는 자식 실패를 던지는 스포너 페이크 — `StepFailure.childSpawn` 경로를 관측한다.
struct FailingChildSpawner: ChildProcessSpawning {
    var error: ChildSpawnError = .killedByTimeout(pid: 4242)

    func run(_ launchPath: String, arguments: [String], timeout: Duration,
             onSpawn: @Sendable (pid_t) -> Void) throws -> ChildProcessResult {
        throw error
    }
}

/// 종단 결과를 넘겨받는 상자. **무계 `await`를 유계 폴링으로 바꾸는 데 쓴다** — 술어가 깨진
/// 구현에서 `handle.outcome`을 그대로 기다리면 실패가 아니라 hang이 되고, hang은 어느 명제가
/// 깨졌는지 말해 주지 않는다.
final class OutcomeSink: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: MutationOutcome?

    func set(_ outcome: MutationOutcome) { lock.lock(); stored = outcome; lock.unlock() }
    var value: MutationOutcome? { lock.lock(); defer { lock.unlock() }; return stored }

    /// 상한 안에 값이 도착하면 그 값을, 아니면 nil을 돌려준다.
    func wait(upTo seconds: TimeInterval) async -> MutationOutcome? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let value { return value }
            await OffPool.pause(.milliseconds(20))
        }
        return value
    }
}

/// 이 패키지의 소스 트리 루트. 소스 자체를 대상으로 하는 불변식 검사가 쓴다.
///
/// `#filePath`에서 거슬러 올라간다 — 작업 디렉터리에 기대면 러너와 개발 기기에서 서로 다른 곳을
/// 가리키고, 그때 검사는 실패가 아니라 **아무것도 읽지 않은 통과**가 된다.
func packageRootDirectory(from filePath: String = #filePath) -> URL {
    URL(fileURLWithPath: filePath)          // .../Tests/CCLaneKitTests/Support/InMemoryFakes.swift
        .deletingLastPathComponent()        // .../Support
        .deletingLastPathComponent()        // .../CCLaneKitTests
        .deletingLastPathComponent()        // .../Tests
        .deletingLastPathComponent()        // 패키지 루트
}

/// 차용 정책·컨트롤러 시험의 판독 고정물. 사용량 행과 인벤토리 계정을 짧게 만든다.
enum BorrowPolicyFixture {
    /// 고정 기준 시각.
    static let now: Int64 = 1_800_000_000
    /// 기준 시각 한 시간 뒤의 리셋.
    static let reset = Double(now + 3600)

    static func window(_ utilization: Double?, observed: Double, resets: Double? = reset) -> BorrowUsageWindow {
        BorrowUsageWindow(utilization: utilization, observedAtEpoch: observed, resetsAtEpoch: resets)
    }

    static func row(_ id: String, org: String?, five: BorrowUsageWindow?, seven: BorrowUsageWindow?,
                    configDir: String? = nil, fiveHourUnlimited: Bool = false) -> BorrowUsageRow {
        BorrowUsageRow(id: id, configDir: configDir ?? "/acct/\(id)", orgHash: org, fiveHour: five, sevenDay: seven,
                       fiveHourUnlimited: fiveHourUnlimited)
    }

    static func snapshot(writtenAt: Int64, interval: Int64? = 60, _ rows: [BorrowUsageRow]) -> BorrowUsageSnapshot {
        BorrowUsageSnapshot(writtenAtEpoch: writtenAt, publishIntervalSeconds: interval, rows: rows)
    }

    static func account(_ id: String, reserved: Bool = false, unattended: UnattendedState = .enabled,
                        configDir: String? = nil) -> InventoryAccount {
        var object = JSONObject()
        object.set(AccountField.id, .mint(id))
        object.set(AccountField.configDir, .mint(configDir ?? "/acct/\(id)"))
        object.set(AccountField.label, .mint(id))
        object.set(AccountField.interactiveReserved, .mint(reserved))
        object.set(AccountField.unattended, .mint(unattended.rawValue))
        object.set(AccountField.addedAt, .mint("2026-10-01T00:00:00Z"))
        return InventoryAccount(object)!
    }

    /// 예약된 cc 행.
    static var ccAccount: InventoryAccount { account("cc", reserved: true, unattended: .disabled) }

    /// 주어진 원인들로 판정불가인 센서스. 센 프로세스는 없다.
    static func undeterminable(_ configDir: String, _ causes: [UndeterminedReason]) -> DirLiveness {
        .undeterminable(resolvedPath: configDir, counted: .empty, causes: causes)
    }

    /// 프로세스 하나를 귀속하지 못한 원인. pid 와 이미지 이름은 행에 실리지 않아야 한다.
    static func process(_ cause: UndeterminedCause) -> UndeterminedReason {
        .process(UndeterminedProcess(pid: 4242, imageName: "claude", cause: cause))
    }

    /// 판독을 `usage.json` 바이트로 되돌린다. 없는 값은 키를 빼서 쓴다.
    static func encode(_ snapshot: BorrowUsageSnapshot) -> Data {
        func window(_ value: BorrowUsageWindow?) -> Any {
            guard let value else { return NSNull() }
            var object: [String: Any] = [:]
            if let u = value.utilization { object["utilization"] = u }
            if let o = value.observedAtEpoch { object["observed_at_epoch"] = o }
            if let r = value.resetsAtEpoch { object["resets_at_epoch"] = r }
            return object
        }
        var root: [String: Any] = ["schema": BorrowUsageSnapshot.schema]
        if let w = snapshot.writtenAtEpoch { root["written_at_epoch"] = w }
        if let i = snapshot.publishIntervalSeconds { root["publish_interval_s"] = i }
        root["accounts"] = snapshot.rows.map { row -> [String: Any] in
            var object: [String: Any] = [
                "windows": ["five_hour": window(row.fiveHour), "seven_day": window(row.sevenDay)],
                "org_hash": row.orgHash ?? NSNull(),
            ]
            if let id = row.id { object["id"] = id }
            if let dir = row.configDir { object["config_dir"] = dir }
            // 한도 없는 행만 싣는다 — 거짓인 행의 바이트는 이 키 전과 같다.
            if row.fiveHourUnlimited { object["five_hour_limit"] = ["state": "unlimited", "source": "manual"] }
            return object
        }
        return try! JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    /// 홈 조직 계정의 마지막 성공 수집 관측. 퍼센트는 0–100 으로 받아 분율로 옮기고, 없는 퍼센트는 응답이
    /// 보고하지 않은 창이다.
    static func homeObservation(org: String, session: Double?, weekly: Double?, observed: Int64,
                                sessionReset: Int64? = nil, weeklyReset: Int64? = nil) -> BorrowHomeObservation {
        func window(_ percent: Double?, _ reset: Int64?) -> UsageCollectionWindow? {
            percent.map { UsageCollectionWindow(utilization: $0 / 100, resetsAtEpoch: reset) }
        }
        return BorrowHomeObservation(orgHash: OrgHash(organizationUUID: org).value,
                                     success: UsageCollectionSuccess(fiveHour: window(session, sessionReset),
                                                                     sevenDay: window(weekly, weeklyReset),
                                                                     observedAtEpoch: observed))
    }
}

/// 정한 시각 고정 목록을 늘 돌려주는 판독기. `nil` 은 표를 읽지 못한 것이다.
struct FixedVisualPins: BorrowVisualPinSource {
    let pins: [BorrowVisualPin]?
    func liveVisualPins() -> [BorrowVisualPin]? { pins }
}

/// 차용 컨트롤러 시험의 판독·제출 가짜 한 벌. 값은 시험이 직접 놓고, 제출은 기록하며 각본 결과를 돌려준다.
///
/// 기본값은 「차용이 열린 깨끗한 상태」다 — 스위치 켜짐, 인벤토리는 예약 cc 행 하나, 빈 풀, 모든 디렉터리
/// 유휴, 임대 없음, 잠금 풀림.
final class BorrowControllerRig: @unchecked Sendable {
    private let lock = NSLock()
    private var usageData: Data?
    private var inventoryValue: [InventoryAccount]? = [BorrowPolicyFixture.ccAccount]
    private var enabledValue = true
    private var poolValue: PoolFile? = PoolFile()
    private var collectionValue: [BorrowHomeObservation] = []
    private var censusValue: [String: DirLiveness] = [:]
    private var refusedValue: Set<String> = []
    private var grantsValue: [String: (writtenAt: Int64, configDir: String?)] = [:]
    private var waitsValue: [BorrowLiveWait]? = []
    /// 보호 판독의 호출 순서별 응답. 다하면 마지막 응답을 되풀이하고, 비어 있으면 보호가 없다.
    private var haltHoldsValue: [[BorrowHaltHold]?] = []
    private var haltHoldReads = 0
    /// 시각 고정 판독의 호출 순서별 응답. 다하면 마지막 응답을 되풀이하고, 비어 있으면 고정이 없다.
    private var visualPinsValue: [[BorrowVisualPin]?] = []
    private var visualPinReads = 0
    /// 컨트롤러가 생존 신호로 쓴 틱 시각을 차례대로.
    private var beatsValue: [Int64] = []
    private var homeOrgValue: String? = "home-org"
    private var lockHeldValue = false
    private var requests: [MutationRequest] = []
    /// 기본은 실제 메커니즘이 차용에 성공했을 때의 모양이다.
    private var outcomeValue: MutationOutcome = .borrowTransitioned(
        BorrowTransition(lane: .cc, before: .none, after: .borrowed(.settle), donorID: "d1", notBeforeEpoch: nil))
    /// 제출마다 앞에서부터 하나씩 꺼내 돌려줄 결과. 비면 ``setOutcome(_:)`` 의 결과다.
    private var queuedOutcomes: [MutationOutcome] = []
    private var blockSubmissions = false
    private var parked: [CheckedContinuation<Void, Never>] = []

    let records: InMemoryBorrowRecordStore
    let audit = InMemoryAuditLog()
    let clock = TestEpochClock(BorrowPolicyFixture.now)

    init(record: BorrowRecordRead = .absent) {
        records = InMemoryBorrowRecordStore(record)
    }

    private func with<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    func setUsage(_ snapshot: BorrowUsageSnapshot?) { with { usageData = snapshot.map(BorrowPolicyFixture.encode) } }
    func setUsageData(_ data: Data?) { with { usageData = data } }
    func setInventory(_ accounts: [InventoryAccount]?) { with { inventoryValue = accounts } }
    func setEnabled(_ enabled: Bool) { with { enabledValue = enabled } }
    func setPool(_ pool: PoolFile?) { with { poolValue = pool } }
    func setCollection(_ observations: [BorrowHomeObservation]) { with { collectionValue = observations } }
    func setCensus(_ configDir: String, _ liveness: DirLiveness) { with { censusValue[configDir] = liveness } }
    /// 그 계정을 겨냥한 살아 있는 대기 예약을 둔다 — 그 계정의 그룹은 어느 단에서도 받지 않는다.
    func refuseAdmit(_ id: String) { with { _ = refusedValue.insert(id) } }
    /// 그 계정이 `writtenAt` 에 쓰인 살아 있는 `grant` 를 쥐게 한다. `configDir` 은 임대 기록의 디렉터리이고,
    /// 없으면 그 구성원의 인벤토리 디렉터리다.
    func grantLease(_ id: String, writtenAt: Int64, configDir: String? = nil) {
        with { grantsValue[id] = (writtenAt, configDir) }
    }
    func setWaits(_ waits: [BorrowLiveWait]?) { with { waitsValue = waits } }
    /// 보호 판독이 호출마다 차례로 낼 응답. 다하면 마지막 응답을 되풀이한다. 호출 횟수는 처음부터 다시 센다.
    func setHaltHolds(_ responses: [[BorrowHaltHold]?]) {
        with {
            haltHoldsValue = responses
            haltHoldReads = 0
        }
    }
    /// 보호 판독이 불린 횟수.
    var haltHoldReadCount: Int { with { haltHoldReads } }
    /// 시각 고정 판독이 호출마다 차례로 낼 응답. 다하면 마지막 응답을 되풀이한다. 호출 횟수는 처음부터 다시 센다.
    func setVisualPins(_ responses: [[BorrowVisualPin]?]) {
        with {
            visualPinsValue = responses
            visualPinReads = 0
        }
    }
    /// 생존 신호로 쓰인 틱 시각.
    var beats: [Int64] { with { beatsValue } }
    func setHomeOrg(_ org: String?) { with { homeOrgValue = org } }
    func setLockHeld(_ held: Bool) { with { lockHeldValue = held } }
    func setOutcome(_ outcome: MutationOutcome) { with { outcomeValue = outcome } }
    /// 다음 제출들의 결과를 차례로 정한다.
    func queueOutcomes(_ outcomes: [MutationOutcome]) { with { queuedOutcomes.append(contentsOf: outcomes) } }
    func setRecord(_ read: BorrowRecordRead) { records.set(read) }

    /// 제출을 붙잡아 둔다. ``releaseSubmissions()`` 가 풀 때까지 결과를 돌려주지 않는다.
    func holdSubmissions() { with { blockSubmissions = true } }
    func releaseSubmissions() {
        let waiting: [CheckedContinuation<Void, Never>] = with {
            blockSubmissions = false
            defer { parked = [] }
            return parked
        }
        for continuation in waiting { continuation.resume() }
    }

    var submitted: [MutationRequest] { with { requests } }
    var intents: [MutationIntent] { submitted.map(\.intent) }

    func events(_ name: String) -> [AuditEvent] { audit.recorded().filter { $0.event == name } }

    /// 쓰인 보류 행을 차례대로.
    var holds: [BorrowHoldRow] { events(BorrowController.Event.hold).map(BorrowHoldRow.init) }

    /// 차용 제출 행의 `tier`.
    var submittedTiers: [String?] {
        events(BorrowController.Event.submitted).map { event in
            guard case .string(let tier) = event.fields["tier"] else { return nil }
            return tier
        }
    }

    /// 이 가짜 한 벌로 배선. 잠금 탐침을 바꾸면 그것을 쓴다.
    func wiring(lock probe: (any BorrowLockProbing)? = nil) -> BorrowControllerWiring {
        BorrowControllerWiring(usage: Usage(rig: self), inventory: Inventory(rig: self), flag: Flag(rig: self),
                               records: records, pool: Pool(rig: self), collection: Collection(rig: self),
                               census: Census(rig: self), leases: Leases(rig: self), homeOrg: HomeOrg(rig: self),
                               lock: probe ?? Lock(rig: self), submitter: Submitter(rig: self), audit: audit,
                               clock: { [clock] in clock.now }, haltHolds: HaltHolds(rig: self),
                               visualPins: VisualPins(rig: self), heartbeat: Heartbeat(rig: self))
    }

    func controller(lock probe: (any BorrowLockProbing)? = nil) -> BorrowController {
        BorrowController(wiring: wiring(lock: probe))
    }

    private struct Usage: BorrowUsageSource {
        let rig: BorrowControllerRig
        func read() -> Data? { rig.with { rig.usageData } }
    }
    private struct Inventory: BorrowInventorySource {
        let rig: BorrowControllerRig
        func accounts() -> [InventoryAccount]? { rig.with { rig.inventoryValue } }
    }
    private struct Flag: BorrowSwitchSource {
        let rig: BorrowControllerRig
        func isEnabled() -> Bool { rig.with { rig.enabledValue } }
    }
    private struct Pool: BorrowPoolSource {
        let rig: BorrowControllerRig
        func read() -> PoolFile? { rig.with { rig.poolValue } }
    }
    private struct Collection: BorrowCollectionSource {
        let rig: BorrowControllerRig
        func observations() -> [BorrowHomeObservation] { rig.with { rig.collectionValue } }
    }
    private struct Census: BorrowCensusSource {
        let rig: BorrowControllerRig
        func liveness(of configDir: String) -> DirLiveness {
            rig.with { rig.censusValue[configDir] ?? .idle(resolvedPath: configDir) }
        }
    }
    private struct Leases: BorrowLeaseSource {
        let rig: BorrowControllerRig
        func classify(group: [BorrowGroupMember], toleratingGrantsWrittenBy bound: Int64?) -> RouterLeaseClassification {
            rig.with {
                if group.contains(where: { rig.refusedValue.contains($0.id) }) { return .liveWait }
                let grants = group.compactMap { member in
                    rig.grantsValue[member.id].map { (member: member, grant: $0) }
                }
                if grants.isEmpty { return .free }
                guard let bound, grants.allSatisfy({ $0.grant.writtenAt < bound }) else { return .youngGrant }
                return .agedGrants(members: grants.map {
                    BorrowGroupMember(id: $0.member.id, configDir: $0.grant.configDir ?? $0.member.configDir)
                })
            }
        }
        func liveWaits() -> [BorrowLiveWait]? { rig.with { rig.waitsValue } }
    }
    private struct HaltHolds: BorrowHaltHoldSource {
        let rig: BorrowControllerRig
        func liveHaltHolds() -> [BorrowHaltHold]? {
            rig.with {
                defer { rig.haltHoldReads += 1 }
                guard let last = rig.haltHoldsValue.last else { return [] }
                return rig.haltHoldReads < rig.haltHoldsValue.count ? rig.haltHoldsValue[rig.haltHoldReads] : last
            }
        }
    }
    private struct VisualPins: BorrowVisualPinSource {
        let rig: BorrowControllerRig
        func liveVisualPins() -> [BorrowVisualPin]? {
            rig.with {
                defer { rig.visualPinReads += 1 }
                guard let last = rig.visualPinsValue.last else { return [] }
                return rig.visualPinReads < rig.visualPinsValue.count ? rig.visualPinsValue[rig.visualPinReads] : last
            }
        }
    }
    private struct Heartbeat: BorrowControllerHeartbeatWriting {
        let rig: BorrowControllerRig
        func beat(at epoch: Int64) { rig.with { rig.beatsValue.append(epoch) } }
    }
    private struct HomeOrg: BorrowHomeOrgSource {
        let rig: BorrowControllerRig
        func orgHash(homeSlug: String) -> String? { rig.with { rig.homeOrgValue } }
    }
    private struct Lock: BorrowLockProbing {
        let rig: BorrowControllerRig
        func probe() -> LaneLockProbe { rig.with { rig.lockHeldValue ? .heldByOther : .free } }
    }
    private struct Submitter: BorrowSubmitting {
        let rig: BorrowControllerRig
        func submit(_ request: MutationRequest) async -> MutationOutcome {
            let hold = rig.with { () -> Bool in
                rig.requests.append(request)
                return rig.blockSubmissions
            }
            if hold {
                await withCheckedContinuation { continuation in
                    let parkedNow = rig.with { () -> Bool in
                        guard rig.blockSubmissions else { return false }
                        rig.parked.append(continuation)
                        return true
                    }
                    if !parkedNow { continuation.resume() }
                }
            }
            return rig.with { rig.queuedOutcomes.isEmpty ? rig.outcomeValue : rig.queuedOutcomes.removeFirst() }
        }
    }
}

/// 보류 감사 행 하나를 문자열 필드로 읽은 것. 없는 필드는 `nil` 이다.
struct BorrowHoldRow: Equatable, CustomStringConvertible {
    var stage: String?
    var reason: String?
    var accounts: [String: String]?
    var censusCauses: [String]?
    var pinnedCandidate: String?
    var pinRunID: String?

    init(stage: String?, reason: String?, accounts: [String: String]? = nil, censusCauses: [String]? = nil,
         pinnedCandidate: String? = nil, pinRunID: String? = nil) {
        self.stage = stage
        self.reason = reason
        self.accounts = accounts
        self.censusCauses = censusCauses
        self.pinnedCandidate = pinnedCandidate
        self.pinRunID = pinRunID
    }

    init(_ event: AuditEvent) {
        func string(_ value: AuditValue?) -> String? {
            guard case .string(let text) = value else { return nil }
            return text
        }
        stage = string(event.fields["stage"])
        reason = string(event.fields["reason"])
        if case .object(let object) = event.fields["accounts"] {
            accounts = object.compactMapValues { string($0) }
        }
        if case .array(let values) = event.fields["census_causes"] {
            censusCauses = values.compactMap { string($0) }
        }
        pinnedCandidate = string(event.fields["pinned_candidate"])
        pinRunID = string(event.fields["pin_run_id"])
    }

    var description: String {
        "\(stage ?? "-")/\(reason ?? "-") \(accounts?.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } ?? []) "
            + "\(censusCauses ?? []) pin=\(pinnedCandidate ?? "-")@\(pinRunID ?? "-")"
    }
}
