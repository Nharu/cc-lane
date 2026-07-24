import Darwin
import Foundation

/// 프로덕션 ChildProcessSpawning conformer. 자식을 자기 프로세스 그룹 리더로 spawn(pgid==자식 pid)해
/// 타임아웃 시 kill(-pgid)로 손자까지 그룹 수확한다. blocking sync — 코디네이터의 전용 직렬 스레드에서 돈다.
public struct ProcessGroupSpawner: ChildProcessSpawning {
    public enum SpawnError: Error, Equatable, Sendable {
        case pipeFailed(errno: Int32)
        case spawnFailed(rc: Int32)
    }

    /// SIGTERM 후 SIGKILL 전 고정 유예.
    private static let terminationGrace: TimeInterval = 0.2

    public init() {}

    public func run(_ launchPath: String, arguments: [String], timeout: Duration) throws -> ChildProcessResult {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        if pipe(&outPipe) != 0 { throw SpawnError.pipeFailed(errno: errno) }
        if pipe(&errPipe) != 0 {
            let captured = errno
            close(outPipe[0]); close(outPipe[1])
            throw SpawnError.pipeFailed(errno: captured)
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, errPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, outPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, errPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, outPipe[1])
        posix_spawn_file_actions_addclose(&fileActions, errPipe[1])

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)   // 자식이 새 그룹 리더 → pgid == 자식 pid

        let argv: [UnsafeMutablePointer<CChar>?] = ([launchPath] + arguments).map { strdup($0) } + [nil]
        defer { for pointer in argv where pointer != nil { free(pointer) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, launchPath, &fileActions, &attr, argv, environ)
        posix_spawn_file_actions_destroy(&fileActions)
        posix_spawnattr_destroy(&attr)

        // 부모는 write end를 닫아야 자식 종료 시 reader가 EOF를 본다.
        close(outPipe[1]); close(errPipe[1])

        if rc != 0 {
            close(outPipe[0]); close(errPipe[0])
            throw SpawnError.spawnFailed(rc: rc)
        }

        // 파이프 버퍼 교착을 막기 위해 대기 전에 stdout/stderr를 동시 drain.
        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()
        let queue = DispatchQueue.global()
        let outRead = outPipe[0]
        let errRead = errPipe[0]
        queue.async(group: group) { outBox.data = Self.drain(outRead) }
        queue.async(group: group) { errBox.data = Self.drain(errRead) }

        var status: Int32 = 0
        let deadline = Date().addingTimeInterval(timeout.asTimeInterval)
        while true {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { break }
            if r < 0 {
                if errno == EINTR { continue }
                break
            }
            if Date() >= deadline {
                Self.terminateGroup(pid: pid, status: &status)
                break
            }
            usleep(2000)
        }

        group.wait()
        return ChildProcessResult(exitCode: Self.exitCode(from: status),
                                  stdout: outBox.data,
                                  stderr: errBox.data,
                                  pid: pid)
    }

    private final class DataBox: @unchecked Sendable { var data = Data() }

    private static func drain(_ fd: Int32) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; break }
            if n == 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        close(fd)
        return data
    }

    private static func terminateGroup(pid: pid_t, status: inout Int32) {
        kill(-pid, SIGTERM)
        let graceDeadline = Date().addingTimeInterval(terminationGrace)
        while Date() < graceDeadline {
            if waitpid(pid, &status, WNOHANG) == pid { return }
            usleep(2000)
        }
        kill(-pid, SIGKILL)
        _ = waitpid(pid, &status, 0)
    }

    private static func exitCode(from status: Int32) -> Int32 {
        if (status & 0x7f) == 0 {
            return (status >> 8) & 0xff          // 정상 종료 exit status
        }
        return 128 + (status & 0x7f)             // 시그널 종료
    }
}
