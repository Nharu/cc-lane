import Foundation
import Dispatch
import os

// security 자식 프로세스의 프로덕션 spawner. 블로킹 코어를 호출자 executor 밖 전용 컨텍스트에서
// 실행해, 최대 2초 블로킹이 공유 협력 스레드풀을 점유하지 못하게 구조적으로 막는다.
// 하드 타임아웃은 알 수 없는 행(hang)의 클래스 백스톱이다 — 잠금 등 알려진 행은 상위에서 이미 닫는다.
//
// 소요 시간의 상한은 자식이 시그널에 반응할 때만 deadline+grace다. 자식이 중단 불가능한 커널
// 대기(uninterruptible sleep)에 빠지면 SIGKILL도 즉시 걷어내지 못해 waitUntilExit()가 무한히
// 블로킹되고, 그 레인 락은 풀리지 않는다. 이 경우 락을 계속 쥐고 있는 편이 안전한 선택이라
// 강제로 놓지 않으며, 대신 경보를 남겨 wedge 상태를 관측 가능하게 한다.

/// spawn된 자식 프로세스의 종료 결과.
/// 어댑터를 spawner로부터 떼어놓는 의존성 주입 세부라 동결 표면에 두지 않는다 —
/// 하류 소비자는 KeychainStore만 참조하고 이 타입을 보지 않는다.
internal struct SpawnResult: Sendable {
    internal let exitCode: Int32
    internal let stdout: Data
    internal let stderr: Data
    internal init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

internal protocol SecuritySpawner: Sendable {
    /// stdin == nil → 순수 argv 경로. stdin != nil → `security -i` 경로(정확한 바이트를 자식 stdin에).
    /// 경로 선택은 호출자가 사전 계산한 라인 길이·문자셋으로 하며 spawner는 read-back으로 라우팅하지 않는다.
    /// deadline을 강제하고, 만료 시 SIGTERM → grace → SIGKILL로 회수한 뒤 .timedOut을 throw한다.
    /// 실행 실패(자식 미기동)는 .securityCommandFailed(exitCode: -1)로 throw한다.
    /// 실행 후 종료한 자식(항목 부재 종료 코드 포함)은 SpawnResult로 반환한다.
    /// 블로킹 spawn을 호출자 executor 밖 전용 컨텍스트에서 실행하고, stdout·stderr를 동시에 읽어
    /// 파이프 버퍼 교착을 막는다.
    func run(_ op: KeychainOp, arguments: [String], stdin: Data?, deadline: Duration)
        async throws(KeychainError) -> SpawnResult
}

/// 백그라운드 read 결과를 건네는 박스. 쓰기는 read 큐에서, 읽기는 group.wait() 이후에만 일어나
/// 실질 동시접근이 없으므로 unchecked Sendable.
private final class DataSink: @unchecked Sendable {
    var data = Data()
}

internal struct SecuritySpawn: SecuritySpawner {
    private static let log = Logger(subsystem: "cc-lane.keychain", category: "spawn")
    /// SIGKILL이 걷어낼 시간을 준 뒤에도 회수가 안 되면 wedge로 본다.
    private static let wedgeMargin: Duration = .seconds(1)

    private let queue: DispatchQueue
    private let grace: Duration
    private let executablePath: String

    /// grace = SIGTERM 후 SIGKILL까지의 유예. deadline + grace는 시그널에 반응하는 자식에 한해
    /// 소요를 바운드하며, 중단 불가능한 대기에 빠진 자식에는 상한이 없다(위 파일 주석 참조).
    /// executablePath는 프로덕션에서 security이며, 테스트가 sleeper 등 다른 자식을 주입하는 seam이다.
    internal init(grace: Duration = .milliseconds(200), executablePath: String = "/usr/bin/security") {
        self.queue = DispatchQueue(label: "cc-lane.security-spawn", attributes: .concurrent)
        self.grace = grace
        self.executablePath = executablePath
    }

    func run(_ op: KeychainOp, arguments: [String], stdin: Data?, deadline: Duration)
        async throws(KeychainError) -> SpawnResult
    {
        do {
            return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<SpawnResult, any Error>) in
                queue.async {
                    do {
                        let result = try self.runBlocking(op, arguments: arguments, stdin: stdin, deadline: deadline)
                        cont.resume(returning: result)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } catch let error as KeychainError {
            throw error
        } catch {
            // runBlocking은 KeychainError만 던지므로 이 경로는 도달 불가. 타입 좁힘을 위해서만 존재.
            throw KeychainError.securityCommandFailed(op: op, exitCode: -1, stderr: "unexpected: \(error)")
        }
    }

    // 전용 컨텍스트에서 도는 블로킹 코어. deadline → kill → 회수·사망확인 → (그 후) throw 순서를 지킨다.
    private func runBlocking(_ op: KeychainOp, arguments: [String], stdin: Data?, deadline: Duration)
        throws(KeychainError) -> SpawnResult
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdinPipe: Pipe?
        if stdin != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            stdinPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
            stdinPipe = nil
        }

        // 자체 플래그로 분기한다 — 행 경로의 종료 코드는 신뢰 오라클이 아니다.
        let timedOut = OSAllocatedUnfairLock<Bool>(initialState: false)

        do {
            try process.run()
        } catch {
            throw KeychainError.securityCommandFailed(op: op, exitCode: -1, stderr: "\(error)")
        }

        // pid는 run() 이후 유효. 우리 그룹을 상속하므로 양수 pid로만 시그널(그룹 시그널 금지).
        let pid = process.processIdentifier

        let timerQueue = DispatchQueue(label: "cc-lane.security-spawn.timer")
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

        // stdin은 라인 길이 예산 안에서만 이 경로로 오므로(작음) 동기 write 후 close가 안전하다.
        // write·close 실패를 삼켜도 안전하다 — 부분 전달된 stdin은 자식이 실패로 끝내거나,
        // 성공하더라도 상위 write의 read-back verify가 저장 바이트 불일치로 잡아낸다.
        if let stdinData = stdin, let writeHandle = stdinPipe?.fileHandleForWriting {
            try? writeHandle.write(contentsOf: stdinData)
            try? writeHandle.close()
        }

        // stdout·stderr를 동시에 read해 대용량 출력의 파이프 버퍼 교착을 막는다.
        // read 실패를 빈 Data로 흡수해도 안전하다 — 잘린 read는 디코드 실패나 상위 read-back verify의
        // 바이트 불일치로 드러나며, 조용히 유효한 값처럼 통과하지 않는다.
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        let stderrSink = DataSink()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global().async {
            stderrSink.data = (try? stderrHandle.readToEnd()) ?? Data()
            readGroup.leave()
        }
        let stdoutData = (try? stdoutHandle.readToEnd()) ?? Data()
        readGroup.wait()
        let stderrData = stderrSink.data

        // SIGKILL 이후로도 회수되지 않으면 자식이 중단 불가능한 대기에 있다는 뜻이고, 아래 wait은
        // 무한히 머문다. 종료를 강제하거나 락을 놓지는 않고(그쪽이 더 위험하다) 경보만 남긴다.
        let wedgeTimer = DispatchSource.makeTimerSource(queue: timerQueue)
        wedgeTimer.schedule(deadline: .now() + Self.dispatchInterval(deadline + grace + Self.wedgeMargin))
        wedgeTimer.setEventHandler {
            Self.log.warning("unreaped security child — wedged lane; pid \(pid, privacy: .public)")
        }
        wedgeTimer.resume()

        // 회수·사망확인이 throw보다 먼저 — 자식이 살아있는 동안 상위 레인 락을 놓지 않게 한다.
        process.waitUntilExit()
        // 정확히 1회 회수 후 escalation 취소 — 재사용 pid에 지연 SIGKILL이 닿는 창을 닫는다.
        termTimer.cancel()
        killTimer.cancel()
        wedgeTimer.cancel()

        if timedOut.withLock({ $0 }) {
            throw KeychainError.timedOut(op: op, budget: deadline)
        }
        return SpawnResult(exitCode: process.terminationStatus, stdout: stdoutData, stderr: stderrData)
    }

    private static func dispatchInterval(_ duration: Duration) -> DispatchTimeInterval {
        let components = duration.components
        let nanos = components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000
        return .nanoseconds(Int(nanos))
    }
}
