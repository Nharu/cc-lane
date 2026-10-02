import Foundation
import os

/// state.json 영속(T9 의존). 코디네이터 의존 아님. concrete StateStore가 준수.
package protocol StateStoring<Durable, Derived>: Sendable {
    associatedtype Durable: Codable & Sendable
    associatedtype Derived: Codable & Sendable
    func loadDurable() throws -> Durable?                 // durable authoritative, derived 되읽기 없음
    func write(durable: Durable, derived: Derived) throws // 앱-전용, post-mutation
}

/// append는 lock-free + 경고로 삼킴. 호출자에 절대 throw 안 함.
///
/// **회전 계약은 여기서 방식을 규정하지 않는다.** 이 프로토콜이 요구하는 것은 "로그가 무한히 자라지
/// 않는다"이고 호출자가 의존해도 되는 것도 거기까지다. 세대 파일 시프트를 쓰지 않는 conformer
/// (크기 기반 truncate, 시스템 로그 백엔드)도 이 프로토콜을 완전히 만족하므로, 특정 구현 하나의
/// 사실인 세대 무결성을 여기 적으면 그 conformer가 **거짓 계약을 상속**한다. 세대 보장은 그것을
/// 실제로 제공하는 conformer의 doc이 소유한다.
package protocol AuditLogWriting: Sendable {
    func append(_ event: AuditEvent)
    func rotateIfNeeded()                                 // 변형 종단이 txn 끝에 호출
    /// 유실된 append 수. 감사 추적의 구멍은 이 값으로만 관측된다.
    ///
    /// **기본 구현을 주지 않는다.** `0`을 기본값으로 주면 유실을 세지 않는 conformer가 "유실 없음"을
    /// 적극적으로 주장하게 되고, 그 거짓 주장은 유실이 실제로 일어난 순간과 구별되지 않는다.
    var droppedAppends: Int { get }
}

package extension AuditLogWriting {
    /// 편의 — seam 소비자가 AuditEvent 조립 없이 호출.
    func append(event: String, actor: AuditActor, fields: [String: AuditValue]) {
        append(AuditEvent(event: event, actor: actor, fields: fields))
    }
}

/// writeAtomic — 사이드카 등에.
package protocol AtomicFileWriting: Sendable {
    func writeAtomic(_ data: Data, to url: URL) throws
}

/// 프로덕션 conformer(StoreIO는 static 메서드 enum이라 직접 준수 불가). 사이드카 기본 0600·.standard.
package struct FileSystemAtomicWriter: AtomicFileWriting {
    package init() {}
    package func writeAtomic(_ data: Data, to url: URL) throws {
        try StoreIO.writeAtomic(data, to: url, permissions: .ownerReadWrite, durability: .standard)
    }
}

/// 자식 프로세스 seam의 에러 택소노미.
///
/// `ProcessGroupSpawner` 안의 중첩 타입이 아니라 seam 타입인 이유는, 하류 conformer가 같은 실패를
/// 자기 이름으로 다시 만들면 소비자가 구현마다 다른 타입을 매칭해야 하기 때문이다.
package enum ChildSpawnError: Error, Equatable, Sendable {
    /// 파이프 생성 실패. 자식은 **시작되지 않았다**.
    case pipeFailed(errno: Int32)
    /// posix_spawn 실패(존재하지 않는 실행 파일·file_actions 준비 실패 포함). 자식은 **시작되지 않았다**.
    case spawnFailed(rc: Int32)
    /// 단일 tail reap 실패. 자식은 실행됐고 **종료 상태가 미상**이다.
    case waitFailed(errno: Int32)
    /// 캡처가 **스트림당** 상한을 넘어 우리가 읽기를 중단했다. `limit`은 이 에러가 생성된 시점에
    /// 걸려 있던 상한이며, 감사 레코드는 상수 변경보다 오래 살기 때문에 사후 복구 불가능한 정보는
    /// 이것뿐이다(캡처량은 구조적으로 `limit + 최대 한 버퍼`에 고정된다).
    /// `exitCode`는 141(우리가 파이프를 닫아 자식이 SIGPIPE로 죽음) 또는 143(우리 kill)이며,
    /// **둘의 구분이 도구의 성질을 말한다** — 파이프 닫힘에 죽었는가, 무시하고 살아남았는가.
    /// 조치 축: 도구의 출력 폭주. **타임아웃 조정은 무관하다.**
    case outputTooLarge(pid: pid_t, exitCode: Int32, limit: Int)
    /// drain이 EOF 없이 이탈했다(데드라인·읽기 실패·워커 미완). 우리가 자식을 죽였다면 커널이
    /// write-end를 닫으므로 EOF가 와야 한다 — 그런데도 EOF가 없다는 것은 **그룹 밖 소유자**
    /// (탈출한 손자)의 존재를 뜻한다. `killedByTimeout`이 true면 `exitCode`는 우리가 보낸 신호의
    /// 코드이고, false면 자식이 스스로 종료한 코드다.
    /// 조치 축: 파이프 소유자 조사. **타임아웃 조정은 무관하다** — 그룹 밖 소유자는 어떤 타임아웃에서도
    /// EOF를 주지 않는다.
    case outputDrainTimedOut(pid: pid_t, exitCode: Int32, killedByTimeout: Bool)
    /// 자식이 `timeout` 안에 끝나지 않아 **우리가** 그룹을 종료시켰고 출력은 완전했다(정상 EOF).
    /// 종료 코드는 담지 않는다 — 143/137은 우리 신호의 코드이며 도구에 대해 아무것도 말하지 않는다.
    /// 조치 축: 타임아웃 상향 또는 도구 지연 조사.
    case killedByTimeout(pid: pid_t)

    /// 자식이 실행됐을 수 있는가 = **부작용이 일어났을 수 있는가**. 앞 둘 false, 뒤 넷 true.
    package var childMayHaveRun: Bool {
        switch self {
        case .pipeFailed, .spawnFailed:
            return false
        case .waitFailed, .outputTooLarge, .outputDrainTimedOut, .killedByTimeout:
            return true
        }
    }

    /// 안정 문자열.
    package var errorCode: String {
        switch self {
        case .pipeFailed:          return "SPAWN_PIPE_FAILED"
        case .spawnFailed:         return "SPAWN_FAILED"
        case .waitFailed:          return "SPAWN_WAIT_FAILED"
        case .outputTooLarge:      return "SPAWN_OUTPUT_TOO_LARGE"
        case .outputDrainTimedOut: return "SPAWN_OUTPUT_TRUNCATED"
        case .killedByTimeout:     return "SPAWN_TIMED_OUT"
        }
    }
}

/// 모든 자격증명 서브프로세스가 통과. setpgid + 하드 타임아웃.
///
/// 요구사항은 4-arg 하나뿐이고 3-arg는 아래 편의 extension이다. 반대 배치(extension이 4-arg의
/// 기본 구현을 제공)를 택하지 않은 이유는, 그 형태라면 갱신하지 않은 conformer가 `onSpawn`을
/// 한 번도 호출하지 않으면서 **컴파일 신호가 전혀 없고**, 그 결과 유기 시점의 자식 pid 보고가
/// 다시 구조적 0으로 되돌아가기 때문이다. Swift는 프로토콜 요구사항의 기본 인자를 금지하므로
/// 3-arg는 default parameter가 아니라 extension이어야 한다.
///
/// **conformer는 3-arg 오버로드를 재선언하지 않는다.** 재선언하면 정적 타입이 `any
/// ChildProcessSpawning`인 경유 경로는 extension 구현을, concrete 타입인 경로는 재선언 구현을
/// 실행해 **같은 호출이 경유 경로에 따라 다른 코드로 간다**(컴파일 경고 0).
package protocol ChildProcessSpawning: Sendable {
    /// `onSpawn`은 spawn이 성공한 직후·모든 blocking 이전에 정확히 한 번 호출되며, throw 경로에서는
    /// 호출되지 않는다. 호출자의 스레드에서 동기 실행되므로 논블로킹이어야 한다.
    func run(_ launchPath: String, arguments: [String], timeout: Duration,
             onSpawn: @Sendable (pid_t) -> Void) throws -> ChildProcessResult
}

package extension ChildProcessSpawning {
    /// pid를 관측할 필요가 없는 호출자를 위한 편의 오버로드.
    func run(_ launchPath: String, arguments: [String], timeout: Duration) throws -> ChildProcessResult {
        try run(launchPath, arguments: arguments, timeout: timeout, onSpawn: { _ in })
    }
}

/// in-flight 자격증명 자식 pid의 락 보호 미러. 유기된 변형이 어떤 자식을 남겼는지 보고하는 데만 쓴다.
///
/// 반드시 **참조 타입**이어야 한다 — `BoundChildSpawner`가 struct라, 값 타입 미러였다면 복사마다
/// 상태가 발산해 코디네이터가 아무도 쓰지 않은 미러를 읽게 된다.
package final class ChildProcessTracker: Sendable {
    private let state = OSAllocatedUnfairLock<[pid_t]>(initialState: [])

    package init() {}

    /// 오래된 순의 in-flight pid 목록.
    ///
    /// **값은 보고 전용이며 절대 kill 대상이 아니다.** `run`은 반환·throw 전에 단일 tail reap을
    /// 수행하므로 그 순간부터 커널이 pid/pgid를 재사용할 수 있고, 재사용된 값에 시그널을 보내면
    /// 무관한 프로세스를 죽인다. 이 경고는 타입 doc이 아니라 **여기** 있어야 한다 — 호출부에서
    /// quick-help로 보이는 것은 메서드의 doc이다.
    package func inFlightPids() -> [pid_t] { state.withLock { $0 } }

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
/// Swift 6 언어 모드에서 타입에는 암묵 `Sendable` 적합이 주어지지 않으므로 명시 선언한다 —
/// 이 적합은 표면 안정성이 아니라 데드라인 헬퍼의 `@Sendable` 클로저 캡처에서 실제 컴파일 에러로
/// 강제되며, 저장 프로퍼티인 tracker의 `Sendable`까지 전이적으로 요구한다.
package struct BoundChildSpawner: Sendable {
    private let spawner: any ChildProcessSpawning
    private let timeout: Duration
    private let tracker: ChildProcessTracker

    package init(spawner: any ChildProcessSpawning, timeout: Duration, tracker: ChildProcessTracker) {
        self.spawner = spawner
        self.timeout = timeout
        self.tracker = tracker
    }

    /// tracker를 몰라도 되는 호출자를 위한 편의 이니셜라이저. 자기 mechanism을 테스트하려는
    /// 하류가 미러의 존재 이유를 알지 않고도 seam을 조립할 수 있게 한다.
    package init(spawner: any ChildProcessSpawning, timeout: Duration) {
        self.init(spawner: spawner, timeout: timeout, tracker: ChildProcessTracker())
    }

    /// 바인딩된 timeout으로 자식을 띄운다. 반환·throw **양 경로에서** pid를 미러에서 제거한다 —
    /// throw 경로를 빠뜨리면 유령 항목이 남아 미러가 단조 증가하고, 이미 끝난 spawn의 낡은 pid가
    /// 보고된다(그 시점의 pid는 커널이 재사용해 무관한 프로세스를 가리킨다).
    ///
    /// **`async`인 것이 계약이다.** 아래 conformer의 `run`은 최대 `timeout + 0.9초` 동안 동기
    /// blocking하는데, 이 표면이 동기이면 그 blocking이 호출자의 스레드 — 협력 스레드풀의 워커 —
    /// 위에서 일어나고 풀이 그만큼 좁아진다. 그래서 blocking을 **전용 `Thread`로** 오프로드하고
    /// 그 완료를 continuation으로 잇는다.
    ///
    /// 오프로드 대상이 `DispatchQueue`가 아닌 이유는 성능이 아니다. 사설 직렬 큐는 포화 상태에서
    /// blocking 본문의 시작이 정확히 앞 블록 길이만큼 밀리고, concurrent 큐의 즉시성은 문서화되지
    /// 않은 overcommit 동작에 기댄다 — 문서화되지 않은 풀 동작에 안전성을 의존하지 않는다는 것이
    /// 이 계약의 출발점이었으므로 같은 규율을 오프로드 대상에도 적용한다.
    package func run(_ launchPath: String, arguments: [String]) async throws -> ChildProcessResult {
        let spawner = self.spawner
        let timeout = self.timeout
        let tracker = self.tracker
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ChildProcessResult, any Error>) in
            let thread = Thread {
                let recorded = OSAllocatedUnfairLock<pid_t?>(initialState: nil)
                let outcome: Result<ChildProcessResult, any Error>
                do {
                    let result = try spawner.run(launchPath, arguments: arguments, timeout: timeout,
                                                 onSpawn: { pid in
                                                     recorded.withLock { $0 = pid }
                                                     tracker.register(pid)
                                                 })
                    outcome = .success(result)
                } catch {
                    outcome = .failure(error)
                }
                // resume 이전에 미러를 정리한다. 뒤로 미루면 이미 끝난 spawn의 pid가 잠깐 동안
                // in-flight로 보고되는 창이 생기고, 그 창은 데드라인 발화와 겹칠 수 있다.
                if let pid = recorded.withLock({ $0 }) { tracker.release(pid) }
                continuation.resume(with: outcome)
            }
            thread.name = "cc-lane.spawner.bound"
            thread.stackSize = 512 * 1024
            thread.start()
        }
    }
}

/// 자식 프로세스 실행 결과.
///
/// **`stdout`/`stderr`가 비어 있다는 것은 자식이 아무것도 쓰지 않았다는 뜻일 수도, 자식의 스트림이
/// 우리 파이프에 연결되지 않았다는 뜻일 수도 있으며 이 타입은 후자를 구분하지 못한다.** 후자는
/// 부모의 fd 1·2가 닫힌 채 spawn될 때 발생하며, 스포너가 spawn 전에 파이프 fd를 3 이상으로
/// 정규화해 **발생 조건 자체를 없앤다**(탐지가 아니다 — 런타임 신호는 존재하지 않는다).
package struct ChildProcessResult: Sendable, Equatable {
    package let exitCode: Int32
    package let stdout: Data
    package let stderr: Data
    /// 수확이 **끝난** 자식의 pid. **시그널 대상으로 삼지 마라** — 수확 시점부터 커널이 이 값을
    /// 재사용할 수 있어 무관한 프로세스를 죽이게 된다. 상관 식별자·로그 용도로만 쓴다.
    package let pid: pid_t
    package init(exitCode: Int32, stdout: Data, stderr: Data, pid: pid_t) {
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
package protocol MutationMechanism: Sendable {
    /// CAS용 라이브 읽기.
    ///
    /// **동기 계약이며 무바운드 blocking을 발행해서는 안 된다.** 이 호출은 게이트와 레인 락을 보유한
    /// 구간에서 코디네이터의 데드라인 **밖에** 실행되므로, 여기서 막히면 어떤 상한도 그것을 끊지
    /// 못하고 미러에도 나타나지 않는다. 라이브 설정 파일의 로컬 읽기 정도만 허용된다.
    func observe(_ lane: LaneID) throws -> LaneObservation
    func apply(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws -> MutationApplyResult  // rebind→.rebound, refresh→.refreshed, migrate→.migrated
    func rollback(_ lane: LaneID, spawn: BoundChildSpawner) async throws -> RollbackEffect              // lane-bearing만
    func verify(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws                        // intent-parameterized
}

/// mechanism 롤백이 실제로 수행한 일.
///
/// **트리거도 레인도 담지 않는다** — 롤백을 왜 하는지와 어느 레인인지는 호출자(코디네이터)의
/// 권위값이고, mechanism이 채워 넣은 값은 늘 폐기됐다. 에코를 남겨 두면 코디네이터가 자기 권위값
/// 대신 에코를 신뢰해 exit 2 payload로 흘려보내는 경로가 열린다.
package struct RollbackEffect: Sendable, Equatable {
    package let restoredGeneration: Int
    package init(restoredGeneration: Int) {
        self.restoredGeneration = restoredGeneration
    }
}

/// apply 결과 — MutationOutcome 성공 분기와 isomorphic.
package enum MutationApplyResult: Sendable, Equatable {
    case rebound(LaneBinding)     // rebind → .applied(LaneBinding)로 매핑
    case refreshed(slug: String)  // refresh → .refreshed(slug)로 매핑
    /// migrate → .applied(LaneBinding)로 매핑. rebind와 같은 결과 케이스를 쓰는 이유는 결과 형상이
    /// 실제로 같기 때문이다 — 무엇이 일어났는지는 감사 로그와 사이드카의 intent가 나른다.
    case migrated(LaneBinding)
    /// 차용 의도 셋 → .borrowTransitioned 로 매핑. 할 일이 없었으면 `before == after` 다.
    case borrowTransitioned(BorrowTransition)
}

/// 반환 마지막 단계가 부르는 사용량 발행. 발행이 cc 행의 계정을 홈으로 되돌려 써야 라우터가 기증자를
/// 다시 고를 수 있으므로, 차용 메커니즘은 발행기를 직접 만들지 않고 이 자리로 받는다.
///
/// 던지는 오류는 메커니즘이 `BorrowStepFailure.publishFailed` 로 접는다 — 단계를 유지하고 다음 진행이
/// 다시 발행한다.
package protocol BorrowPublishing: Sendable {
    func publishOnce(now: Date) throws
}
