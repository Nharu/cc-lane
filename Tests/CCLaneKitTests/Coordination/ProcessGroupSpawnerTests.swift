import Testing
import Foundation
import Darwin
import CCLaneKit

/// self-bounding `run`의 수용 게이트. 전 경로 tmp — 자격증명 무접촉.
@Suite struct ProcessGroupSpawnerTests {
    private let trash = FixtureTrash()

    private func tmpDir() throws -> URL {
        let dir = testTemporaryRoot
            .appendingPathComponent("cc-lane-spawner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return trash.track(dir)
    }

    /// 선언된 벽시계 바운드(`timeout + 0.90s`). 측정 여유를 넉넉히 얹어 CI 지터에 흔들리지 않게 한다.
    private func boundSeconds(timeoutSeconds: TimeInterval) -> TimeInterval {
        timeoutSeconds + 0.90 + 1.5
    }

    // 이 스위트는 동기 conformer 자체를 잰다 — `BoundChildSpawner`로 바꾸면 다른 표면을 검증하게
    // 된다. 그래서 같은 동기 호출을 `OffPool`로 협력 워커 밖에서 부르고, 소요를 단언하는 테스트는
    // 시작·끝 시각을 모두 그 안에서 찍는다.

    @Test func happyPathReturnsStdoutAndExitZero() async throws {
        let spawner = ProcessGroupSpawner()
        let result = try await OffPool.run {
            try spawner.run("/bin/echo", arguments: ["hello"], timeout: .seconds(5))
        }
        #expect(result.exitCode == 0)
        #expect(String(decoding: result.stdout, as: UTF8.self) == "hello\n")
        #expect(result.pid > 0)
    }

    @Test func nonZeroExitIsReportedNotThrown() async throws {
        let spawner = ProcessGroupSpawner()
        let result = try await OffPool.run {
            try spawner.run("/bin/sh", arguments: ["-c", "exit 42"], timeout: .seconds(5))
        }
        #expect(result.exitCode == 42)
    }

    /// 자식이 stdout write-end를 상속한 손자를 남기고 즉시 정상 종료한다.
    /// 수정 전에는 EOF가 오지 않아 배리어가 끝내 반환하지 않았다(영구 hang).
    /// 수정 후에는 정상 종료 경로의 무조건 그룹 kill이 손자를 거둬 즉시 EOF가 온다.
    @Test func residualGrandchildInGroupDoesNotHang() async throws {
        let spawner = ProcessGroupSpawner()
        let (result, elapsed) = try await OffPool.run {
            let start = Date()
            let result = try spawner.run("/bin/sh", arguments: ["-c", "sleep 30 & exit 0"], timeout: .seconds(3))
            return (result, Date().timeIntervalSince(start))
        }
        #expect(result.exitCode == 0)
        #expect(elapsed < boundSeconds(timeoutSeconds: 3))
        // 자식은 즉시 수확되므로 timeout(3s)을 소모하지 않아야 한다.
        #expect(elapsed < 3.0)
    }

    /// **타임아웃으로 죽인 자식은 정상 형상으로 반환되지 않는다.**
    ///
    /// 수정 전에는 시그널 종료 코드(143/137)를 담은 `ChildProcessResult`가 그대로 반환됐고,
    /// 그 값은 "도구가 143으로 끝났다"와 구별되지 않아 하류가 실패를 성공으로 소비했다.
    @Test func timeoutPathThrowsKilledByTimeoutWithinBound() async throws {
        let spawner = ProcessGroupSpawner()
        let (thrown, elapsed) = await OffPool.runNonThrowing { () -> ((any Error)?, TimeInterval) in
            let start = Date()
            var thrown: (any Error)?
            do {
                _ = try spawner.run("/bin/sleep", arguments: ["30"], timeout: .milliseconds(300))
            } catch {
                thrown = error
            }
            return (thrown, Date().timeIntervalSince(start))
        }
        #expect(elapsed < boundSeconds(timeoutSeconds: 0.3))
        #expect(elapsed >= 0.3)
        guard case ChildSpawnError.killedByTimeout = try #require(thrown) else {
            Issue.record("expected killedByTimeout, got \(String(describing: thrown))")
            return
        }
    }

    /// 절단 계약. 손자가 **그룹 밖으로 탈출**해 stdout write-end를 쥐면 사다리가 끝까지 가도
    /// EOF가 오지 않는다. 그 경우 부분 데이터를 정상 반환하지 않고 `outputDrainTimedOut`을 throw한다.
    /// 정리는 패턴 매칭이 아니라 pidfile의 **정확한 pid**로만 수행한다.
    @Test func escapedGrandchildTruncationThrows() async throws {
        let dir = try tmpDir()
        let pidfile = dir.appendingPathComponent("grandchild.pid")
        // 손자는 자기 프로세스 그룹으로 탈출하고 자기 pid를 남긴 뒤 stdout을 쥔 채 잔다.
        // 부모 sh는 pidfile이 채워질 때까지 기다렸다 종료한다 — 그러지 않으면 sh가 먼저 죽어
        // 아직 원래 그룹에 있는 손자가 정상경로 그룹 kill에 함께 거둬져 탈출 arm이 재현되지 않는다.
        let script = """
        python3 -c 'import os,time; os.setpgrp(); open("\(pidfile.path)","w").write(str(os.getpid())); time.sleep(300)' &
        while [ ! -s "\(pidfile.path)" ]; do sleep 0.01; done
        exit 0
        """
        // timeout은 손자가 자리를 잡을 시간보다 넉넉해야 한다 — 짧으면 부모 sh가 타임아웃에 먼저
        // 죽어 손자가 탈출하기도 전에 시나리오가 무너진다(그러면 이 테스트는 아무것도 검증하지 않는다).
        let spawner = ProcessGroupSpawner()
        let (thrown, elapsed) = await OffPool.runNonThrowing { () -> ((any Error)?, TimeInterval) in
            let start = Date()
            var thrown: (any Error)?
            do {
                _ = try spawner.run("/bin/sh", arguments: ["-c", script], timeout: .seconds(5))
            } catch {
                thrown = error
            }
            return (thrown, Date().timeIntervalSince(start))
        }

        // 정확한 pid로만 정리
        let pidText = (try? String(contentsOf: pidfile, encoding: .utf8)) ?? ""
        let escapedPid = pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines))
        if let escapedPid { kill(escapedPid, SIGKILL) }

        // 전제 확인: 손자가 실제로 탈출했어야 이 테스트가 의미를 갖는다.
        #expect(escapedPid != nil, "손자가 pidfile을 남기지 못해 탈출 arm이 재현되지 않았다")

        guard case ChildSpawnError.outputDrainTimedOut(_, _, let killedByTimeout) = try #require(thrown) else {
            Issue.record("expected outputDrainTimedOut, got \(String(describing: thrown))")
            return
        }
        // 부모가 스스로 종료한 arm이므로 우리가 죽인 것이 아니다 — 이 Bool이 두 arm을 가른다.
        #expect(killedByTimeout == false)
        #expect(elapsed < boundSeconds(timeoutSeconds: 5))
    }

    /// 상한 초과는 절단이 아니라 **실패**다 — 상한에 걸린 출력을 반환하는 경로는 존재하지 않는다.
    @Test func outputBeyondCapIsFailureNotTruncatedReturn() async throws {
        let spawner = ProcessGroupSpawner()
        // 스트림당 상한(8 MiB)을 확실히 넘기는 20 MiB.
        let thrown = await OffPool.runNonThrowing { () -> (any Error)? in
            do {
                _ = try spawner.run("/bin/dd", arguments: ["if=/dev/zero", "bs=1048576", "count=20"],
                                    timeout: .seconds(20))
                return nil
            } catch {
                return error
            }
        }
        guard case ChildSpawnError.outputTooLarge(_, _, let limit) = try #require(thrown) else {
            Issue.record("expected outputTooLarge, got \(String(describing: thrown))")
            return
        }
        // limit은 이 에러가 생성된 시점의 상한이며, 감사 레코드는 상수 변경보다 오래 산다.
        #expect(limit == 8 * 1024 * 1024)
    }

    /// 복구 가능한 실행은 절단으로 오탐되지 않는다.
    @Test func recoverableRunIsNotFalseFlaggedAsTruncated() async throws {
        let spawner = ProcessGroupSpawner()
        // 출력을 내고 잠깐 뒤 정상 종료 — 사다리 1단계 안에서 EOF가 온다.
        let result = try await OffPool.run {
            try spawner.run("/bin/sh", arguments: ["-c", "echo out; sleep 0.1"], timeout: .seconds(5))
        }
        #expect(result.exitCode == 0)
        #expect(String(decoding: result.stdout, as: UTF8.self) == "out\n")
    }

    @Test func spawnFailureOnMissingExecutable() {
        let spawner = ProcessGroupSpawner()
        #expect(throws: ChildSpawnError.self) {
            _ = try spawner.run("/nonexistent/cc-lane-missing", arguments: [], timeout: .seconds(2))
        }
    }

    /// onSpawn은 spawn 성공 직후 정확히 한 번 호출된다.
    @Test func onSpawnFiresExactlyOnceWithLivePid() async throws {
        let spawner = ProcessGroupSpawner()
        let box = PidCollector()
        let result = try await OffPool.run {
            try spawner.run("/bin/echo", arguments: ["x"], timeout: .seconds(5),
                            onSpawn: { box.record($0) })
        }
        #expect(box.pids.count == 1)
        #expect(box.pids.first == result.pid)
    }

    /// throw 경로에서는 onSpawn이 호출되지 않는다.
    @Test func onSpawnNotCalledOnSpawnFailure() {
        let spawner = ProcessGroupSpawner()
        let box = PidCollector()
        _ = try? spawner.run("/nonexistent/cc-lane-missing", arguments: [], timeout: .seconds(2),
                             onSpawn: { box.record($0) })
        #expect(box.pids.isEmpty)
    }

    /// 택소노미의 두 파생값이 케이스마다 옳다.
    ///
    /// `childMayHaveRun`은 곧 "부작용이 일어났을 수 있는가"이므로, 새 케이스가 이 축에서 잘못
    /// 분류되면 하류가 되돌릴 필요가 없다고 판단해 반쯤 적용된 상태를 남긴다.
    @Test func spawnErrorTaxonomyCarriesSideEffectAxisAndStableCodes() {
        #expect(!ChildSpawnError.pipeFailed(errno: 1).childMayHaveRun)
        #expect(!ChildSpawnError.spawnFailed(rc: 2).childMayHaveRun)
        #expect(ChildSpawnError.waitFailed(errno: 3).childMayHaveRun)
        #expect(ChildSpawnError.outputTooLarge(pid: 1, exitCode: 141, limit: 1).childMayHaveRun)
        #expect(ChildSpawnError.outputDrainTimedOut(pid: 1, exitCode: 0, killedByTimeout: false).childMayHaveRun)
        #expect(ChildSpawnError.killedByTimeout(pid: 1).childMayHaveRun)

        #expect(ChildSpawnError.pipeFailed(errno: 1).errorCode == "SPAWN_PIPE_FAILED")
        #expect(ChildSpawnError.spawnFailed(rc: 2).errorCode == "SPAWN_FAILED")
        #expect(ChildSpawnError.waitFailed(errno: 3).errorCode == "SPAWN_WAIT_FAILED")
        #expect(ChildSpawnError.outputTooLarge(pid: 1, exitCode: 141, limit: 1).errorCode == "SPAWN_OUTPUT_TOO_LARGE")
        #expect(ChildSpawnError.outputDrainTimedOut(pid: 1, exitCode: 0, killedByTimeout: true).errorCode == "SPAWN_OUTPUT_TRUNCATED")
        #expect(ChildSpawnError.killedByTimeout(pid: 1).errorCode == "SPAWN_TIMED_OUT")
    }
}

/// onSpawn 호출을 모으는 테스트 보조.
final class PidCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [pid_t] = []
    func record(_ pid: pid_t) { lock.lock(); storage.append(pid); lock.unlock() }
    var pids: [pid_t] { lock.lock(); defer { lock.unlock() }; return storage }
}
