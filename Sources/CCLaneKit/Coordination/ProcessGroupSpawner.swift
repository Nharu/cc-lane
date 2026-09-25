import Darwin
import Foundation
import os

/// 프로덕션 ChildProcessSpawning conformer. 자식을 자기 프로세스 그룹 리더로 spawn(pgid==자식 pid)한다.
///
/// 자식은 file actions가 명시한 fd 0·1·2 밖의 기술자를 **하나도 상속하지 않는다**
/// (`POSIX_SPAWN_CLOEXEC_DEFAULT`). 이 모듈 밖에서 `FD_CLOEXEC` 없이 연 기술자 — Foundation
/// `Pipe`의 fd를 포함해, 같은 프로세스에서 자격 증명 출력을 나르는 파이프 — 도 자식에 닿지 않는다.
/// fd 0은 `/dev/null`을 읽기 전용으로 연다. 비워 두면 자식이 처음 여는 파일이 fd 0에 착지해
/// 표준 입력으로 오독된다.
///
/// `run`은 *취소 가능*이 아니라 **자기 바운드**다 — 벽시계 상한은 `timeout + 0.90s`이고, 그 상한은
/// 아래 상수들의 합에서 나온다. 자식이 정상 종료해도 손자가 파이프 write-end를 상속하면 EOF가 오지
/// 않으므로, 수확 후 drain을 무바운드로 두면 영구 hang이 된다.
///
/// bounded-run 계약:
///  (iv)  수확 실패는 exit 0이 아니라 타입 있는 실패다(`ChildSpawnError.waitFailed(errno:)`)
///  (v)   `run`은 불완전한 출력을 정상 반환하지 않는다 — **부분 데이터는 어떤 실패 경로에서도
///        첨부하지 않는다**. 불완전의 사유는 셋이며 각각 별도 케이스로 구분된다:
///          · 캡처가 스트림당 상한을 넘었다              → `outputTooLarge(pid:exitCode:limit:)`
///          · drain이 EOF 없이 데드라인·읽기 실패로 이탈 → `outputDrainTimedOut(pid:exitCode:killedByTimeout:)`
///          · 하드 타임아웃으로 우리가 그룹을 종료시켰다 → `killedByTimeout(pid:)`
///        둘 이상이 동시에 성립하면 **위 순서로 우선한다** — 상위가 하위를 설명하지 못할 때
///        하위가 이긴다. `killedByTimeout`은 출력이 상한 미만이고 정상 EOF인 경우에도 발생한다:
///        우리가 자식을 죽이면 커널이 write-end를 닫아 drain이 정상 EOF를 보므로, 절단 플래그만
///        으로는 잡히지 않는다. 반대로 `killedByTimeout=true`인데도 EOF가 오지 않았다면 그것은
///        타임아웃으로 설명되지 않는 잉여 정보이므로 `outputDrainTimedOut`이 이긴다.
///        `exitCode`는 케이스마다 뜻이 다르다 — `outputTooLarge`의 141(SIGPIPE) 대 143(우리
///        SIGTERM)은 "도구가 우리 파이프 닫힘에 죽었는가"를 갈라내므로 도구의 성질이다. 반면
///        `killedByTimeout`은 우리가 어느 단계에서 죽였는지만 알려주므로 exitCode를 **싣지
///        않는다**. `outputDrainTimedOut`의 exitCode는 143(우리 SIGTERM)과 도구의 실제 코드로
///        갈리며, 그 둘을 구분하는 유일한 수단이 `killedByTimeout` 플래그다.
///        이 조항이 덮는 것은 **불완전한 출력**이다. 빈 출력은 부분 데이터가 아니므로 이 조항을
///        위반하지 않으면서 정상 완료와 구분되지 않는다: 부모의 fd 1·2가 닫힌 채로 spawn되면
///        파이프가 1·2에 착지해 file_actions의 addclose가 방금 dup2한 자식의 표준 스트림을 닫고,
///        자식의 write가 EBADF로 실패한다. 그러면 drain은 0바이트 EOF를 정상 종단으로 보고
///        `run`은 빈 출력을 성공으로 반환한다. **`DrainOutcome`은 이 arm을 탐지하지 못한다** —
///        0바이트 EOF는 출력이 없는 정상 자식과 같은 값을 만들므로 어떤 케이스를 추가해도
///        구분되지 않는다. 따라서 이 타입을 "모든 절단 표면을 덮는다"고 인용해선 안 된다. 이 arm은
///        탐지가 아니라 제거로 닫는다 — spawn 전에 네 파이프 fd를 `F_DUPFD_CLOEXEC`로 3 이상에
///        정규화하면 조건 자체가 성립하지 않는다.
///  (vii) 캡처 상한은 **스트림당 누적 바이트**다 — 두 스트림의 합이 아니며, 상주 메모리(RSS)가
///        아니다(압축 가능 출력에서 RSS는 적재 바이트를 과소표시한다). 판정은 읽기 단위로 하므로
///        실제 캡처는 상한을 **최대 한 읽기 버퍼만큼** 초과할 수 있다. 상한 초과는 절단이 아니라
///        **실패**다 — 상한에 걸린 출력을 반환하는 경로는 존재하지 않는다.
///
/// (v)의 "부분 데이터는 어떤 실패 경로에서도 첨부하지 않는다"와 (vii)의 "상한 초과는 절단이 아니라
/// 실패다"는 **약화 불가**다 — 이 둘이 함께 `run`의 반환 경로를 "완전한 출력" 하나로 못박으며,
/// 어느 한쪽이라도 "…할 수 있다"로 완화되면 `ChildProcessResult`에 절단 여부 필드가 없다는 사실이
/// 곧 하류의 무신호 오소비가 된다.
package struct ProcessGroupSpawner: ChildProcessSpawning {

    /// 타임아웃 경로에서 SIGTERM 후 SIGKILL까지의 유예.
    private static let terminationGrace: TimeInterval = 0.2
    /// 사다리 1단계 — EOF 대기.
    private static let residualDrainGrace: TimeInterval = 0.25
    /// 사다리 2·3단계 각각의 대기.
    private static let postKillGrace: TimeInterval = 0.2
    /// 마지막 단계 여유.
    private static let slack: TimeInterval = 0.05

    /// 스트림당 캡처 상한.
    ///
    /// **비공개 상수이며 동결 표면이 아니다** — 설정 가능하게 만들면 하류가 상한을 낮춰 정상
    /// 자격증명 출력을 잘라낼 수 있고, 그 실패는 `outputTooLarge`로 나타나 도구 문제로 오독된다.
    /// `ChildSpawnError.outputTooLarge`의 `limit` 페이로드가 "이 에러가 생성된 시점에 걸려 있던
    /// 상한"인 이유는 설정 가능해서가 아니라 **상수가 릴리스 간에 바뀔 수 있고 감사 레코드는
    /// 그보다 오래 살기 때문**이다.
    private static let maxCaptureBytes = 8 * 1024 * 1024

    package init() {}

    /// 유일한 실제 구현(3-arg 호출 표면은 프로토콜 extension이 위임으로 제공한다 —
    /// 두 개의 독립 spawn 경로를 만들지 않는다). `onSpawn`은 spawn 성공 직후·모든 blocking 이전에 정확히 한 번 호출되며,
    /// throw 경로에서는 호출되지 않는다. 콜백은 이 스레드에서 동기 호출되므로 논블로킹이어야 한다.
    package func run(_ launchPath: String, arguments: [String], timeout: Duration,
                     onSpawn: @Sendable (pid_t) -> Void) throws -> ChildProcessResult {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        if pipe(&outPipe) != 0 { throw ChildSpawnError.pipeFailed(errno: errno) }
        if pipe(&errPipe) != 0 {
            let captured = errno
            close(outPipe[0]); close(outPipe[1])
            throw ChildSpawnError.pipeFailed(errno: captured)
        }
        // 네 파이프 fd를 3 이상으로 정규화한다. 0/1/2에 착지하면 아래 file_actions의 addclose가
        // 방금 adddup2한 자식의 표준 스트림을 닫아 자식의 write가 EBADF로 실패하고, drain은
        // 0바이트 EOF를 정상 종단으로 본다 — 무신호 붕괴다. 이 정규화는 그 arm을 **탐지하지 않고
        // 발생 조건을 없앤다**(런타임 신호는 존재하지 않으므로 사다리에 넣을 것이 없다).
        // `adddup2` 호출 시점에 네 fd가 모두 3 이상임이 여기서 보장된다.
        for index in 0..<2 {
            if !Self.normalize(&outPipe[index]) || !Self.normalize(&errPipe[index]) {
                let captured = errno
                for fd in [outPipe[0], outPipe[1], errPipe[0], errPipe[1]] where fd >= 0 { close(fd) }
                throw ChildSpawnError.pipeFailed(errno: captured)
            }
        }
        // 파이프 fd에 close-on-exec을 건다. 이 스포너의 자식은 CLOEXEC_DEFAULT로 보호되지만, 같은
        // 프로세스에서 **동시에 일어나는 다른 spawn**(그 플래그를 세우지 않는 경로)의 자식은 그렇지
        // 않다. close-on-exec이 없으면 그 자식이 이쪽 파이프의 write end를 상속해 붙들고 있게 되고,
        // 이쪽 자식이 정상 종료해도 EOF가 오지 않아 건강한 실행이 절단으로 보고된다. 아래 adddup2가
        // 만드는 자식의 fd 1/2는 dup2가 close-on-exec을 지우므로 영향받지 않는다.
        for fd in [outPipe[0], outPipe[1], errPipe[0], errPipe[1]] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }

        var fileActions: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        var argv: [UnsafeMutablePointer<CChar>?] = []

        // 준비 단계의 모든 반환값을 검사한다. adddup2가 조용히 실패하면 자식이 부모 stdout을
        // 상속해 자격증명 출력이 엉뚱한 곳으로 간다.
        func abortPreparation(_ rc: Int32) -> ChildSpawnError {
            posix_spawn_file_actions_destroy(&fileActions)
            posix_spawnattr_destroy(&attr)
            for pointer in argv where pointer != nil { free(pointer) }
            close(outPipe[0]); close(outPipe[1])
            close(errPipe[0]); close(errPipe[1])
            return ChildSpawnError.spawnFailed(rc: rc)
        }

        var rc = posix_spawn_file_actions_init(&fileActions)
        if rc != 0 { throw abortPreparation(rc) }
        // CLOEXEC_DEFAULT는 file actions가 다루지 않는 fd 0도 닫는다. 비워 두면 자식의 첫 open이
        // fd 0에 착지하므로 `/dev/null`로 채운다.
        rc = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        if rc != 0 { throw abortPreparation(rc) }
        for (source, target) in [(outPipe[1], STDOUT_FILENO), (errPipe[1], STDERR_FILENO)] {
            rc = posix_spawn_file_actions_adddup2(&fileActions, source, target)
            if rc != 0 { throw abortPreparation(rc) }
        }
        for fd in [outPipe[0], errPipe[0], outPipe[1], errPipe[1]] {
            rc = posix_spawn_file_actions_addclose(&fileActions, fd)
            if rc != 0 { throw abortPreparation(rc) }
        }
        rc = posix_spawnattr_init(&attr)
        if rc != 0 { throw abortPreparation(rc) }
        // CLOEXEC_DEFAULT: file actions가 명시한 0·1·2 밖의 fd는 전부 exec에서 닫힌다. 위의
        // addclose와 파이프의 FD_CLOEXEC은 자기 파이프 넷만 덮으므로, 이 플래그 없이는 모듈 밖에서
        // 연 non-CLOEXEC fd가 그대로 자식에게 넘어간다.
        rc = posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        if rc != 0 { throw abortPreparation(rc) }
        rc = posix_spawnattr_setpgroup(&attr, 0)   // 자식이 새 그룹 리더 → pgid == 자식 pid
        if rc != 0 { throw abortPreparation(rc) }

        // strdup가 NULL을 돌려주면 argv가 조용히 절단되고, 절단된 argv는 _다른_ 명령의 실행을 뜻한다.
        argv.reserveCapacity(arguments.count + 2)
        for argument in [launchPath] + arguments {
            guard let copy = strdup(argument) else { throw abortPreparation(ENOMEM) }
            argv.append(copy)
        }
        argv.append(nil)

        var pid: pid_t = 0
        let spawnRc = posix_spawn(&pid, launchPath, &fileActions, &attr, argv, environ)
        posix_spawn_file_actions_destroy(&fileActions)
        posix_spawnattr_destroy(&attr)
        for pointer in argv where pointer != nil { free(pointer) }

        // 부모는 write end를 닫아야 자식 종료 시 reader가 EOF를 본다.
        close(outPipe[1]); close(errPipe[1])

        if spawnRc != 0 {
            close(outPipe[0]); close(errPipe[0])
            throw ChildSpawnError.spawnFailed(rc: spawnRc)
        }

        onSpawn(pid)

        // drain 워커의 상한. 사다리 끝(residualDrainGrace + 2×postKillGrace + slack)을 포함해야
        // 자식이 terminationGrace 전 구간을 버티는 최악 arm에서도 아래 tighten이 실효한다 —
        // slack을 빼면 조임이 no-op이 되어 drain이 사다리보다 먼저 포기하고 회수 가능한 실행을
        // 절단으로 오탐한다.
        let ceiling = Date().addingTimeInterval(
            timeout.asTimeInterval + Self.terminationGrace
                + Self.residualDrainGrace + 2 * Self.postKillGrace + Self.slack)
        let deadline = DeadlineBox(ceiling)

        let outBox = DrainBox()
        let errBox = DrainBox()
        let group = DispatchGroup()
        let outRead = outPipe[0]
        let errRead = errPipe[0]
        // 전용 스레드에 올린다. 공유 스레드풀에 올리면 풀이 포화됐을 때 워커가 **자기 데드라인이
        // 이미 지난 뒤에** 스케줄될 수 있고, 그러면 건강한 실행이 절단으로 오탐된다 — 코디네이터가
        // 취소 불응 blocking 스텝으로 풀을 점유하는 것이 정상 동작이므로 이는 실제로 발생한다.
        Self.startDrainThread(fd: outRead, deadline: deadline, into: outBox, group: group)
        Self.startDrainThread(fd: errRead, deadline: deadline, into: errBox, group: group)

        // 우리가 하드 타임아웃으로 그룹을 죽였는가. 사다리에서 `outputDrainTimedOut`과
        // `killedByTimeout`을 가르는 유일한 사실이다.
        var killedByTimeout = false
        let waitDeadline = Date().addingTimeInterval(timeout.asTimeInterval)
        while true {
            if Self.hasExited(pid) {
                // 정상 종료에도 무조건 그룹을 종료한다 — 자식이 남긴 손자가 파이프 write-end를
                // 쥐고 있으면 EOF가 오지 않는다(실측 ~0ms).
                kill(-pid, SIGTERM)
                break
            }
            if Date() >= waitDeadline {
                killedByTimeout = true
                Self.terminateGroup(pid: pid)
                break
            }
            usleep(2000)
        }

        // 데드라인을 사다리 끝으로 단 한 번 조인다. tighten은 단조라 늦추기가 불가능하며,
        // 무조건 대입으로 바꾸면 그 보호를 잃는다.
        deadline.tighten(to: Date().addingTimeInterval(
            Self.residualDrainGrace + 2 * Self.postKillGrace + Self.slack))
        if group.wait(timeout: .now() + Self.residualDrainGrace) == .timedOut {
            kill(-pid, SIGTERM)
            if group.wait(timeout: .now() + Self.postKillGrace) == .timedOut {
                kill(-pid, SIGKILL)
                _ = group.wait(timeout: .now() + Self.postKillGrace + Self.slack)
            }
        }
        // 무바운드 배리어. 바운드하면 아직 쓰는 중인 DrainBox를 읽어 데이터 레이스가 된다 —
        // 워커 자신이 데드라인을 갖고 있으므로 이 대기는 유계다.
        group.wait()

        // run 전체에서 자식을 수확하는 유일한 지점. 여기가 status의 유일한 출처다.
        var status: Int32 = 0
        while true {
            let r = waitpid(pid, &status, 0)
            if r >= 0 { break }
            if errno == EINTR { continue }
            throw ChildSpawnError.waitFailed(errno: errno)
        }

        let out = outBox.result
        let err = errBox.result
        let code = Self.exitCode(from: status)

        // 사다리 진입점(캡 검사보다 앞). 분기하지 않고 진단만 낸다.
        if out.outcome == .unrecorded || err.outcome == .unrecorded {
            assertionFailure("drain 결말이 기록되지 않은 채 사다리에 도달했다 — box.finish가 group.leave()보다 선행하고 group.wait()가 무계라는 두 불변식 중 하나가 깨졌다")
        }

        // 사다리 = outputTooLarge > outputDrainTimedOut > killedByTimeout. 통일 규칙은
        // **설명 잉여 순**이다 — 상위 케이스가 하위를 설명하지 못할 때 하위가 이긴다.
        if out.outcome == .capped || err.outcome == .capped {
            throw ChildSpawnError.outputTooLarge(pid: pid, exitCode: code, limit: Self.maxCaptureBytes)
        }
        if out.truncated || err.truncated {
            throw ChildSpawnError.outputDrainTimedOut(pid: pid, exitCode: code, killedByTimeout: killedByTimeout)
        }
        if killedByTimeout {
            throw ChildSpawnError.killedByTimeout(pid: pid)
        }
        return ChildProcessResult(exitCode: code, stdout: out.data, stderr: err.data, pid: pid)
    }

    /// pipe(2)가 배정한 fd를 3 이상으로 옮긴다. 이미 3 이상이면 그대로 둔다.
    private static func normalize(_ fd: inout Int32) -> Bool {
        if fd >= 3 { return true }
        let moved = fcntl(fd, F_DUPFD_CLOEXEC, 3)
        if moved < 0 { return false }
        close(fd)
        fd = moved
        return true
    }

    /// 자식이 종료했는지 관측만 하고 수확하지 않는다 — 좀비 리더가 pgid를 고정해, 뒤이은
    /// kill(-pgid)가 커널이 재사용한 무관한 프로세스 그룹으로 가는 것을 구조적으로 막는다.
    ///
    /// WNOHANG 형상의 waitid는 상태 변화가 없어도 rc == 0으로 반환하므로, 종료 판정은 호출 전에
    /// 0으로 밀어둔 si_pid가 채워졌는지로만 가능하다. rc == 0만 보고 판정하면 첫 폴에서 건강한
    /// 자식에게 그룹 SIGTERM을 쏘게 된다.
    private static func hasExited(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        memset(&info, 0, MemoryLayout<siginfo_t>.size)
        let rc = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG)
        return rc == 0 && info.si_pid != 0
    }

    /// 타임아웃 경로의 그룹 종료. **수확하지 않는다** — 여기서 수확하면 단일 tail reap이 ECHILD로
    /// 실패해 정상적인 타임아웃이 전부 waitFailed가 되고, 좀비 리더가 사라져 pgid 고정도 풀린다.
    private static func terminateGroup(pid: pid_t) {
        kill(-pid, SIGTERM)
        let graceDeadline = Date().addingTimeInterval(terminationGrace)
        while Date() < graceDeadline {
            if hasExited(pid) { return }
            usleep(2000)
        }
        kill(-pid, SIGKILL)
    }

    /// drain 결말.
    ///
    /// 초기값 `unrecorded`는 **정상 실행에서 관측되지 않는다** — 워커가 `box.finish`를
    /// `group.leave()`보다 무조건 먼저 부르고 `run`은 무계 `group.wait()` 배리어를 통과해야
    /// 사다리에 닿기 때문이다. 원인을 단정하는 이름을 쓰지 않는 이유는, 그 원인이 검출 불가능한데도
    /// 케이스가 처리된 것처럼 보이게 만들기 때문이다. 이 케이스는 사다리 진입점의 비-분기
    /// `assertionFailure`를 통해 **리팩터 트립와이어**로만 존재한다.
    private enum DrainOutcome: Sendable, Equatable {
        case unrecorded
        /// EOF에 도달했다는 사실이며 **출력이 논리적으로 완전하다는 뜻이 아니다.** 자식의 stdout이
        /// 애초에 우리 파이프에 연결되지 않았다면 write-end 보유자가 없어 즉시 EOF가 오고 이 값이
        /// 된다 — 그 arm은 이 enum이 탐지하지 못하며 파이프 fd를 3 이상으로 정규화하는 것만이
        /// 발생 조건을 없앤다.
        case complete
        case deadline
        case readFailed
        case capped
    }

    /// drain 결과. `truncated`가 false인 경로는 정상 EOF 하나뿐이다.
    private struct DrainResult: Sendable {
        var data: Data
        var outcome: DrainOutcome
        var truncated: Bool { outcome != .complete }
    }

    private final class DrainBox: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: DrainResult(data: Data(), outcome: .unrecorded))
        func finish(_ result: DrainResult) { state.withLock { $0 = result } }
        var result: DrainResult { state.withLock { $0 } }
    }

    /// drain 워커가 공유하는 마감 시각. tighten은 **단조**(늦추기 불가)이며, 무조건 대입으로
    /// 바꾸면 사다리보다 먼저 포기하는 drain이 생겨 보호를 잃는다.
    private final class DeadlineBox: Sendable {
        private let state: OSAllocatedUnfairLock<Date>
        init(_ initial: Date) { state = OSAllocatedUnfairLock(initialState: initial) }
        func tighten(to candidate: Date) { state.withLock { if candidate < $0 { $0 = candidate } } }
        var current: Date { state.withLock { $0 } }
    }

    /// drain 워커를 전용 스레드에서 시작하고 완료를 group에 묶는다.
    private static func startDrainThread(fd: Int32, deadline: DeadlineBox, into box: DrainBox, group: DispatchGroup) {
        group.enter()
        let thread = Thread {
            drain(fd, deadline: deadline, into: box)
            group.leave()
        }
        thread.name = "cc-lane.spawner.drain"
        thread.stackSize = 512 * 1024
        thread.start()
    }

    /// 자기 데드라인을 갖는 drain. **정상 EOF에서만** `.complete`로 내리고, 데드라인 만료·
    /// poll 비-EINTR 실패·read 비-EINTR 실패·상한 초과 등 EOF가 아닌 모든 조기 이탈은 자기 사유로
    /// 표시해 부분 데이터를 완전한 것처럼 반환하는 경로를 남기지 않는다.
    ///
    /// 단 O_NONBLOCK 하의 EAGAIN/EWOULDBLOCK은 오류가 아니라 정상 상태이므로 이탈이 아니라
    /// poll로 복귀한다 — 이것을 이탈로 처리하면 건강한 spawn이 전부 빈 출력 + 절단 throw가 된다.
    private static func drain(_ fd: Int32, deadline: DeadlineBox, into box: DrainBox) {
        var data = Data()
        var outcome: DrainOutcome = .deadline
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        // 논블로킹 + poll 조합이라야 데드라인이 실효한다(블로킹 read는 EOF까지 돌아오지 않는다).
        // **설정 실패를 삼키지 않는다** — 삼키면 아래 read가 블로킹으로 돌아 자기 바운드가 조용히
        // 무효화되고 실패 모드가 영구 hang이 된다. fail-closed로 즉시 이탈한다.
        let flags = fcntl(fd, F_GETFL, 0)
        if flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 {
            close(fd)
            box.finish(DrainResult(data: Data(), outcome: .readFailed))
            return
        }

        /// 지금 읽을 수 있는 만큼 모두 읽는다. 상한은 **누적 바이트**로 판정하며 읽기 단위이므로
        /// 실제 캡처는 상한을 최대 한 버퍼만큼 초과할 수 있다.
        enum Pump { case eof, wouldBlock, failed, capped }
        func pump() -> Pump {
            while true {
                let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if n > 0 {
                    data.append(contentsOf: buffer[0..<n])
                    if data.count >= maxCaptureBytes { return .capped }
                    continue
                }
                if n == 0 { return .eof }
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return .wouldBlock }
                return .failed
            }
        }

        poll: while true {
            // 데드라인을 보기 **전에** 항상 한 번은 읽는다. 워커 스레드가 늦게 스케줄돼 데드라인이
            // 이미 지난 채로 시작하는 경우가 있는데(코디네이터가 취소 불응 스텝으로 코어를 점유하면
            // 실제로 일어난다), 먼저 읽지 않으면 이미 도착해 있는 EOF를 놓치고 건강한 실행을
            // 절단으로 오탐한다.
            switch pump() {
            case .eof:
                outcome = .complete    // 유일한 비-절단 경로
                break poll
            case .failed:
                outcome = .readFailed
                break poll
            case .capped:
                outcome = .capped
                break poll
            case .wouldBlock:
                break
            }

            let remaining = deadline.current.timeIntervalSinceNow
            if remaining <= 0 { outcome = .deadline; break poll }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            // 데드라인이 도중에 조여질 수 있으므로 짧게 끊어 재확인한다.
            let waitMillis = Int32(max(1, min(remaining * 1000, 50)))
            let ready = Darwin.poll(&descriptor, 1, waitMillis)
            if ready < 0 {
                if errno == EINTR { continue poll }
                outcome = .readFailed
                break poll
            }
        }

        close(fd)
        // 상한에 걸린 출력은 반환되지 않으므로 부분 데이터를 싣지 않는다.
        box.finish(DrainResult(data: outcome == .complete ? data : Data(), outcome: outcome))
    }

    private static func exitCode(from status: Int32) -> Int32 {
        if (status & 0x7f) == 0 {
            return (status >> 8) & 0xff          // 정상 종료 exit status
        }
        return 128 + (status & 0x7f)             // 시그널 종료
    }
}
