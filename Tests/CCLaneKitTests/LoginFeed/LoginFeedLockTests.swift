import Darwin
import Foundation
import os
import Testing
@testable import CCLaneKit

// 상주 수명 잠금. 재시도 예산, 기술자의 close-on-exec, 외부 보유자, 잠금을 얻지 못한 수명이 아무것도
// 건드리지 않음을 잰다.

@Suite(.offPool) struct LoginFeedLockTests {
    private let trash = FixtureTrash()

    private func lockFile() throws -> URL {
        try LoginFeedFixture.scratchDirectory(trash).appendingPathComponent(LoginFeed.lockFileName)
    }

    /// 잠자기를 기록하고 그만큼 시계를 앞당기는 가짜 시계.
    private final class FakeTime: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (now: Duration.zero, sleeps: 0))
        var now: Duration { state.withLock { $0.now } }
        var sleeps: Int { state.withLock { $0.sleeps } }
        func sleep(_ duration: Duration) {
            state.withLock {
                $0.now += duration
                $0.sleeps += 1
            }
        }
    }

    @Test func secondAcquirerGivesUpAfterTheTenSecondBudget() throws {
        let file = try lockFile()
        let first = try #require(LoginFeedLock.acquire(at: file))
        defer { first.release() }

        let time = FakeTime()
        let second = LoginFeedLock.acquire(at: file, clock: { time.now }, sleep: { time.sleep($0) })
        #expect(second == nil)
        #expect(LoginFeedSchedule.lockBudget == .seconds(10))
        #expect(time.now >= .seconds(10))
        #expect(time.now < .seconds(10) + LoginFeedLock.retryInterval * 2)
        #expect(time.sleeps >= 99)
    }

    @Test func acquirerWaitsForAHolderThatLetsGoInsideTheBudget() throws {
        let file = try lockFile()
        let first = try #require(LoginFeedLock.acquire(at: file))
        let time = FakeTime()
        let second = LoginFeedLock.acquire(at: file, clock: { time.now }, sleep: { duration in
            time.sleep(duration)
            if time.sleeps == 30 { first.release() }
        })
        let acquired = try #require(second)
        #expect(time.sleeps == 30)
        acquired.release()
    }

    @Test func lockFileIsOwnerOnly() throws {
        let file = try lockFile()
        let lock = try #require(LoginFeedLock.acquire(at: file))
        defer { lock.release() }
        var info = stat()
        #expect(stat(file.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
    }

    @Test func descriptorIsNotInheritedByAChild() async throws {
        let file = try lockFile()
        let lock = try #require(LoginFeedLock.acquire(at: file))
        defer { lock.release() }
        let script = try CloexecProbe.materialize(trash: trash)
        let identity = try #require(CloexecProbe.identity(ofPath: file.path))
        let result = try await InheritingSpawn.run(
            "/usr/bin/env",
            arguments: ["python3", script.path, String(lock.descriptor), identity.dev, identity.ino],
            timeout: 20)
        #expect(!result.timedOut, "탐침이 상한 안에 끝나지 않았다")
        #expect(result.exitCode == 0, "탐침이 비정상 종료했다 — exit \(result.exitCode)")
        #expect(result.stdout == CloexecProbe.notInherited, "잠금 fd 가 자식에게 상속됐다 — 판정 '\(result.stdout)'")
    }

    @Test func externalHolderBlocksAndHeldLockIsSeenBusy() async throws {
        let file = try lockFile()
        let script = try FlockHelper.materialize(trash: trash)
        // 막히는 획득은 홀더의 전용 스레드가 "ACQUIRED" 직후에 시도한다. 테스트 태스크에서 하면 태스크의
        // 재개 홉이 홀더 보유 시간을 잠식해, 시도할 때 홀더가 이미 물러나 있다.
        let (holder, blocked) = try await FlockHelper.startHolder(scriptURL: script, lockPath: file.path,
                                                                  seconds: 30) {
            LoginFeedLock.acquire(at: file, budget: .milliseconds(300))
        }
        #expect(blocked == nil)
        // 막히지 않았다면 그 잠금을 놓는다. 쥔 채로 두면 아래 획득까지 실패해 원인이 가려진다.
        blocked?.release()
        kill(holder.processIdentifier, SIGTERM)
        await holder.reap()

        let lock = try #require(LoginFeedLock.acquire(at: file, budget: .seconds(2)))
        #expect(try await FlockHelper.probe(scriptURL: script, lockPath: file.path) == "BUSY")
        lock.release()
        #expect(try await FlockHelper.probe(scriptURL: script, lockPath: file.path) == "ACQUIRED")
    }

    /// 잠금을 얻지 못한 수명은 실행 줄 1 과 종료 1 만 남기고, 원장·조립·판정·발행에 닿지 않는다.
    @Test func lifetimeWithoutTheLockTouchesNothing() async throws {
        let fixture = try UsageFixture(trash: trash)
        let directory = fixture.environment.usageDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let held = try #require(LoginFeedLock.acquire(at: directory.appendingPathComponent(LoginFeed.lockFileName)))
        defer { held.release() }

        let clock = LoginTestClock()
        let rig = LoginFeedFixture.rig(["a"], clock: clock)
        let recorder = LoginFeedRecorder()
        let judge = LoginFeedTestJudge(rig.judge)
        let assembler = LoginFeedAssembler([.assembled], judge: judge, recorder: recorder)
        let clocks = LoginFeedTestClocks(wall: clock)
        let lifetime = await OffPool.runNonThrowing {
            LoginFeed.start(environment: fixture.environment, assemble: { try assembler.assemble() },
                            policy: LoginFeedFixture.policy, o7: .absent, userEnvironmentSet: true,
                            publish: { recorder.publish($0) }, runLine: { recorder.record(.runLine($0)) },
                            log: { recorder.record(.log($0)) }, exit: { recorder.record(.exit($0)) },
                            clocks: clocks.clocks, write: { _, _ in Issue.record("원장에 썼다") },
                            pacing: .manual, lockBudget: .milliseconds(200))
        }
        #expect(lifetime == nil)
        #expect(recorder.events == [.runLine(1), .exit(1)])
        #expect(assembler.attemptCount == 0)
        #expect(judge.batches.isEmpty)
        #expect(await rig.credentials.callCount == 0)
        #expect(try StoreIO.readData(at: LoginFeedLedger.file(in: directory)) == nil)
    }
}
