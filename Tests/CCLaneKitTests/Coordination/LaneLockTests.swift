import Testing
import Foundation
import Darwin
import CCLaneKit

@Suite(.offPool) struct LaneLockTests {
    private let trash = FixtureTrash()

    private func tmpVault() throws -> URL {
        let dir = testTemporaryRoot.appendingPathComponent("cc-lane-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return trash.track(dir)
    }

    /// cross-process 배제 — Swift LaneLock이 LOCK_EX를 쥐면 별도 프로세스(python fcntl.flock)는 BUSY.
    @Test func crossProcessExclusion() async throws {
        let vault = try tmpVault()
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        let script = try FlockHelper.materialize(trash: trash)
        let lock = try LaneLock(vaultDirectory: vault)

        let acquisition = try await OffPool.run { try lock.acquireExclusive(within: .seconds(2)) }
        #expect(acquisition == .acquired)
        #expect(try await FlockHelper.probe(scriptURL: script, lockPath: lockPath) == "BUSY")
        try lock.release()
        #expect(try await FlockHelper.probe(scriptURL: script, lockPath: lockPath) == "ACQUIRED")
    }

    /// **경합은 에러가 아니라 결과값이다.** 예산이 소진되면 `.timedOut`이 나오고 throw는 없다 —
    /// throw로 만들면 "다른 프로세스가 쥐고 있다"와 "프리미티브가 고장났다"가 한 채널로 뭉개진다.
    @Test func budgetExhaustionReturnsTimedOutWithoutThrowing() async throws {
        let vault = try tmpVault()
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        let script = try FlockHelper.materialize(trash: trash)
        let holder = try await FlockHelper.startHolder(scriptURL: script, lockPath: lockPath, seconds: 2.0)
        defer { kill(holder.processIdentifier, SIGKILL); holder.release() }

        let lock = try LaneLock(vaultDirectory: vault)
        // 예산 동안의 폴링은 협력 워커 밖에서 돌고, 소요는 그 안에서 잰다.
        let (acquisition, elapsed) = try await OffPool.run {
            let start = Date()
            let acquisition = try lock.acquireExclusive(within: .milliseconds(200))
            return (acquisition, Date().timeIntervalSince(start))
        }

        #expect(acquisition == .timedOut)
        #expect(elapsed >= 0.2, "예산을 다 쓰지 않고 조기 포기했다")
        #expect(elapsed < 2.0, "예산이 실효하지 않아 홀더가 물러날 때까지 기다렸다")
    }

    /// 홀더가 예산 안에 물러나면 취득한다 — 유계 취득이 "항상 실패"가 아니다.
    @Test func acquisitionSucceedsWhenHolderStepsAsideWithinBudget() async throws {
        let vault = try tmpVault()
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        let script = try FlockHelper.materialize(trash: trash)
        let holder = try await FlockHelper.startHolder(scriptURL: script, lockPath: lockPath, seconds: 0.3)
        defer { if holder.isRunning { kill(holder.processIdentifier, SIGKILL) }; holder.release() }

        let lock = try LaneLock(vaultDirectory: vault)
        let acquisition = try await OffPool.run { try lock.acquireExclusive(within: .seconds(5)) }
        #expect(acquisition == .acquired)
        try lock.release()
    }

    /// 한 프로세스 안에서도 따로 연 두 락은 서로를 막는다 — `flock` 은 열린 파일마다 걸린다. 앱 안의 두 주체가
    /// 각자 락을 열어 배제를 얻는 근거다.
    @Test func twoLocksInOneProcessExcludeEachOther() throws {
        let vault = try tmpVault()
        let first = try LaneLock(vaultDirectory: vault)
        let second = try LaneLock(vaultDirectory: vault)

        #expect(try first.acquireExclusive(within: .zero) == .acquired)
        #expect(try second.acquireExclusive(within: .zero) == .timedOut)
        try first.release()
        #expect(try second.acquireExclusive(within: .zero) == .acquired)
        #expect(try first.acquireExclusive(within: .zero) == .timedOut)
        try second.release()
    }

    /// crash-exact — 홀더(별도 프로세스)를 kill -9 하면 커널이 flock을 즉시 해제.
    @Test func crashExactReleaseOnHolderDeath() async throws {
        let vault = try tmpVault()
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        let script = try FlockHelper.materialize(trash: trash)
        let holder = try await FlockHelper.startHolder(scriptURL: script, lockPath: lockPath, seconds: 30)
        let lock = try LaneLock(vaultDirectory: vault)

        #expect(lock.probe() == .heldByOther)
        kill(holder.processIdentifier, SIGKILL)
        await holder.reap()

        let freed = await OffPool.runNonThrowing {
            for _ in 0..<100 { if lock.probe() == .free { return true }; usleep(20_000) }
            return false
        }
        #expect(freed)
    }

    /// `O_CLOEXEC` — 락 fd는 자식에게 상속되지 않는다.
    ///
    /// **자식을 상속을 막지 않는 경로로 띄우는 것이 이 테스트의 전제다.** Darwin의 Foundation
    /// `Process`는 `posix_spawn`에 `POSIX_SPAWN_CLOEXEC_DEFAULT`를 걸어 표준 스트림 밖의 모든 fd를
    /// 자식에서 닫고, `ProcessGroupSpawner`도 같은 플래그를 세운다. 그 경로로 띄우면 상속 자체가
    /// 일어나지 않아 이 테스트는 **원리적으로 실패할 수 없고**, `LaneLock`의 `O_CLOEXEC` 네 곳을
    /// 전량 지워도 초록이다. 그래서 그 플래그를 세우지 않는 테스트 전용 `InheritingSpawn`으로
    /// 띄운다 — 그 경로에서 락 fd를 자식에서 지우는 것은 `O_CLOEXEC` 하나뿐이다.
    ///
    /// 판정은 자식이 한다 — `fcntl(fd, F_GETFD)` 실패가 주 단언이고, 성공했을 때 무관한 파일이
    /// 같은 번호를 차지한 경우를 가르는 오탐 방어가 `fstat`의 `st_dev`/`st_ino` 쌍이다.
    /// `F_GETPATH` 문자열 비교는 쓰지 않는다.
    @Test func lockFdIsCloseOnExec() async throws {
        let vault = try tmpVault()
        let lock = try LaneLock(vaultDirectory: vault)
        #expect(try lock.acquireExclusive(within: .seconds(2)) == .acquired)
        defer { try? lock.release() }

        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        let identity = try #require(CloexecProbe.identity(ofPath: lockPath), "락 파일을 stat하지 못했다")
        let script = try CloexecProbe.materialize(trash: trash)

        let result = try await InheritingSpawn.run(
            "/usr/bin/env",
            arguments: ["python3", script.path, String(lock.descriptor), identity.dev, identity.ino],
            timeout: 20)

        #expect(!result.timedOut, "탐침이 상한 안에 끝나지 않았다")
        #expect(result.exitCode == 0, "탐침이 비정상 종료했다 — exit \(result.exitCode)")
        #expect(result.stdout == CloexecProbe.notInherited,
                "락 fd가 자식에게 상속됐다 — 판정 '\(result.stdout)'")
    }

    /// DaemonLock: 아무도 안 쥐면 .down, 앱이 보유 중이면 .alive.
    @Test func daemonLivenessProbe() throws {
        let vault = try tmpVault()
        #expect(DaemonLock.probe(vaultDirectory: vault) == .down)
        let held = try DaemonLock.acquireHeld(vaultDirectory: vault)
        #expect(DaemonLock.probe(vaultDirectory: vault) == .alive)
        withExtendedLifetime(held) {}
    }

    /// DaemonLock: 이미 라이브 데몬이 있으면 두 번째 acquireHeld는 거부.
    @Test func daemonSecondAcquireRejected() throws {
        let vault = try tmpVault()
        let first = try DaemonLock.acquireHeld(vaultDirectory: vault)
        #expect(throws: LockError.self) { _ = try DaemonLock.acquireHeld(vaultDirectory: vault) }
        withExtendedLifetime(first) {}
    }
}
