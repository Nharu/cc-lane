import Foundation

/// `claude auth` 하위 명령을 Foundation `Process` 로 띄운다.
///
/// 표준 입력은 null 장치다 — 로그인 명령이 입력을 기다려 멈추지 않게. 표준 출력·오류는 파이프로 모은다.
/// 종료는 `terminationHandler` 가 알리고, 결과 콜백은 그 핸들러의 큐에서 부른다. 받는 쪽이 메인 큐로 옮긴다.
struct ClaudeAuthProcess: ClaudeAuthRunning {
    func login(_ command: ClaudeAuthCommand, onURL: @escaping @Sendable (URL) -> Void,
               completion: @escaping @Sendable (ClaudeAuthOutcome) -> Void) -> any ClaudeAuthCancelling {
        Self.launch(command, onURL: onURL, completion: completion)
    }

    func status(_ command: ClaudeAuthCommand, completion: @escaping @Sendable (ClaudeAuthOutcome) -> Void) {
        _ = Self.launch(command, onURL: nil, completion: completion)
    }

    private static func launch(_ command: ClaudeAuthCommand, onURL: (@Sendable (URL) -> Void)?,
                               completion: @escaping @Sendable (ClaudeAuthOutcome) -> Void) -> ClaudeAuthHandle {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.environment = command.environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        let collector = OutputCollector(onURL: onURL)
        output.fileHandleForReading.readabilityHandler = { handle in
            collector.append(handle.availableData, toError: false)
        }
        error.fileHandleForReading.readabilityHandler = { handle in
            collector.append(handle.availableData, toError: true)
        }
        process.terminationHandler = { finished in
            output.fileHandleForReading.readabilityHandler = nil
            error.fileHandleForReading.readabilityHandler = nil
            collector.append(PipeDrain.available(output.fileHandleForReading), toError: false)
            collector.append(PipeDrain.available(error.fileHandleForReading), toError: true)
            let (standardOutput, standardError) = collector.texts()
            completion(ClaudeAuthOutcome(exitStatus: finished.terminationStatus, standardOutput: standardOutput,
                                         standardError: standardError))
        }
        do {
            try process.run()
        } catch let launchError {
            output.fileHandleForReading.readabilityHandler = nil
            error.fileHandleForReading.readabilityHandler = nil
            completion(ClaudeAuthOutcome(exitStatus: -1, standardError: launchError.localizedDescription))
        }
        return ClaudeAuthHandle(process: process)
    }
}

/// 띄운 프로세스를 끝내는 손잡이. `Process` 는 스레드 안전하게 `terminate()` 를 받는다.
final class ClaudeAuthHandle: ClaudeAuthCancelling, @unchecked Sendable {
    private let process: Process

    init(process: Process) {
        self.process = process
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }
}

/// 두 파이프의 출력을 모으고, 처음 보인 `https://` 주소를 한 번 알린다.
private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var standardOutput = Data()
    private var standardError = Data()
    private var reportedURL = false
    private let onURL: (@Sendable (URL) -> Void)?

    init(onURL: (@Sendable (URL) -> Void)?) {
        self.onURL = onURL
    }

    func append(_ data: Data, toError: Bool) {
        guard !data.isEmpty else { return }
        let found: URL? = lock.withLock {
            if toError { standardError.append(data) } else { standardOutput.append(data) }
            guard onURL != nil, !reportedURL else { return nil }
            // 끝난 줄만 본다 — 조각 경계에서 잘린 주소를 알리지 않게.
            let text = Self.completeLines(standardOutput) + "\n" + Self.completeLines(standardError)
            guard let url = ClaudeAuthOutcome.firstURL(in: text) else { return nil }
            reportedURL = true
            return url
        }
        if let found { onURL?(found) }
    }

    private static func completeLines(_ data: Data) -> String {
        guard let end = data.lastIndex(of: UInt8(ascii: "\n")) else { return "" }
        return String(decoding: data[..<end], as: UTF8.self)
    }

    func texts() -> (String, String) {
        lock.withLock {
            (String(decoding: standardOutput, as: UTF8.self), String(decoding: standardError, as: UTF8.self))
        }
    }
}
