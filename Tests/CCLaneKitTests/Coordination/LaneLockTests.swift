import Testing
import Foundation
import Darwin
import CCLaneKit

@Suite struct LaneLockTests {
    private let trash = FixtureTrash()

    private func tmpVault() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cc-lane-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return trash.track(dir)
    }

    /// cross-process 배제 — Swift LaneLock이 LOCK_EX를 쥐면 별도 프로세스(python fcntl.flock)는 BUSY.
    @Test func crossProcessExclusion() throws {
        let vault = try tmpVault()
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        let script = try FlockHelper.materialize(trash: trash)
        let lock = try LaneLock(vaultDirectory: vault)

        #expect(try lock.acquireExclusive(within: .seconds(2)) == .acquired)
        #expect(try FlockHelper.probe(scriptURL: script, lockPath: lockPath) == "BUSY")
        try lock.release()
        #expect(try FlockHelper.probe(scriptURL: script, lockPath: lockPath) == "ACQUIRED")
    }

    /// **경합은 에러가 아니라 결과값이다.** 예산이 소진되면 `.timedOut`이 나오고 throw는 없다 —
    /// throw로 만들면 "다른 프로세스가 쥐고 있다"와 "프리미티브가 고장났다"가 한 채널로 뭉개진다.
    @Test func budgetExhaustionReturnsTimedOutWithoutThrowing() throws {
        let vault = try tmpVault()
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        let script = try FlockHelper.materialize(trash: trash)
        let holder = try FlockHelper.startHolder(scriptURL: script, lockPath: lockPath, seconds: 2.0)
        defer { kill(holder.processIdentifier, SIGKILL); holder.waitUntilExit() }

        let lock = try LaneLock(vaultDirectory: vault)
        let start = Date()
        let acquisition = try lock.acquireExclusive(within: .milliseconds(200))
        let elapsed = Date().timeIntervalSince(start)

        #expect(acquisition == .timedOut)
        #expect(elapsed >= 0.2, "예산을 다 쓰지 않고 조기 포기했다")
        #expect(elapsed < 2.0, "예산이 실효하지 않아 홀더가 물러날 때까지 기다렸다")
    }

    /// 홀더가 예산 안에 물러나면 취득한다 — 유계 취득이 "항상 실패"가 아니다.
    @Test func acquisitionSucceedsWhenHolderStepsAsideWithinBudget() throws {
        let vault = try tmpVault()
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        let script = try FlockHelper.materialize(trash: trash)
        let holder = try FlockHelper.startHolder(scriptURL: script, lockPath: lockPath, seconds: 0.3)
        defer { if holder.isRunning { kill(holder.processIdentifier, SIGKILL) }; holder.waitUntilExit() }

        let lock = try LaneLock(vaultDirectory: vault)
        #expect(try lock.acquireExclusive(within: .seconds(5)) == .acquired)
        try lock.release()
    }

    /// crash-exact — 홀더(별도 프로세스)를 kill -9 하면 커널이 flock을 즉시 해제.
    @Test func crashExactReleaseOnHolderDeath() throws {
        let vault = try tmpVault()
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        let script = try FlockHelper.materialize(trash: trash)
        let holder = try FlockHelper.startHolder(scriptURL: script, lockPath: lockPath, seconds: 30)
        let lock = try LaneLock(vaultDirectory: vault)

        #expect(lock.probe() == .heldByOther)
        kill(holder.processIdentifier, SIGKILL)
        holder.waitUntilExit()

        var freed = false
        for _ in 0..<100 { if lock.probe() == .free { freed = true; break }; usleep(20_000) }
        #expect(freed)
    }

    /// O_CLOEXEC — 락 보유 중 자식을 spawn한 뒤 부모가 놓고 fd를 닫으면, 자식이 description을
    /// 상속하지 않았으므로 락은 free다(상속했다면 자식 수명 내내 heldByOther로 남는다).
    @Test func lockFdIsCloseOnExec() throws {
        let vault = try tmpVault()
        var lock: LaneLock? = try LaneLock(vaultDirectory: vault)
        #expect(try lock!.acquireExclusive(within: .seconds(2)) == .acquired)

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()

        try lock!.release()
        lock = nil   // deinit이 fd를 close

        let probe = try LaneLock(vaultDirectory: vault)
        var freed = false
        for _ in 0..<100 { if probe.probe() == .free { freed = true; break }; usleep(20_000) }
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
        #expect(freed)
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
