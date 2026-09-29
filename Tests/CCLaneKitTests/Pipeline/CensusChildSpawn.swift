import Darwin
import Foundation

/// 스모크 시험의 스텁 컴파일과 자식 생성·정리 도우미.
///
/// 자식마다 명시적 envp 를 넘기고 부모의 환경을 넘기지 않는다 — 빈 envp 로 띄워야 할 자식이
/// 러너의 `HOME` 을 물려받으면 기본 디렉터리 귀속을 시험할 수 없다. `POSIX_SPAWN_CLOEXEC_DEFAULT`
/// 로 부모의 기술자를 넘기지 않고, 표준 입출력은 `/dev/null` 이다.
///
/// 막는 대기(컴파일 대기, 제한된 `waitpid`)는 협력 풀 워커를 점유하지 않도록 전용 `Thread` 에서
/// 돌고 `withCheckedThrowingContinuation` 으로 잇는다.
enum CensusChildSpawn {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// 마지막 인자 초 동안 자는 C 스텁. `title` 모드에서는 잘 시간을 먼저 읽은 뒤 argv 저장 공간을
    /// `claude sleep 30` 으로 덮고 나머지를 0 으로 지운다 — node 의 제목 재작성과 같은 모양이다.
    static let stubSource = """
        #include <stdlib.h>
        #include <string.h>
        #include <unistd.h>

        int main(int argc, char **argv) {
            if (argc < 2) return 2;
            unsigned seconds = (unsigned)atoi(argv[argc - 1]);
            if (strcmp(argv[1], "title") == 0) {
                char *start = argv[0];
                char *end = argv[argc - 1] + strlen(argv[argc - 1]);
                size_t room = (size_t)(end - start);
                const char *title = "claude sleep 30";
                size_t length = strlen(title);
                if (length > room) length = room;
                memset(start, 0, room);
                memcpy(start, title, length);
            }
            sleep(seconds);
            return 0;
        }
        """

    /// 컴파일러 상한. 빈 envp 컴파일은 1 초 아래로 쟀다.
    static let compileTimeout: TimeInterval = 60

    /// 스텁을 `directory` 에 써서 빈 envp 의 `/usr/bin/cc` 로 `output` 에 컴파일한다. 실패는 던진다.
    static func compileStub(in directory: URL, output: URL) async throws {
        let source = directory.appendingPathComponent("census-stub.c")
        try Data(stubSource.utf8).write(to: source)
        let status = try await onDedicatedThread {
            let pid = try spawn("/usr/bin/cc", arguments: ["-o", output.path, source.path], environment: [])
            return try reapBlocking(pid, timeout: compileTimeout)
        }
        guard let status, status == 0 else {
            throw Failure(description: "스텁 컴파일 실패(상태 \(status.map(String.init) ?? "시간 초과"))")
        }
    }

    /// 자식 하나를 띄운다. `posix_spawn` 은 막지 않으므로 동기다.
    static func spawn(_ launchPath: String, arguments: [String], environment: [String]) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        var fileActions: posix_spawn_file_actions_t?
        var argv: [UnsafeMutablePointer<CChar>?] = []
        var envp: [UnsafeMutablePointer<CChar>?] = []
        defer {
            posix_spawnattr_destroy(&attributes)
            posix_spawn_file_actions_destroy(&fileActions)
            for pointer in argv + envp where pointer != nil { free(pointer) }
        }

        func check(_ rc: Int32, _ what: String) throws {
            if rc != 0 { throw Failure(description: "\(what) 실패 rc=\(rc)") }
        }
        try check(posix_spawnattr_init(&attributes), "spawnattr_init")
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)), "spawnattr_setflags")
        try check(posix_spawn_file_actions_init(&fileActions), "file_actions_init")
        try check(posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0), "addopen(stdin)")
        try check(posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0), "addopen(stdout)")
        try check(posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0), "addopen(stderr)")

        for argument in [launchPath] + arguments {
            guard let copy = strdup(argument) else { throw Failure(description: "strdup 실패") }
            argv.append(copy)
        }
        argv.append(nil)
        for variable in environment {
            guard let copy = strdup(variable) else { throw Failure(description: "strdup 실패") }
            envp.append(copy)
        }
        envp.append(nil)

        var pid: pid_t = 0
        try check(posix_spawn(&pid, launchPath, &fileActions, &attributes, argv, envp), "posix_spawn")
        return pid
    }

    /// `timeout` 까지 거두기를 기다린다. 거두면 대기 상태를, 상한을 넘기면 `nil` 을 돌려준다.
    /// 막으므로 협력 풀 워커에서 부르지 않는다.
    static func reapBlocking(_ pid: pid_t, timeout: TimeInterval) throws -> Int32? {
        var status: Int32 = 0
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let reaped = waitpid(pid, &status, WNOHANG)
            if reaped == pid { return status }
            if reaped < 0 && errno != EINTR { throw Failure(description: "waitpid 실패 errno=\(errno)") }
            if Date() >= deadline { return nil }
            usleep(5000)
        }
    }

    /// 막는 본문을 전용 `Thread` 로 옮긴다.
    static func onDedicatedThread<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
            let thread = Thread {
                continuation.resume(with: Result(catching: body))
            }
            thread.name = "cc-lane.test.census-spawn"
            thread.stackSize = 512 * 1024
            thread.start()
        }
    }
}

/// 스모크 시험이 띄운 자식들. 거둔 pid 에는 다시 신호를 보내지 않는다 — 거둔 pid 는 재사용될 수 있다.
final class CensusChildren: @unchecked Sendable {
    private let lock = NSLock()
    private var live: [pid_t] = []

    /// 아직 거두지 않은 pid.
    var unreaped: [pid_t] {
        lock.lock(); defer { lock.unlock() }
        return live
    }

    func track(_ pid: pid_t) {
        lock.lock(); defer { lock.unlock() }
        live.append(pid)
    }

    /// 아직 거두지 않은 자식 모두에 SIGKILL 을 보낸다. 거두지 않은 자식은 좀비라도 pid 를 쥐고
    /// 있으므로 이 신호가 남의 프로세스에 닿지 않는다.
    func killAll() {
        lock.lock(); defer { lock.unlock() }
        for pid in live { kill(pid, SIGKILL) }
    }

    /// `timeout` 안에서 거두지 않은 자식을 거둔다. 막으므로 전용 스레드에서 부른다. 끝내 거두지
    /// 못한 pid 를 돌려준다.
    func reapAllBlocking(timeout: TimeInterval) -> [pid_t] {
        let deadline = Date().addingTimeInterval(timeout)
        var remaining: [pid_t] = []
        for pid in unreaped {
            let left = max(0, deadline.timeIntervalSinceNow)
            // 시도 실패와 상한 초과는 둘 다 nil 로 접히고, 둘 다 거두지 못한 것이다.
            if (try? CensusChildSpawn.reapBlocking(pid, timeout: left)) != nil {
                forget(pid)
            } else {
                remaining.append(pid)
            }
        }
        return remaining
    }

    /// 동기 안전망: SIGKILL 을 보내고 `WNOHANG` 으로 거두기를 한 번 시도할 뿐 기다리지 않는다.
    func killAndTryReap() {
        killAll()
        for pid in unreaped {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid { forget(pid) }
        }
    }

    private func forget(_ pid: pid_t) {
        lock.lock(); defer { lock.unlock() }
        live.removeAll { $0 == pid }
    }
}
