import Darwin
import Foundation
import os

/// 프로덕션 ChildProcessSpawning conformer. 자식을 자기 프로세스 그룹 리더로 spawn(pgid==자식 pid)한다.
///
/// `run`은 *취소 가능*이 아니라 **자기 바운드**다 — 벽시계 상한은 `timeout + 0.90s`이고, 그 상한은
/// 아래 상수들의 합에서 나온다. 자식이 정상 종료해도 손자가 파이프 write-end를 상속하면 EOF가 오지
/// 않으므로, 수확 후 drain을 무바운드로 두면 영구 hang이 된다.
public struct ProcessGroupSpawner: ChildProcessSpawning {
    public enum SpawnError: Error, Equatable, Sendable {
        case pipeFailed(errno: Int32)
        case spawnFailed(rc: Int32)
        /// 단일 tail reap 실패. 미상 결과이므로 exit 0으로 읽어선 안 된다.
        case waitFailed(errno: Int32)
        /// 출력이 불완전하다. exitCode는 자식의 실제 종료 코드이나 출력이 절단됐으므로
        /// 성공으로 읽어선 안 되며, 부분 데이터는 첨부하지 않는다.
        case outputDrainTimedOut(pid: pid_t, exitCode: Int32)
    }

    /// 타임아웃 경로에서 SIGTERM 후 SIGKILL까지의 유예.
    private static let terminationGrace: TimeInterval = 0.2
    /// 사다리 1단계 — EOF 대기.
    private static let residualDrainGrace: TimeInterval = 0.25
    /// 사다리 2·3단계 각각의 대기.
    private static let postKillGrace: TimeInterval = 0.2
    /// 마지막 단계 여유.
    private static let slack: TimeInterval = 0.05

    public init() {}

    /// 유일한 실제 구현(3-arg 호출 표면은 프로토콜 extension이 위임으로 제공한다 —
    /// 두 개의 독립 spawn 경로를 만들지 않는다). `onSpawn`은 spawn 성공 직후·모든 blocking 이전에 정확히 한 번 호출되며,
    /// throw 경로에서는 호출되지 않는다. 콜백은 이 스레드에서 동기 호출되므로 논블로킹이어야 한다.
    public func run(_ launchPath: String, arguments: [String], timeout: Duration,
                    onSpawn: @Sendable (pid_t) -> Void) throws -> ChildProcessResult {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        if pipe(&outPipe) != 0 { throw SpawnError.pipeFailed(errno: errno) }
        if pipe(&errPipe) != 0 {
            let captured = errno
            close(outPipe[0]); close(outPipe[1])
            throw SpawnError.pipeFailed(errno: captured)
        }
        // 파이프 fd에 close-on-exec을 건다. 이 프로세스에서 **동시에 일어나는 다른 spawn**은 자기
        // file_actions에서 자기 파이프만 닫으므로, close-on-exec이 없으면 그 자식이 이쪽 파이프의
        // write end를 상속해 붙들고 있게 된다. 그러면 이쪽 자식이 정상 종료해도 EOF가 오지 않아
        // 건강한 실행이 절단으로 보고된다. 아래 adddup2가 만드는 자식의 fd 0/1/2는 dup2가
        // close-on-exec을 지우므로 영향받지 않는다.
        for fd in [outPipe[0], outPipe[1], errPipe[0], errPipe[1]] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }

        var fileActions: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        var argv: [UnsafeMutablePointer<CChar>?] = []

        // 준비 단계의 모든 반환값을 검사한다. adddup2가 조용히 실패하면 자식이 부모 stdout을
        // 상속해 자격증명 출력이 엉뚱한 곳으로 간다.
        func abortPreparation(_ rc: Int32) -> SpawnError {
            posix_spawn_file_actions_destroy(&fileActions)
            posix_spawnattr_destroy(&attr)
            for pointer in argv where pointer != nil { free(pointer) }
            close(outPipe[0]); close(outPipe[1])
            close(errPipe[0]); close(errPipe[1])
            return SpawnError.spawnFailed(rc: rc)
        }

        var rc = posix_spawn_file_actions_init(&fileActions)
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
        rc = posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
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
            throw SpawnError.spawnFailed(rc: spawnRc)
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

        let waitDeadline = Date().addingTimeInterval(timeout.asTimeInterval)
        while true {
            if Self.hasExited(pid) {
                // 정상 종료에도 무조건 그룹을 종료한다 — 자식이 남긴 손자가 파이프 write-end를
                // 쥐고 있으면 EOF가 오지 않는다(실측 ~0ms).
                kill(-pid, SIGTERM)
                break
            }
            if Date() >= waitDeadline {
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
            throw SpawnError.waitFailed(errno: errno)
        }

        let out = outBox.result
        let err = errBox.result
        let code = Self.exitCode(from: status)
        // 한 스트림만 절단돼도 보수적으로 throw한다.
        if out.truncated || err.truncated {
            throw SpawnError.outputDrainTimedOut(pid: pid, exitCode: code)
        }
        return ChildProcessResult(exitCode: code, stdout: out.data, stderr: err.data, pid: pid)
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

    /// drain 결과. `truncated`가 false인 경로는 정상 EOF 하나뿐이다.
    private struct DrainResult: Sendable {
        var data: Data
        var truncated: Bool
    }

    private final class DrainBox: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: DrainResult(data: Data(), truncated: true))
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

    /// 자기 데드라인을 갖는 drain. **정상 EOF에서만** `truncated = false`로 내리고, 데드라인 만료·
    /// poll 비-EINTR 실패·read 비-EINTR 실패 등 EOF가 아닌 모든 조기 이탈은 절단으로 표시해
    /// 부분 데이터를 완전한 것처럼 반환하는 경로를 남기지 않는다.
    ///
    /// 단 O_NONBLOCK 하의 EAGAIN/EWOULDBLOCK은 오류가 아니라 정상 상태이므로 이탈이 아니라
    /// poll로 복귀한다 — 이것을 이탈로 처리하면 건강한 spawn이 전부 빈 출력 + 절단 throw가 된다.
    private static func drain(_ fd: Int32, deadline: DeadlineBox, into box: DrainBox) {
        var data = Data()
        var truncated = true
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        // 논블로킹 + poll 조합이라야 데드라인이 실효한다(블로킹 read는 EOF까지 돌아오지 않는다).
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        /// 지금 읽을 수 있는 만큼 모두 읽는다.
        enum Pump { case eof, wouldBlock, failed }
        func pump() -> Pump {
            while true {
                let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if n > 0 {
                    data.append(contentsOf: buffer[0..<n])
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
                truncated = false      // 유일한 비-절단 경로
                break poll
            case .failed:
                break poll
            case .wouldBlock:
                break
            }

            let remaining = deadline.current.timeIntervalSinceNow
            if remaining <= 0 { break poll }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            // 데드라인이 도중에 조여질 수 있으므로 짧게 끊어 재확인한다.
            let waitMillis = Int32(max(1, min(remaining * 1000, 50)))
            let ready = Darwin.poll(&descriptor, 1, waitMillis)
            if ready < 0 {
                if errno == EINTR { continue poll }
                break poll
            }
        }

        close(fd)
        box.finish(DrainResult(data: data, truncated: truncated))
    }

    private static func exitCode(from status: Int32) -> Int32 {
        if (status & 0x7f) == 0 {
            return (status >> 8) & 0xff          // 정상 종료 exit status
        }
        return 128 + (status & 0x7f)             // 시그널 종료
    }
}
