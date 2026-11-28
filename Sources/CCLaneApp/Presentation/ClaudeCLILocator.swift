import Darwin
import Foundation

/// 등록 창이 띄울 `claude` 실행 파일을 찾는다.
///
/// 로그인 셸 없이 뜬 GUI 앱은 셸의 PATH 를 물려받지 않으므로 PATH 를 보지 않는다. 고정 후보를 차례로 보고
/// 실행 가능한 첫 일반 파일을 쓴다. 후보가 모두 없을 때만 사용자의 로그인 셸에 한 번 묻는다 — 로그인 셸은
/// 사용자의 셸 설정 파일을 실행하므로 그 이상 부르지 않는다.
///
/// `locate()` 는 셸 질의 동안 최대 ``shellQueryDeadline`` 만큼 멈추므로 메인 스레드나 협력 풀 위에서 부르지
/// 않는다. 등록 흐름은 자기 전용 직렬 큐에서 부른다.
struct ClaudeCLILocator: Sendable {
    /// 로그인 셸 질의의 기한.
    static let shellQueryDeadline: TimeInterval = 5

    let home: String
    /// 경로가 실행 가능한 일반 파일인지(링크는 따라간다).
    let isExecutableFile: @Sendable (String) -> Bool
    /// 로그인 셸의 `command -v claude` 답. 기한을 넘기거나 실패하면 `nil`.
    let loginShellQuery: @Sendable () -> String?

    init(home: String, isExecutableFile: @escaping @Sendable (String) -> Bool,
         loginShellQuery: @escaping @Sendable () -> String?) {
        self.home = home
        self.isExecutableFile = isExecutableFile
        self.loginShellQuery = loginShellQuery
    }

    /// 이 기기의 파일 시스템과 사용자의 로그인 셸을 쓰는 위치 찾기.
    static func system(home: String, shell: String?) -> ClaudeCLILocator {
        let shellPath = shell.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"
        return ClaudeCLILocator(home: home, isExecutableFile: isExecutableRegularFile,
                                loginShellQuery: { LoginShellQuery.commandPath(shell: shellPath, name: "claude",
                                                                               deadline: shellQueryDeadline) })
    }

    /// 고정 후보. 공식 설치기의 자리가 맨 앞이다.
    static func candidates(home: String) -> [String] {
        [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
         home + "/.claude/local/claude"]
    }

    /// 찾은 실행 파일의 절대 경로. 없으면 `nil`.
    func locate() -> String? {
        for candidate in Self.candidates(home: home) where isExecutableFile(candidate) {
            return candidate
        }
        guard let answer = loginShellQuery(),
              let line = answer.split(whereSeparator: \.isNewline)
                  .map({ $0.trimmingCharacters(in: .whitespaces) })
                  .last(where: { !$0.isEmpty }),
              line.hasPrefix("/"), isExecutableFile(line)
        else { return nil }
        return line
    }

    /// 디렉터리와 실행 권한이 없는 파일은 아니다.
    static func isExecutableRegularFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue
        else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }
}

/// 로그인 셸에 실행 파일 경로를 한 번 묻는다. 호출한 스레드에서 끝날 때까지(기한까지) 멈춘다.
enum LoginShellQuery {
    static func commandPath(shell: String, name: String, deadline: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-c", "command -v " + name]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        guard finished.wait(timeout: .now() + deadline) == .success else {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: PipeDrain.available(output.fileHandleForReading), as: UTF8.self)
    }
}

/// 끝난 자식 프로세스의 파이프에서 지금 있는 바이트만 읽는다.
///
/// 자식이 띄운 다른 프로세스가 쓰기 끝을 물려받아 쥐고 있으면 끝까지 읽기는 끝나지 않는다. 자식이 끝난
/// 뒤에는 쓸 것을 이미 다 썼으므로, 비차단으로 바꿔 버퍼에 남은 것만 가져온다.
enum PipeDrain {
    static func available(_ handle: FileHandle) -> Data {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        return data
    }
}
