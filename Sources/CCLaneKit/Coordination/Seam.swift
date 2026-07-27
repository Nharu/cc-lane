import Foundation
import os

/// state.json 영속(T9 의존). 코디네이터 의존 아님. concrete StateStore가 준수.
public protocol StateStoring<Durable, Derived>: Sendable {
    associatedtype Durable: Codable & Sendable
    associatedtype Derived: Codable & Sendable
    func loadDurable() throws -> Durable?                 // durable authoritative, derived 되읽기 없음
    func write(durable: Durable, derived: Derived) throws // 앱-전용, post-mutation
}

/// append는 lock-free + 경고로 삼킴. 호출자에 절대 throw 안 함.
public protocol AuditLogWriting: Sendable {
    func append(_ event: AuditEvent)
    func rotateIfNeeded()                                 // withLaneLock이 txn 끝에 호출
}

public extension AuditLogWriting {
    /// 편의 — seam 소비자가 AuditEvent 조립 없이 호출.
    func append(event: String, actor: AuditActor, fields: [String: AuditValue]) {
        append(AuditEvent(event: event, actor: actor, fields: fields))
    }
}

/// writeAtomic — 사이드카 등에.
public protocol AtomicFileWriting: Sendable {
    func writeAtomic(_ data: Data, to url: URL) throws
}

/// 프로덕션 conformer(StoreIO는 static 메서드 enum이라 직접 준수 불가). 사이드카 기본 0600·.standard.
public struct FileSystemAtomicWriter: AtomicFileWriting {
    public init() {}
    public func writeAtomic(_ data: Data, to url: URL) throws {
        try StoreIO.writeAtomic(data, to: url, permissions: .ownerReadWrite, durability: .standard)
    }
}

/// 회전-vs-회전 직렬화 전용 짧은 sync 임계 구역 실행(비재귀, await 구간 미보유).
public protocol LaneLockRunner: Sendable {
    func withLaneLockHeld<T>(_ body: () throws -> T) rethrows -> T
}

/// AuditLog 회전 락의 standalone 프로덕션 conformer. process-local os_unfair_lock 하나로
/// 회전-vs-회전을 직렬화한다(비재귀·await 미보유). 코디네이터와 무관하게 AuditLog보다 먼저 생성.
public final class RotationGuard: LaneLockRunner, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    public init() {}
    public func withLaneLockHeld<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

/// 모든 자격증명 서브프로세스가 통과. setpgid + 하드 타임아웃.
///
/// 요구사항은 4-arg 하나뿐이고 3-arg는 아래 편의 extension이다. 반대 배치(extension이 4-arg의
/// 기본 구현을 제공)를 택하지 않은 이유는, 그 형태라면 갱신하지 않은 conformer가 `onSpawn`을
/// 한 번도 호출하지 않으면서 **컴파일 신호가 전혀 없고**, 그 결과 유기 시점의 자식 pid 보고가
/// 다시 구조적 0으로 되돌아가기 때문이다. Swift는 프로토콜 요구사항의 기본 인자를 금지하므로
/// 3-arg는 default parameter가 아니라 extension이어야 한다.
public protocol ChildProcessSpawning: Sendable {
    /// `onSpawn`은 spawn이 성공한 직후·모든 blocking 이전에 정확히 한 번 호출되며, throw 경로에서는
    /// 호출되지 않는다. 호출자의 스레드에서 동기 실행되므로 논블로킹이어야 한다.
    func run(_ launchPath: String, arguments: [String], timeout: Duration,
             onSpawn: @Sendable (pid_t) -> Void) throws -> ChildProcessResult
}

public extension ChildProcessSpawning {
    /// pid를 관측할 필요가 없는 호출자를 위한 편의 오버로드.
    func run(_ launchPath: String, arguments: [String], timeout: Duration) throws -> ChildProcessResult {
        try run(launchPath, arguments: arguments, timeout: timeout, onSpawn: { _ in })
    }
}

/// in-flight 자격증명 자식 pid의 락 보호 미러. 유기된 변형이 어떤 자식을 남겼는지 보고하는 데만 쓴다.
///
/// **값은 보고 전용이며 절대 kill 대상이 아니다** — `run`은 반환·throw 전에 단일 tail reap을
/// 수행하므로 그 순간부터 커널이 pid/pgid를 재사용할 수 있고, 재사용된 값에 시그널을 보내면
/// 무관한 프로세스를 죽인다.
///
/// 반드시 **참조 타입**이어야 한다 — `BoundChildSpawner`가 struct라, 값 타입 미러였다면 복사마다
/// 상태가 발산해 코디네이터가 아무도 쓰지 않은 미러를 읽게 된다.
public final class ChildProcessTracker: Sendable {
    private let state = OSAllocatedUnfairLock<[pid_t]>(initialState: [])

    public init() {}

    /// 오래된 순의 in-flight pid 목록.
    public func inFlightPids() -> [pid_t] { state.withLock { $0 } }

    func register(_ pid: pid_t) { state.withLock { $0.append(pid) } }

    func release(_ pid: pid_t) {
        state.withLock { pids in
            if let index = pids.firstIndex(of: pid) { pids.remove(at: index) }
        }
    }
}

/// 코디네이터가 `securitySpawnTimeout`을 **값에 바인딩해** mechanism에 건네는 래퍼.
///
/// mechanism이 부르는 메서드에는 timeout 파라미터가 없다 — 그것이 곧 "mechanism은 timeout을
/// 공급할 방법이 구조적으로 없다"의 실현이며, 하류가 각자 2초를 하드코딩하게 만드는 false
/// affordance를 제거한다. tracker 배선도 이 타입이 소유하므로 프로덕션 conformer는 tracker를
/// 알지 못한다.
///
/// Swift 6 언어 모드에서 public 타입에는 암묵 `Sendable` 적합이 주어지지 않으므로 명시 선언한다 —
/// 이 적합은 표면 안정성이 아니라 데드라인 헬퍼의 `@Sendable` 클로저 캡처에서 실제 컴파일 에러로
/// 강제되며, 저장 프로퍼티인 tracker의 `Sendable`까지 전이적으로 요구한다.
public struct BoundChildSpawner: Sendable {
    private let spawner: any ChildProcessSpawning
    private let timeout: Duration
    private let tracker: ChildProcessTracker

    public init(spawner: any ChildProcessSpawning, timeout: Duration, tracker: ChildProcessTracker) {
        self.spawner = spawner
        self.timeout = timeout
        self.tracker = tracker
    }

    /// 바인딩된 timeout으로 자식을 띄운다. 반환·throw **양 경로에서** pid를 미러에서 제거한다 —
    /// throw 경로를 빠뜨리면 유령 항목이 남아 미러가 단조 증가하고, 이미 끝난 spawn의 낡은 pid가
    /// 보고된다(그 시점의 pid는 커널이 재사용해 무관한 프로세스를 가리킨다).
    public func run(_ launchPath: String, arguments: [String]) throws -> ChildProcessResult {
        let tracker = self.tracker
        let recorded = OSAllocatedUnfairLock<pid_t?>(initialState: nil)
        defer { if let pid = recorded.withLock({ $0 }) { tracker.release(pid) } }
        return try spawner.run(launchPath, arguments: arguments, timeout: timeout,
                               onSpawn: { pid in
                                   recorded.withLock { $0 = pid }
                                   tracker.register(pid)
                               })
    }
}

public struct ChildProcessResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data
    public let pid: pid_t
    public init(exitCode: Int32, stdout: Data, stderr: Data, pid: pid_t) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.pid = pid
    }
}

/// T6 rebind/rollback/backup, T7 refresh. 코디네이터를 메커니즘 무관하게 한다.
///
/// 스텝은 코디네이터의 데드라인 이후 **유기될 수 있다** — 완료됐거나 롤백 가능한 상태를 남겨야
/// 하며 호출자가 아직 듣고 있다고 가정해선 안 된다. 또한 같은 intent의 **반복 호출이 안전해야**
/// 한다(게이트 대기 중 누적된 롤백은 병합되지 않고 순차로 전부 실행된다).
///
/// `observe`는 동기 계약이다 — 라이브 설정 파일의 로컬 읽기이며 데드라인 밖에서 호출된다.
public protocol MutationMechanism: Sendable {
    func observe(_ lane: LaneID) throws -> LaneObservation                                              // CAS용 라이브 읽기
    func apply(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws -> MutationApplyResult  // rebind→.rebound, refresh→.refreshed
    func rollback(_ lane: LaneID, spawn: BoundChildSpawner) async throws -> RollbackReport              // lane-bearing만
    func verify(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws                        // intent-parameterized
}

/// apply 결과 — MutationOutcome 성공 분기와 isomorphic.
public enum MutationApplyResult: Sendable, Equatable {
    case rebound(LaneBinding)     // rebind → .applied(LaneBinding)로 매핑
    case refreshed(slug: String)  // refresh → .refreshed(slug)로 매핑
}
