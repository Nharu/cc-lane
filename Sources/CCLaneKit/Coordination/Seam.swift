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
public protocol ChildProcessSpawning: Sendable {
    func run(_ launchPath: String, arguments: [String], timeout: Duration) throws -> ChildProcessResult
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
public protocol MutationMechanism: Sendable {
    func observe(_ lane: LaneID) throws -> LaneObservation                                                    // CAS용 라이브 읽기
    func apply(_ intent: MutationIntent, spawn: any ChildProcessSpawning) async throws -> MutationApplyResult // rebind→.rebound, refresh→.refreshed
    func rollback(_ lane: LaneID, spawn: any ChildProcessSpawning) async throws -> RollbackReport             // lane-bearing만
    func verify(_ intent: MutationIntent, spawn: any ChildProcessSpawning) async throws                       // intent-parameterized
}

/// apply 결과 — MutationOutcome 성공 분기와 isomorphic.
public enum MutationApplyResult: Sendable, Equatable {
    case rebound(LaneBinding)     // rebind → .applied(LaneBinding)로 매핑
    case refreshed(slug: String)  // refresh → .refreshed(slug)로 매핑
}
