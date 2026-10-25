import Foundation
import Dispatch
import os

// security 자식 프로세스의 프로덕션 spawner. 블로킹 코어를 호출자 executor 밖 전용 `Thread`에서
// 실행해, 최대 2초 블로킹이 공유 협력 스레드풀을 점유하지 못하게 구조적으로 막는다.
// 하드 타임아웃은 알 수 없는 행(hang)의 클래스 백스톱이다 — 잠금 등 알려진 행은 상위에서 이미 닫는다.
//
// 이 "전용 컨텍스트" 보장은 **spawn 경로에만** 적용된다. 어댑터의 네이티브 pre-flight는 호출자
// executor에서 그대로 돌며 상한이 없다.
//
// 블로킹 코어·stderr drain·데드라인 감시 셋 다 `DispatchQueue`가 아니라 전용 `Thread`에서 돈다.
// 커스텀 .concurrent 큐도 전용 풀을 갖지 않고 `DispatchQueue.global()`과 같은 non-overcommit 워커를
// 놓고 경쟁하므로, 그 풀이 다른 일로 붐비면 코어의 시작·SIGTERM 발화·drain 시작이 그만큼 밀린다 —
// 병렬 전체 시험에서 코어가 워커를 받기까지 3.5초를 기다린 것이 실측이다. 데드라인이 그 대기를
// 덮지 못하므로, 이 파일이 띄우는 홉은 풀 동작에 기대지 않는다(`BoundChildSpawner.run`과 같은 규율).
// `Process`가 자식 종료를 알아채는 Foundation 내부 경로는 이 파일이 고를 수 없어 그 규율 밖이다.
//
// 소요 시간의 상한은 자식이 시그널에 반응하고 파이프가 닫힐 때만 deadline+grace다. 자식의 후손이
// 파이프 write-end를 상속해 살아 있으면 readToEnd()가 반환하지 못해 블로킹 코어가 그 자리에 머물고,
// 자식이 중단 불가능한 커널 대기에 빠지면 그 뒤 waitUntilExit()도 무한히 머문다. 어느 쪽이든 레인
// 락은 풀리지 않는다 — 락을 계속 쥐고 있는 편이 안전한 선택이라 강제로 놓지 않고, 대신 경보를
// 남겨 wedge 상태를 관측 가능하게 한다.
//
// wedge 1회당 전용 스레드 2개(블로킹 코어 + stderr drain)가 영구히 남는다. 풀 워커가 아니므로 다른
// dispatch 소비자의 스케줄을 막지는 않지만 누수는 누수이며, 스레드 이름(`cc-lane.security-spawn*`)으로
// sample·crash 로그에서 식별된다. 근본 해소는 drain에 상한을 두는 것이다.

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
    /// **구현은 .securityCommandFailed의 exitCode에 0을 실어서는 안 된다** — 그 케이스의 exitCode가
    /// 항상 비영이라는 것이 동결 택소노미의 불변식이라, 정상 종료인데 결과가 비어 있는 상황은
    /// 호출자가 .emptyReadResult로 분류한다.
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

    private let grace: Duration
    private let executablePath: String

    /// grace = SIGTERM 후 SIGKILL까지의 유예. deadline + grace는 시그널에 반응하는 자식에 한해
    /// 소요를 바운드하며, 중단 불가능한 대기에 빠진 자식에는 상한이 없다(위 파일 주석 참조).
    /// executablePath는 프로덕션에서 security이며, 테스트가 sleeper 등 다른 자식을 주입하는 seam이다.
    internal init(grace: Duration = .milliseconds(200), executablePath: String = "/usr/bin/security") {
        self.grace = grace
        self.executablePath = executablePath
    }

    func run(_ op: KeychainOp, arguments: [String], stdin: Data?, deadline: Duration)
        async throws(KeychainError) -> SpawnResult
    {
        do {
            return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<SpawnResult, any Error>) in
                let thread = Thread {
                    do {
                        let result = try self.runBlocking(op, arguments: arguments, stdin: stdin, deadline: deadline)
                        cont.resume(returning: result)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
                thread.name = "cc-lane.security-spawn"
                thread.stackSize = 512 * 1024
                thread.start()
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

        // 감시 스레드가 SIGTERM → SIGKILL → wedge 경보를 차례로 맡는다. 각 단계는 회수 신호를 그 시각까지
        // 기다리고, 신호가 오면 남은 단계를 건너뛰고 끝난다. 세 시각 모두 이 무장 시점 기준이다.
        //
        // wedge 경보는 drain보다 **먼저** 무장한다. drain 뒤에 두면 정작 겨냥한 상황 — readToEnd()가
        // 반환하지 못하는 경우 — 에서 감시가 무장조차 되지 않아 한 번도 발화하지 않는다.
        // 이 배치의 결과로 경보 구간에는 남은 두 블로킹 지점(readToEnd()·waitUntilExit())이 모두
        // 들어가므로 어느 쪽에 걸려도 발화한다 — 지배적 경로는 drain이지만 문구가 원인을 하나로
        // 단정하지 않는 이유다.
        // 감시는 자기 스레드에서 돌므로 spawn 스레드가 readToEnd()에 묶여 있어도 영향을 받지 않는다.
        let reaped = DispatchSemaphore(value: 0)
        let armedAt = DispatchTime.now()
        let termAt = armedAt + Self.dispatchInterval(deadline)
        let killAt = armedAt + Self.dispatchInterval(deadline + grace)
        let wedgeAt = armedAt + Self.dispatchInterval(deadline + grace + Self.wedgeMargin)
        let watchdog = Thread {
            if reaped.wait(timeout: termAt) == .success { return }
            timedOut.withLock { $0 = true }
            kill(pid, SIGTERM)
            if reaped.wait(timeout: killAt) == .success { return }
            kill(pid, SIGKILL)
            if reaped.wait(timeout: wedgeAt) == .success { return }
            Self.log.warning("security spawn wedged — drain or reap not completing; pid \(pid, privacy: .public)")
        }
        watchdog.name = "cc-lane.security-spawn.watchdog"
        watchdog.stackSize = 512 * 1024
        watchdog.start()

        // stdin은 라인 길이 예산 안에서만 이 경로로 오므로(작음) 동기 write 후 close가 안전하다.
        // write·close 실패를 삼켜도 안전하다 — 부분 전달된 stdin은 자식이 실패로 끝내거나,
        // 성공하더라도 상위 write의 read-back verify가 저장 바이트 불일치로 잡아낸다.
        if let stdinData = stdin, let writeHandle = stdinPipe?.fileHandleForWriting {
            try? writeHandle.write(contentsOf: stdinData)
            try? writeHandle.close()
        }

        // stdout·stderr를 동시에 read해 대용량 출력의 파이프 버퍼 교착을 막는다.
        // stdout read 실패를 빈 Data로 흡수해도 안전하다 — 잘린 stdout은 디코드 실패나 상위
        // read-back verify의 바이트 불일치로 드러나며, 조용히 유효한 값처럼 통과하지 않는다.
        // stderr에는 그 백스톱이 없다. 잘린 stderr는 실패 케이스에 실려 가는 진단 문자열만 깎으며,
        // 성공·실패 판정은 종료 코드와 자체 타임아웃 플래그로 하므로 정확성에 영향을 주지 않는다.
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        let stderrSink = DataSink()
        let readGroup = DispatchGroup()
        readGroup.enter()
        // 전용 스레드에서 돌린다 — 풀 워커를 기다리면 자식이 이미 죽었어도 drain 시작이 그만큼 밀린다.
        // wedge 시 이 스레드는 영구히 남으며 이름으로 귀속이 드러난다(파일 헤더 참조).
        let drain = Thread {
            stderrSink.data = (try? stderrHandle.readToEnd()) ?? Data()
            readGroup.leave()
        }
        drain.name = "cc-lane.security-spawn.drain"
        drain.stackSize = 512 * 1024
        drain.start()
        let stdoutData = (try? stdoutHandle.readToEnd()) ?? Data()
        readGroup.wait()
        let stderrData = stderrSink.data

        // 회수·사망확인이 throw보다 먼저 — 자식이 살아있는 동안 상위 레인 락을 놓지 않게 한다.
        process.waitUntilExit()
        // 회수 이후 escalation 취소. 이것이 재사용 pid로의 지연 SIGKILL을 완전히 막지는 못한다 —
        // Foundation이 자식을 비동기로 먼저 회수하므로 여기 도달하기 전에 pid가 풀려날 수 있고,
        // 감시가 이미 대기를 빠져나와 kill 직전에 있으면 신호가 그것을 되돌리지 못한다. 창을 좁힐 뿐이다.
        reaped.signal()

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
