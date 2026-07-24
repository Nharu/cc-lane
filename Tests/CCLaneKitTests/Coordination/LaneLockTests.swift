import Testing
import Foundation
import Darwin
import CCLaneKit

@Suite struct LaneLockTests {
    private func tmpVault() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cc-lane-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// V1: cross-process 배제 — Swift LaneLock이 LOCK_EX를 쥐면 별도 프로세스(python fcntl.flock)는 BUSY.
    @Test func crossProcessExclusion() throws {
        let vault = try tmpVault()
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        let script = try FlockHelper.materialize()
        let lock = try LaneLock(vaultDirectory: vault)

        try lock.acquireExclusive()
        #expect(try FlockHelper.probe(scriptURL: script, lockPath: lockPath) == "BUSY")
        try lock.release()
        #expect(try FlockHelper.probe(scriptURL: script, lockPath: lockPath) == "ACQUIRED")
    }

    /// V2: crash-exact — 홀더(별도 프로세스)를 kill -9 하면 커널이 flock을 즉시 해제.
    @Test func crashExactReleaseOnHolderDeath() throws {
        let vault = try tmpVault()
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        let script = try FlockHelper.materialize()
        let holder = try FlockHelper.startHolder(scriptURL: script, lockPath: lockPath, seconds: 30)
        let lock = try LaneLock(vaultDirectory: vault)

        #expect(lock.probe() == .heldByOther)
        kill(holder.processIdentifier, SIGKILL)
        holder.waitUntilExit()

        var freed = false
        for _ in 0..<100 { if lock.probe() == .free { freed = true; break }; usleep(20_000) }
        #expect(freed)
    }

    /// V8: O_CLOEXEC — 락 보유 중 자식을 spawn한 뒤 부모가 놓고 fd를 닫으면, 자식이 description을
    /// 상속하지 않았으므로 락은 free다(상속했다면 자식 수명 내내 heldByOther로 남는다).
    @Test func lockFdIsCloseOnExec() throws {
        let vault = try tmpVault()
        var lock: LaneLock? = try LaneLock(vaultDirectory: vault)
        try lock!.acquireExclusive()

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
