import Darwin
import Foundation

/// 상속을 막지 않는 테스트 전용 spawn.
///
/// `POSIX_SPAWN_CLOEXEC_DEFAULT` 없이 `posix_spawn`을 불러, 부모에서 `FD_CLOEXEC` 없이 열린 기술자가
/// 자식에 그대로 남는 조건을 만든다. 기술자 자신의 `FD_CLOEXEC`은 이 조건에서만 잴 수 있다 —
/// Foundation `Process`와 `ProcessGroupSpawner`는 둘 다 그 플래그를 세우므로, 그 경로로 띄운
/// 탐침은 `FD_CLOEXEC`을 지워도 초록이다.
///
/// 자식의 stdout만 파이프로 받는다. 부모 쪽 파이프 fd는 `FD_CLOEXEC`이라 동시에 도는 다른 spawn에
/// 새지 않는다. 대기는 유계이며, 상한을 넘기면 자식을 `SIGKILL`로 끝내고 수확한다.
enum InheritingSpawn {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    struct Result: Sendable {
        var exitCode: Int32
        var stdout: String
        var timedOut: Bool
    }

    /// 상한까지 동기 blocking하므로 **협력 스레드풀의 워커에서 부르지 않는다.** 이 표면을 직접 쓰는
    /// 호출자는 자기 스레드가 그동안 멈춰도 되는 것을 스스로 보장해야 한다. 테스트 본문은
    /// `run(_:arguments:timeout:)`을 쓴다 — 그쪽이 blocking을 전용 `Thread`로 옮긴다.
    static func runBlockingCore(_ launchPath: String, arguments: [String], timeout: TimeInterval) throws -> Result {
        var pipeFds: [Int32] = [-1, -1]
        guard pipe(&pipeFds) == 0 else { throw Failure(description: "pipe 실패 errno=\(errno)") }
        let readEnd = pipeFds[0]
        let writeEnd = pipeFds[1]
        var readEndOpen = true
        defer { if readEndOpen { close(readEnd) } }
        // 표준 스트림 번호에 착지하면 아래 addclose가 방금 dup2한 fd 1을 닫는다.
        guard readEnd >= 3, writeEnd >= 3 else {
            close(writeEnd)
            throw Failure(description: "파이프가 표준 스트림 번호에 착지했다(\(readEnd), \(writeEnd))")
        }
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)

        var fileActions: posix_spawn_file_actions_t?
        var argv: [UnsafeMutablePointer<CChar>?] = []
        defer {
            posix_spawn_file_actions_destroy(&fileActions)
            for pointer in argv where pointer != nil { free(pointer) }
        }

        func check(_ rc: Int32, _ what: String) throws {
            if rc != 0 {
                close(writeEnd)
                throw Failure(description: "\(what) 실패 rc=\(rc)")
            }
        }
        try check(posix_spawn_file_actions_init(&fileActions), "file_actions_init")
        try check(posix_spawn_file_actions_adddup2(&fileActions, writeEnd, STDOUT_FILENO), "adddup2")
        try check(posix_spawn_file_actions_addclose(&fileActions, writeEnd), "addclose(write)")
        try check(posix_spawn_file_actions_addclose(&fileActions, readEnd), "addclose(read)")

        for argument in [launchPath] + arguments {
            guard let copy = strdup(argument) else {
                close(writeEnd)
                throw Failure(description: "strdup 실패")
            }
            argv.append(copy)
        }
        argv.append(nil)

        var pid: pid_t = 0
        let spawnRc = posix_spawn(&pid, launchPath, &fileActions, nil, argv, environ)
        close(writeEnd)
        guard spawnRc == 0 else { throw Failure(description: "posix_spawn 실패 rc=\(spawnRc)") }

        var status: Int32 = 0
        var timedOut = false
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { break }
            if r < 0 && errno != EINTR { throw Failure(description: "waitpid 실패 errno=\(errno)") }
            if Date() >= deadline {
                timedOut = true
                kill(pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                break
            }
            usleep(5000)
        }

        // 자식이 끝났고 부모 쪽 write end는 닫혔으므로 read는 EOF에서 멈춘다.
        let data = FileHandle(fileDescriptor: readEnd, closeOnDealloc: true).readDataToEndOfFile()
        readEndOpen = false

        let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return Result(exitCode: code,
                      stdout: String(decoding: data, as: UTF8.self)
                          .trimmingCharacters(in: .whitespacesAndNewlines),
                      timedOut: timedOut)
    }

    /// blocking 코어를 전용 `Thread`로 오프로드한다. `BoundChildSpawner.run`이 프로덕션 경로에서
    /// 지키는 계약과 같은 것을 테스트 전용 경로에도 적용한다 — 상한까지 멈추는 본문이 협력 워커
    /// 위에서 돌면 풀이 그만큼 좁아지고, 같은 실행의 무관한 벽시계 테스트가 굶어 빨개진다.
    static func run(_ launchPath: String, arguments: [String], timeout: TimeInterval) async throws -> Result {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Result, any Error>) in
            let thread = Thread {
                let outcome: Swift.Result<Result, any Error>
                do {
                    outcome = .success(try runBlockingCore(launchPath, arguments: arguments, timeout: timeout))
                } catch {
                    outcome = .failure(error)
                }
                continuation.resume(with: outcome)
            }
            thread.name = "cc-lane.test.inheriting-spawn"
            thread.stackSize = 512 * 1024
            thread.start()
        }
    }
}
