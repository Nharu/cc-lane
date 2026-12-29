import Foundation
import Dispatch
import os

/// launchctl 한 번의 종료 결과.
package struct LaunchctlResult: Sendable, Equatable {
    package let exitCode: Int32
    package let stdout: Data
    package let stderr: Data

    package init(exitCode: Int32, stdout: Data = Data(), stderr: Data = Data()) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    /// 표준 오류의 첫 줄. 비었으면 nil.
    package var firstStderrLine: String? {
        let text = String(decoding: stderr, as: UTF8.self)
        let line = text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init)
        return line.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// `PublishAgentRegistrar` 를 실제 launchctl 로부터 떼어 놓는 이음매.
///
/// 동기다 — CLI 한 프로세스가 순서대로만 부른다. 자식을 띄우지 못했거나 마감을 넘겼으면 던지지 않고 종료
/// 코드 -1 의 결과를 돌려준다. 등록기는 -1 을 launchctl 이 답하지 않은 것으로 다른 실패와 따로 다룬다.
package protocol LaunchctlSpawning: Sendable {
    func run(_ arguments: [String]) -> LaunchctlResult
}

/// 백그라운드 read 결과를 건네는 박스. 쓰기는 read 큐에서, 읽기는 group.wait() 이후에만 일어나
/// 실질 동시접근이 없으므로 unchecked Sendable.
private final class LaunchctlSink: @unchecked Sendable {
    var data = Data()
}

/// launchctl 을 부르는 운영 구현. `SecuritySpawn` 의 마감 시간·회수 순서를 본뜬다.
///
/// 시험은 이 타입을 쓰지 않는다 — CI 러너가 이 사용자의 launchd 도메인에서 돌기 때문이다.
package struct LaunchctlRunner: LaunchctlSpawning {
    private static let log = Logger(subsystem: "cc-lane.publish-agent", category: "launchctl")

    private let executablePath: String
    private let deadline: Duration
    private let grace: Duration
    private let queue: DispatchQueue

    package init(executablePath: String = "/bin/launchctl", deadline: Duration = .seconds(10),
                 grace: Duration = .milliseconds(200)) {
        self.executablePath = executablePath
        self.deadline = deadline
        self.grace = grace
        self.queue = DispatchQueue(label: "cc-lane.launchctl-spawn", attributes: .concurrent)
    }

    package func run(_ arguments: [String]) -> LaunchctlResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let timedOut = OSAllocatedUnfairLock<Bool>(initialState: false)
        do {
            try process.run()
        } catch {
            return LaunchctlResult(exitCode: -1, stderr: Data("\(error)".utf8))
        }

        // 양수 pid 로만 시그널한다 — 우리 그룹을 상속하므로 그룹 시그널은 자기 자신에게도 간다.
        let pid = process.processIdentifier
        let timerQueue = DispatchQueue(label: "cc-lane.launchctl-spawn.timer")
        let termTimer = DispatchSource.makeTimerSource(queue: timerQueue)
        let killTimer = DispatchSource.makeTimerSource(queue: timerQueue)
        termTimer.schedule(deadline: .now() + Self.dispatchInterval(deadline))
        killTimer.schedule(deadline: .now() + Self.dispatchInterval(deadline + grace))
        termTimer.setEventHandler {
            timedOut.withLock { $0 = true }
            kill(pid, SIGTERM)
        }
        killTimer.setEventHandler {
            kill(pid, SIGKILL)
        }
        termTimer.resume()
        killTimer.resume()

        // stdout·stderr 를 동시에 읽어 파이프 버퍼 교착을 막는다.
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        let stderrSink = LaunchctlSink()
        let readGroup = DispatchGroup()
        readGroup.enter()
        queue.async {
            stderrSink.data = (try? stderrHandle.readToEnd()) ?? Data()
            readGroup.leave()
        }
        let stdoutData = (try? stdoutHandle.readToEnd()) ?? Data()
        readGroup.wait()

        process.waitUntilExit()
        termTimer.cancel()
        killTimer.cancel()

        if timedOut.withLock({ $0 }) {
            Self.log.warning("launchctl timed out; pid \(pid, privacy: .public)")
            // 마감 시간에 끊긴 실행은 성공으로 읽히면 안 된다. 시그널 종료 코드는 신뢰하지 않는다.
            return LaunchctlResult(exitCode: -1, stdout: stdoutData,
                                   stderr: Data("launchctl timed out\n".utf8) + stderrSink.data)
        }
        return LaunchctlResult(exitCode: process.terminationStatus, stdout: stdoutData, stderr: stderrSink.data)
    }

    private static func dispatchInterval(_ duration: Duration) -> DispatchTimeInterval {
        let components = duration.components
        let nanos = components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000
        return .nanoseconds(Int(nanos))
    }
}
