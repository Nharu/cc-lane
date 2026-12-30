import Foundation
import os
import Testing
@testable import CCLaneKit

// 상주 발행 루프. 수명 상한, 첫 실행 줄, 수명 줄, 기동 전 검사 대체, 막힌 조립과 막힌 배치, 판정기 마감
// 의존, previous 연속성, 실패 격리, 던진 조립의 재시도, 감시견, 가지치기, 완료 직후 재발행, 스레드 예산을
// 잰다.

@Suite struct LoginFeedLoopTests {
    private let trash = FixtureTrash()
    private typealias F = LoginFixtures
    private typealias B = LoginFeedLedgerBytes

    private static let t0 = Date(timeIntervalSince1970: 1_900_000_000)
    private static var t0Ms: Int64 { loginMilliseconds(t0) }
    private static let lifeLine = " user_env=set o7=absent"

    private func clocks() -> LoginFeedTestClocks {
        LoginFeedTestClocks(wall: LoginTestClock(Self.t0))
    }

    /// 원격 기한이 이미 지난 원장.
    private func dueLedger(_ entries: [(String, LoginFeedEntry)] = []) throws -> Data {
        try B.data(entries, finishedAt: Self.t0Ms - 3_600_000)
    }

    private func depths(_ harness: LoginFeedHarness) -> [LoginProbeDepth] {
        harness.judge.batches.compactMap { $0.first?.depth }
    }

    /// 원격 대역이 요청을 받을 때까지 기다린다. 그 전에 마감을 당기면 앞 배치의 해제된 무장을 당긴다.
    private func waitUntilProbing(_ remote: LoginScriptedRemote) async {
        for _ in 0..<4000 {
            if await remote.inFlight > 0 { return }
            await OffPool.pause(.milliseconds(5))
        }
        Issue.record("원격 호출이 시작되지 않았다")
    }

    // MARK: - 수명 상한

    @Test func onlyAnAtDeadlineBatchCompletingPastTheCapEndsTheLifetime() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), ledger: try dueLedger())
        await harness.start()
        harness.clocks.advance(1)
        // 원격은 61·661·…·3061 초에, 그 사이는 presence.
        for _ in 0..<60 {
            await harness.tick()
            await harness.drain()
        }
        // 3601 초의 presence 완료로는 끝나지 않는다.
        #expect(depths(harness).last == .presence)
        #expect(harness.recorder.exits.isEmpty)
        // 3661 초의 원격 기한 배치 완료에서 0 으로 끝난다. 배치 중간에는 끝나지 않는다.
        harness.judge.hold()
        await harness.tick()
        #expect(harness.recorder.exits.isEmpty)
        harness.judge.release()
        await harness.drain()
        #expect(depths(harness).last == .remote)
        #expect(harness.recorder.exits == [0])
        // 완료의 원장 쓰기와 발행·실행 줄이 종료보다 앞선다.
        let events = harness.recorder.events
        #expect(Array(events.suffix(3)) == [.publish, .runLine(0), .exit(0)])
        // 끝난 수명은 더 폴하지 않는다.
        let published = harness.recorder.publishCount
        await harness.tick()
        #expect(harness.recorder.publishCount == published)
    }

    @Test func markerFailureDemotedDeadlineBatchStillEndsTheLifetime() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), ledger: try dueLedger())
        await harness.start()
        harness.clocks.advance(1)
        for _ in 0..<60 {
            await harness.tick()
            await harness.drain()
        }
        #expect(harness.recorder.exits.isEmpty)
        harness.sink.setFailing(true)
        await harness.tick()
        await harness.drain()
        #expect(depths(harness).last == .presence)
        #expect(harness.recorder.exits == [0])
    }

    @Test func unassembledLifetimeEndsOnTheFirstTickPastTheCap() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(),
                                           steps: [.failed(.keychainPathOutsideHome)])
        await harness.start()
        for _ in 0..<59 { await harness.tick() }   // 3540 초
        harness.clocks.advance(59)
        await harness.poll()                       // 3599 초 — 틱이 아니다.
        #expect(harness.recorder.exits.isEmpty)
        await harness.tick(1)                      // 3600 초
        #expect(harness.recorder.exits == [0])
        #expect(harness.judge.batches.isEmpty)
    }

    @Test func assembledLifetimeDoesNotEndOnTicksOrPresenceCompletions() async throws {
        // 원장이 없으면 첫 원격 기한은 720 초 뒤다. 60 초의 presence 배치를 붙든 채 수명 상한을 넘긴다.
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks())
        await harness.start()
        harness.judge.hold()
        for _ in 0..<61 { await harness.tick() }
        await harness.judge.entered(1)
        #expect(harness.judge.batches.count == 1)
        #expect(harness.recorder.exits.isEmpty)
        harness.judge.release()
        await harness.drain()
        #expect(harness.recorder.exits.isEmpty, "presence 배치의 완료로는 끝나지 않는다")
    }

    // MARK: - 즉시 발행 요청

    @Test(.offPool) func newRequestPublishesBeforeTheTickAndMovesTheNextTick() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(),
                                           steps: [.failed(.keychainPathOutsideHome)])
        await harness.start()
        let published = harness.recorder.publishCount
        harness.clocks.advance(30)
        harness.publishRequest.set("6F9619FF-8B86-D011-B42D-00C04FC964FF")
        await harness.poll()                       // 30 초 — 틱이 아니지만 새 요청이다.
        #expect(harness.recorder.publishCount == published + 1)
        harness.clocks.advance(45)
        await harness.poll()                       // 75 초 — 요청 틱에서 45 초라 틱이 아니다.
        #expect(harness.recorder.publishCount == published + 1)
        await harness.tick(15)                     // 90 초 — 요청 틱에서 60 초.
        #expect(harness.recorder.publishCount == published + 2)
    }

    @Test(.offPool) func consumedRequestDoesNotPublishAgain() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(),
                                           steps: [.failed(.keychainPathOutsideHome)])
        // 기동 때 이미 있던 요청은 첫 틱이 반영한다.
        harness.publishRequest.set("6F9619FF-8B86-D011-B42D-00C04FC964FF")
        await harness.start()
        let published = harness.recorder.publishCount
        await harness.tick(10)
        #expect(harness.recorder.publishCount == published)

        harness.publishRequest.set("6F9619FF-8B86-D011-B42D-00C04FC964FE")
        await harness.tick(10)
        #expect(harness.recorder.publishCount == published + 1)
        await harness.tick(10)
        #expect(harness.recorder.publishCount == published + 1, "같은 토큰으로는 다시 발행하지 않는다")
        harness.publishRequest.set(nil)
        await harness.tick(10)
        #expect(harness.recorder.publishCount == published + 1, "요청이 사라져도 발행하지 않는다")
    }

    // MARK: - 첫 실행 줄과 수명 줄

    @Test func firstPublishAndRunLinePrecedeTheFirstAssemblyAttempt() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks())
        await harness.start()
        let publish = try #require(harness.recorder.firstIndex(of: .publish))
        let runLine = try #require(harness.recorder.firstIndex(of: .runLine(0)))
        let assemble = try #require(harness.recorder.firstIndex(of: .assemble))
        #expect(publish < runLine)
        #expect(runLine < assemble)
        #expect(harness.recorder.firstIndex(of: .log("assembled=no" + Self.lifeLine)) ?? .max < publish)
    }

    @Test func lifetimeLinesAreClosedTokens() async throws {
        let cases: [([LoginFeedAssembler.Step], [String])] = [
            ([.assembled], ["assembled=no", "assembled=yes"]),
            ([.failed(.keychainPathOutsideHome)],
             ["assembled=no", "assembled=failed assembly_reason=keychain_path_outside_home"]),
            ([.failed(.policyNil)], ["assembled=no", "assembled=failed assembly_reason=policy_nil"]),
            ([.throwing, .assembled], ["assembled=no", "assembled=no assembly_reason=throw", "assembled=yes"]),
        ]
        for (steps, expected) in cases {
            let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), steps: steps)
            await harness.start()
            await harness.tick()
            await harness.loop.assemblySettled()
            await harness.loop.settle()
            // 조립이 성공한 경우 tick 이 띄운 배치의 원장 쓰기가 트래시 해제와 겹치지 않게 끝낸다.
            await harness.drain()
            #expect(harness.recorder.logs == expected.map { $0 + Self.lifeLine }, "\(expected)")
        }
        // 정책이 없으면 조립을 시도하지 않는다.
        let noPolicy = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), policy: nil)
        await noPolicy.start()
        #expect(noPolicy.recorder.logs == ["assembled=no", "assembled=failed assembly_reason=policy_nil"]
                .map { $0 + Self.lifeLine })
        #expect(noPolicy.assembler.attemptCount == 0)

        let allowed = #/^(assembled=(no|yes|failed)( assembly_reason=(throw|o7|policy_nil|keychain_path_outside_home))? user_env=(set|unset) o7=(absent|fallback)|ledger=(unreadable reason=(io|json|schema|version)|entry_dropped reason=config_dir_mismatch))$/#
        for line in noPolicy.recorder.logs {
            #expect(line.wholeMatch(of: allowed) != nil, "\(line)")
        }
    }

    // MARK: - 기동 전 검사 대체(파사드)

    @Test(.offPool) func o7FallbackNeverAssemblesAndNullsEveryAccount() async throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: nil)
        try fixture.writeInventory([("work", work)])
        let directory = fixture.environment.usageDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try LoginFeedLedger.durableWrite(
            try B.data([B.entry("work", token: .revoked, observedAt: Self.t0Ms, configDir: work)]),
            LoginFeedLedger.file(in: directory))

        let clocks = clocks()
        let recorder = LoginFeedRecorder()
        let judge = LoginFeedTestJudge(LoginFeedFixture.rig([], clock: clocks.wall).judge)
        let assembler = LoginFeedAssembler([.assembled], judge: judge, recorder: recorder)
        let lifetime = try #require(await OffPool.runNonThrowing {
            LoginFeed.start(environment: fixture.environment, assemble: { try assembler.assemble() },
                            policy: LoginFeedFixture.policy, o7: .fallback, userEnvironmentSet: false,
                            publish: { recorder.publish($0) }, runLine: { recorder.record(.runLine($0)) },
                            log: { recorder.record(.log($0)) }, exit: { recorder.record(.exit($0)) },
                            clocks: clocks.clocks, write: LoginFeedLedger.durableWrite, pacing: .manual,
                            lockBudget: .seconds(1))
        })
        defer { lifetime.lock.release() }
        await lifetime.loop.settle()
        clocks.advance(60)
        lifetime.loop.pollNow()
        await lifetime.loop.settle()

        #expect(assembler.attemptCount == 0)
        #expect(recorder.logs == ["assembled=no user_env=unset o7=fallback",
                                  "assembled=failed assembly_reason=o7 user_env=unset o7=fallback"])
        #expect(recorder.lastSource == .judged([]))
        #expect(recorder.publishCount == 2)
        #expect(judge.batches.isEmpty)
    }

    // MARK: - 막힌 조립

    @Test func hungAssemblyDoesNotStopPublishing() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), steps: [.hang])
        harness.loop.start()
        await harness.loop.settle()
        let before = harness.recorder.publishCount
        for _ in 0..<3 { await harness.tick() }
        #expect(harness.recorder.publishCount - before == 3)
        #expect(harness.recorder.runLines.count == before + 3)
        #expect(harness.assembler.attemptCount == 1)
        harness.assembler.releaseHang()
        await harness.loop.assemblySettled()
        #expect(harness.assembler.attemptCount == 1)
    }

    // MARK: - 막힌 판정 배치

    @Test(.offPool) func hungBatchKeepsTheEnvelopeFresh() async throws {
        let clocks = clocks()
        let rig = LoginFeedFixture.rig(["a", "b"], clock: clocks.wall)
        await rig.remote.hangAll()
        let harness = try LoginFeedHarness(trash: trash, names: ["a", "b"], inner: rig.judge, clocks: clocks,
                                           ledger: try dueLedger())
        await harness.start()
        await harness.tick()
        await waitUntilProbing(rig.remote)
        #expect(harness.judge.batches.count == 1)
        var published = harness.recorder.publishCount
        for _ in 0..<4 {
            await harness.tick()
            #expect(harness.recorder.publishCount == published + 1, "막힌 배치 동안에도 틱마다 발행한다")
            published = harness.recorder.publishCount
        }
        #expect(await harness.loop.hasBatch())
        #expect(harness.judge.batches.count == 1)
        // 판정기 마감이 배치를 끝낸다.
        rig.arming.pullLatest()
        await harness.drain()
        #expect(!(await harness.loop.hasBatch()))
    }

    /// 루프는 배치에 따로 상한을 두지 않고 판정기 마감에 기댄다 — 마감이 울리면 원장 쓰기와 발행 뒤
    /// 수명이 끝난다.
    @Test(.offPool) func pastTheCapTheJudgeDeadlineEndsTheLifetime() async throws {
        let clocks = clocks()
        let rig = LoginFeedFixture.rig(["a"], clock: clocks.wall)
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], inner: rig.judge, clocks: clocks,
                                           ledger: try dueLedger())
        await harness.start()
        harness.clocks.advance(1)
        for _ in 0..<60 {
            await harness.tick()
            await harness.drain()
        }
        await rig.remote.hangAll()
        let writes = harness.sink.writeCount
        await harness.tick()   // 3661 초, 원격 기한
        await waitUntilProbing(rig.remote)
        #expect(depths(harness).last == .remote)
        #expect(harness.recorder.exits.isEmpty)
        #expect(rig.arming.armedDurations.last == LoginFeedFixture.policy.batchDeadline)
        rig.arming.pullLatest()
        await harness.drain()
        #expect(harness.recorder.exits == [0])
        #expect(harness.sink.writeCount == writes + 2, "앞쓰기 표지와 완료 원장")
        #expect(Array(harness.recorder.events.suffix(3)) == [.publish, .runLine(0), .exit(0)])
    }

    // MARK: - profile 원격 확인이 꺼진 판정기

    /// 루프는 일정대로 원격 깊이를 요청하고, 허용하지 않는 판정기는 원격 호출 없이 로컬 판정으로 답한다.
    /// 원격 일괄 표지는 그 기한에 한 번만 쓰이고, 다음 기한 전에는 원격 깊이를 되풀이하지 않는다.
    @Test(.offPool) func disallowedJudgeKeepsTheRemoteScheduleWithoutProbing() async throws {
        let clocks = clocks()
        let expiry = clocks.wall.milliseconds + 6 * 3600 * 1000
        let credentials = LoginScriptedCredentials(exists: [F.service("a"): Array(repeating: .present, count: 16)],
                                                   reads: [F.service("a"): [F.live(0, expiresAt: expiry)]])
        let remote = LoginScriptedRemote(clock: clocks.wall, answers: [(F.bearer(0), [.confirmed])])
        let allowanceReads = OSAllocatedUnfairLock(initialState: 0)
        let allowed: @Sendable () -> Bool = {
            allowanceReads.withLock { $0 += 1 }
            return false
        }
        let policy = try #require(LoginJudgePolicy(remoteCheckAllowed: allowed))
        let rig = LoginJudgeRig(clock: clocks.wall, credentials: credentials, remote: remote, policy: policy)
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], inner: rig.judge, clocks: clocks,
                                           ledger: try dueLedger())
        await harness.begin()
        #expect(depths(harness) == [.remote])
        let first = harness.judge.results.first?.first
        #expect(first?.verdict == .ok(.localCredential(.remoteNotRequested, horizonPassed: false)))
        let marker = try harness.ledger().remoteBatch
        let startedAt = try #require(marker.startedAt)
        #expect(marker.finishedAt != nil)

        // 최소 간격(600초) 안의 틱들.
        for _ in 0..<9 {
            await harness.tick()
            await harness.drain()
        }
        #expect(depths(harness).count == 10)
        #expect(depths(harness).dropFirst().allSatisfy { $0 == .presence })
        #expect(try harness.ledger().remoteBatch.startedAt == startedAt)
        #expect(allowanceReads.withLock { $0 } == 1)
        #expect(await remote.calls.isEmpty)
    }

    // MARK: - previous 연속성

    @Test func previousIsTheLastCarryEvenAfterAnUnobservedVerdict() async throws {
        let clocks = clocks()
        let expiry = clocks.wall.milliseconds + 6 * 3600 * 1000
        let credentials = LoginScriptedCredentials(exists: [F.service("a"): [.present, .failed, .present]],
                                                   reads: [F.service("a"): [F.live(0, expiresAt: expiry)]])
        let remote = LoginScriptedRemote(clock: clocks.wall, answers: [(F.bearer(0), [.confirmed])])
        let rig = LoginJudgeRig(clock: clocks.wall, credentials: credentials, remote: remote)
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], inner: rig.judge, clocks: clocks,
                                           ledger: try dueLedger())
        await harness.begin()
        for _ in 0..<2 {
            await harness.tick()
            await harness.drain()
        }
        let batches = harness.judge.batches
        let results = harness.judge.results
        #expect(batches.count == 3)
        #expect(batches[0].first?.previous == nil)
        for index in 1..<batches.count {
            #expect(batches[index].first?.previous == results[index - 1].first?.carry, "\(index)")
        }
        // 관측하지 못한 판정이 끼어도 토큰은 이어진다.
        let unobserved = results.contains { batch in
            if case .unobserved = batch.first?.verdict { true } else { false }
        }
        #expect(unobserved)
        #expect(results.allSatisfy { $0.first?.carry.token == .ok })
        #expect(harness.lastTokens() == ["a": .ok])
    }

    @Test func restoredCarryIsThePreviousOfTheFirstRequest() async throws {
        let ledger = try dueLedger([B.entry("a", token: .revoked, observedAt: Self.t0Ms - 1000)])
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), ledger: ledger)
        await harness.begin()
        #expect(harness.judge.batches.first?.first?.previous == .seeded(from: .revoked))
    }

    // MARK: - 실패 격리

    @Test func publishFailureDoesNotStopBatches() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), ledger: try dueLedger())
        harness.recorder.setPublishCode(3)
        await harness.begin()
        await harness.tick()
        await harness.drain()
        #expect(harness.judge.results.count == 2)
        #expect(harness.recorder.runLines.allSatisfy { $0 == 3 })
        #expect(try harness.ledger().entries["a"] != nil)
    }

    @Test func failedJudgmentsAndUnreadableInventoryDoNotStopPublishing() async throws {
        let clocks = clocks()
        let credentials = LoginScriptedCredentials(exists: [F.service("a"): [.failed]])
        let rig = LoginJudgeRig(clock: clocks.wall, credentials: credentials)
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], inner: rig.judge, clocks: clocks)
        await harness.begin()
        #expect(harness.judge.results.count == 1)
        let published = harness.recorder.publishCount
        harness.inventory.set(nil)
        await harness.tick()
        await harness.drain()
        #expect(harness.recorder.publishCount == published + 1)
        #expect(harness.recorder.lastSource == .judged([]))
        #expect(harness.judge.batches.count == 1, "읽을 수 없는 인벤토리로는 배치를 시작하지 않는다")
    }

    // MARK: - 던진 조립

    @Test func thrownAssemblyIsRetriedOnceOnTheNextTick() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(),
                                           steps: [.throwing, .assembled])
        await harness.start()
        #expect(harness.assembler.attemptCount == 1)
        await harness.tick()
        await harness.loop.assemblySettled()
        #expect(harness.assembler.attemptCount == 2)
        await harness.tick()
        await harness.drain()
        #expect(harness.assembler.attemptCount == 2)
        #expect(harness.judge.batches.count == 1)
    }

    @Test func confirmedFailureIsNeverRetried() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(),
                                           steps: [.failed(.keychainPathOutsideHome), .assembled])
        await harness.start()
        for _ in 0..<3 { await harness.tick() }
        await harness.loop.assemblySettled()
        #expect(harness.assembler.attemptCount == 1)
    }

    // MARK: - 감시견

    @Test func watchdogFiresOnlyAfter180SecondsWithoutAFinishedPublish() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks())
        await harness.start()
        let gate = DispatchSemaphore(value: 0)
        harness.recorder.setPublishHook { gate.wait() }
        harness.clocks.advance(60)
        harness.loop.pollNow()   // 발행 안에서 막힌다.

        harness.clocks.advance(wall: 0, continuous: 0, uptime: 119)
        harness.loop.checkWatchdog()
        #expect(harness.recorder.exits.isEmpty)   // 마지막 발행 완료에서 179 초
        harness.clocks.advance(wall: 0, continuous: 0, uptime: 2)
        harness.loop.checkWatchdog()
        #expect(harness.recorder.exits == [1])    // 181 초
        harness.loop.checkWatchdog()
        #expect(harness.recorder.exits == [1], "한 번만 끝낸다")

        harness.recorder.setPublishHook(nil)
        gate.signal()
        await harness.loop.settle()
        // 풀린 폴이 시작한 배치를 시험 안에서 끝낸다.
        await harness.drain()
    }

    @Test func watchdogIgnoresTimeSpentAsleep() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks())
        await harness.start()
        harness.clocks.advance(wall: 3600, continuous: 3600, uptime: 0)
        harness.loop.checkWatchdog()
        #expect(harness.recorder.exits.isEmpty)
    }

    // MARK: - 가지치기

    @Test func droppedIdsStayOnlyWhileAHoldOrSuspensionLasts() async throws {
        let future = Self.t0Ms + 3_600_000
        let ledger = try dueLedger([
            B.entry("held", token: .ok, observedAt: Self.t0Ms - 1000, heldUntil: future),
            B.entry("suspended", token: .ok, observedAt: Self.t0Ms - 1000, suspensionUntil: future,
                    failureKind: CredentialReadFailureKind.untrustedAccess.rawValue),
            B.entry("kindless", token: .ok, observedAt: Self.t0Ms - 1000, suspensionUntil: future),
            B.entry("plain", token: .revoked, observedAt: Self.t0Ms - 1000, lastRemote: Self.t0Ms - 1000),
            B.entry("expired", token: .ok, observedAt: Self.t0Ms - 1000, heldUntil: Self.t0Ms - 1),
        ])
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), ledger: ledger)
        await harness.begin()
        #expect(Set(try harness.ledger().entries.keys) == ["a", "held", "suspended"])

        // 보류가 끝나면 지워진다.
        harness.clocks.advance(3600)
        await harness.tick()
        await harness.drain()
        #expect(Set(try harness.ledger().entries.keys) == ["a"])
    }

    @Test func returningIdKeepsItsHeldSpacing() async throws {
        let future = Self.t0Ms + 3_600_000
        let ledger = try dueLedger([B.entry("b", token: .ok, observedAt: Self.t0Ms - 1000, heldUntil: future)])
        let harness = try LoginFeedHarness(trash: trash, names: ["a", "b"], clocks: clocks(), ledger: ledger)
        harness.inventory.set([F.subject("a")])
        await harness.begin()
        harness.inventory.set([F.subject("a"), F.subject("b")])
        await harness.tick()
        await harness.drain()
        let request = try #require(harness.judge.batches.last?.first { $0.subject.id == "b" })
        #expect(request.previous?.remoteHeldUntil == loginDate(milliseconds: future))
    }

    // MARK: - 읽기 실패 기록

    /// 자격을 읽어 실패한 배치만 줄을 남긴다. 거부된 계정은 한 시간 동안 읽지 않으므로 그 사이 원격 깊이의
    /// 배치에도 줄이 없고, 시간 초과는 읽을 때마다 남는다.
    @Test(.offPool) func onlyBatchesThatReadAndFailLeaveALine() async throws {
        let clocks = clocks()
        let credentials = LoginScriptedCredentials(
            exists: [F.service("a"): [.present], F.service("b"): [.present]],
            reads: [F.service("a"): [.failed(.untrustedAccess)], F.service("b"): [.failed(.timedOut)]])
        let rig = LoginJudgeRig(clock: clocks.wall, credentials: credentials,
                                remote: LoginScriptedRemote(clock: clocks.wall, answers: []),
                                policy: LoginFeedFixture.policy)
        let harness = try LoginFeedHarness(trash: trash, names: ["a", "b"], inner: rig.judge, clocks: clocks,
                                           ledger: try dueLedger())
        let denied = "read-failed a kind=untrusted-access"
        let timedOut = "read-failed b kind=timed-out"
        func count(_ line: String) -> Int { harness.recorder.readFailures.filter { $0 == line }.count }
        func remoteBatches() -> Int { harness.judge.batches.filter { $0.first?.depth == .remote }.count }

        await harness.begin()
        #expect(harness.recorder.readFailures == [denied, timedOut])
        for _ in 0..<59 {
            await harness.tick()
            await harness.drain()
        }
        #expect(remoteBatches() > 1)
        #expect(count(denied) == 1)
        #expect(count(timedOut) == remoteBatches())
        for _ in 0..<31 {
            await harness.tick()
            await harness.drain()
        }
        #expect(count(denied) == 2)
        #expect(count(timedOut) == remoteBatches())
        #expect(Set(harness.recorder.readFailures) == [denied, timedOut])
    }

    /// 다시 뜬 수명은 원장에서 이어받은 실패를 새 실패로 적지 않는다.
    @Test(.offPool) func aRestoredFailureIsNotLoggedAgain() async throws {
        let ledger = try dueLedger([
            B.entry("a", token: .ok, observedAt: Self.t0Ms - 1000, suspensionUntil: Self.t0Ms + 1_800_000,
                    failureKind: CredentialReadFailureKind.untrustedAccess.rawValue, failureAt: Self.t0Ms - 1000),
        ])
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), ledger: ledger)
        await harness.begin()
        #expect(harness.judge.batches.last?.first?.previous?.readFailureKind == .untrustedAccess)
        #expect(harness.recorder.readFailures.isEmpty)
        #expect(try harness.ledger().entries["a"]?.record.readFailureAt == Self.t0Ms - 1000)
    }

    // MARK: - 완료 직후 재발행

    @Test func completionRepublishesWithoutWaitingForATick() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), ledger: try dueLedger())
        await harness.start()
        harness.judge.hold()
        await harness.tick()
        let published = harness.recorder.publishCount
        #expect(harness.lastTokens().isEmpty)
        harness.judge.release()
        await harness.drain()
        #expect(harness.recorder.publishCount == published + 1)
        #expect(harness.lastTokens() == ["a": .ok])
        #expect(Array(harness.recorder.events.suffix(2)) == [.publish, .runLine(0)])
    }

    // MARK: - 사용량 수집

    /// 수집 대역이 회차 `count` 개를 받을 때까지 기다린다.
    private func waitForRounds(_ collection: LoginFeedTestCollection, _ count: Int) async {
        for _ in 0..<4000 {
            if collection.rounds.count >= count { return }
            await OffPool.pause(.milliseconds(5))
        }
        Issue.record("수집 회차가 시작되지 않았다")
    }

    /// 회차가 상한을 넘겨 붙들려도 발행 틱은 회차를 기다리지 않아 감시견이 수명을 끝내지 않는다. 회차 상한은
    /// 감시견보다 짧고, 앞 회차가 돌아오지 않았으면 새 회차를 열지 않는다.
    @Test(.offPool) func heldCollectionRoundBlocksNeitherTicksNorTheWatchdog() async throws {
        #expect(LoginFeedSchedule.collectionRoundLimit < LoginFeedSchedule.watchdog)
        let collection = LoginFeedTestCollection()
        let harness = try LoginFeedHarness(trash: trash, names: ["a", "b"], clocks: clocks(),
                                           collection: collection)
        await harness.start()
        #expect(collection.opened == 1)
        #expect(collection.rounds.isEmpty, "손으로 미는 수명은 회차를 스스로 열지 않는다")
        collection.hold()
        harness.loop.collectNow()
        await waitForRounds(collection, 1)
        #expect(collection.rounds == [["a", "b"]])

        let published = harness.recorder.publishCount
        for _ in 0..<4 {
            await harness.tick()
            await harness.drain()
            harness.loop.checkWatchdog()
        }
        #expect(harness.recorder.publishCount >= published + 4)
        #expect(harness.recorder.exits.isEmpty)

        harness.loop.collectNow()
        #expect(await harness.loop.isCollecting())
        #expect(collection.rounds.count == 1)

        collection.release()
        await harness.loop.collectionSettled()
        harness.loop.collectNow()
        await harness.loop.collectionSettled()
        #expect(collection.rounds.count == 2)
    }

    /// 수집 작업에 넘기는 남은 수명은 연속 시계로 잰 수명 상한까지의 시간이고 상한을 넘기면 0 이다.
    @Test(.offPool) func collectionSeesTheRemainingLifetime() async throws {
        let collection = LoginFeedTestCollection()
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), collection: collection)
        await harness.start()
        #expect(collection.lifetimeRemaining == LoginFeedSchedule.lifetime)
        harness.clocks.advance(wall: 0, continuous: 3500, uptime: 0)
        let remaining = try #require(collection.lifetimeRemaining)
        #expect(remaining == .seconds(100))
        #expect(remaining < LoginFeedSchedule.collectionRoundLimit)
        harness.clocks.advance(wall: 0, continuous: 200, uptime: 0)
        #expect(collection.lifetimeRemaining == .zero)
    }

    /// 계획된 수명 종료 뒤에는 새 회차를 열지 않는다.
    @Test(.offPool) func collectionEndsWithThePlannedLifetime() async throws {
        let collection = LoginFeedTestCollection()
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), ledger: try dueLedger(),
                                           collection: collection)
        await harness.start()
        harness.loop.collectNow()
        await waitForRounds(collection, 1)
        await harness.loop.collectionSettled()
        harness.clocks.advance(1)
        while harness.recorder.exits.isEmpty, harness.judge.batches.count < 200 {
            await harness.tick()
            await harness.drain()
        }
        #expect(harness.recorder.exits == [0])
        harness.loop.collectNow()
        await harness.loop.collectionSettled()
        #expect(collection.rounds.count == 1)
    }

    /// 감시견이 끝낸 수명도 새 회차를 열지 않는다.
    @Test(.offPool) func collectionStopsWhenTheWatchdogFires() async throws {
        let collection = LoginFeedTestCollection()
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), collection: collection)
        await harness.start()
        harness.clocks.advance(wall: 0, continuous: 0, uptime: 181)
        harness.loop.checkWatchdog()
        #expect(harness.recorder.exits == [1])
        harness.loop.collectNow()
        await harness.loop.collectionSettled()
        #expect(collection.rounds.isEmpty)
    }

    /// 조립이 수집 작업을 싣지 않았거나 확정 실패한 수명은 회차를 열지 않는다.
    @Test(.offPool) func failedAssemblyOpensNoCollection() async throws {
        let collection = LoginFeedTestCollection()
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(),
                                           steps: [.failed(.keychainPathOutsideHome)], collection: collection)
        await harness.start()
        harness.loop.collectNow()
        await harness.loop.collectionSettled()
        #expect(collection.opened == 0)
        #expect(collection.rounds.isEmpty)
    }

    // MARK: - 다시 읽기 요청

    /// 새 요청은 틱을 기다리지 않고 회차를 열고, 그 회차가 끝난 뒤 한 번 발행한다. 같은 요청으로는 다시 열지 않으며
    /// 정규 틱의 때도 옮기지 않는다.
    @Test(.offPool) func newReadRequestCollectsThenPublishes() async throws {
        let collection = LoginFeedTestCollection()
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), collection: collection)
        await harness.start()
        let published = harness.recorder.publishCount
        collection.hold()
        harness.clocks.advance(10)
        harness.readRetries.set("a", at: Self.t0Ms + 10_000)
        await harness.poll()
        await waitForRounds(collection, 1)
        #expect(collection.rounds == [["a"]])
        #expect(harness.recorder.publishCount == published, "회차가 끝나기 전에는 발행하지 않는다")
        collection.release()
        await harness.loop.collectionSettled()
        await harness.loop.settle()
        #expect(harness.recorder.publishCount == published + 1)
        #expect(Array(harness.recorder.events.suffix(2)) == [.publish, .runLine(0)])
        #expect(harness.judge.batches.isEmpty)

        harness.clocks.advance(10)
        await harness.pollAndCollect()
        #expect(collection.rounds.count == 1)
        #expect(harness.recorder.publishCount == published + 1)
        await harness.tick(40)                     // 60 초 — 기동 틱에서 센 정규 틱이다.
        #expect(harness.recorder.publishCount == published + 2)
        await harness.drain()
    }

    /// 도는 회차는 요청을 이미 지나쳤을 수 있으므로 끝난 뒤 하나 더 연다. 그사이 온 요청 여럿은 그 회차 하나가 답한다.
    @Test(.offPool) func requestsDuringARoundShareTheNextRound() async throws {
        let collection = LoginFeedTestCollection()
        let harness = try LoginFeedHarness(trash: trash, names: ["a", "b"], clocks: clocks(), collection: collection)
        await harness.start()
        let published = harness.recorder.publishCount
        collection.hold()
        harness.loop.collectNow()
        await waitForRounds(collection, 1)
        harness.readRetries.set("a", at: Self.t0Ms + 1)
        await harness.poll()
        harness.readRetries.set("b", at: Self.t0Ms + 2)
        await harness.poll()
        #expect(await harness.loop.isCollecting())
        #expect(collection.rounds.count == 1)

        collection.release()
        await waitForRounds(collection, 2)
        await harness.loop.collectionSettled()
        await harness.loop.settle()
        #expect(collection.rounds.count == 2)
        #expect(harness.recorder.publishCount == published + 1, "요청에 답한 회차 뒤에만 발행한다")
    }

    /// 기동 때 이미 있던 요청으로는 폴이 회차를 열지 않는다. 조립 뒤 첫 회차가 답한다.
    @Test(.offPool) func requestPresentAtStartOpensNoExtraRound() async throws {
        let collection = LoginFeedTestCollection()
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), collection: collection)
        harness.readRetries.set("a", at: Self.t0Ms - 1000)
        await harness.start()
        harness.clocks.advance(10)
        await harness.pollAndCollect()
        #expect(collection.rounds.isEmpty)
        harness.readRetries.set("a", at: Self.t0Ms + 10_000)
        await harness.pollAndCollect()
        #expect(collection.rounds.count == 1)
    }

    /// 인벤토리를 읽지 못해 열지 못한 요청은 남아 있다가 다음에 열리는 회차가 답한다.
    @Test(.offPool) func unopenedRequestIsAnsweredByTheNextRound() async throws {
        let collection = LoginFeedTestCollection()
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), collection: collection)
        await harness.start()
        let published = harness.recorder.publishCount
        harness.inventory.set(nil)
        harness.readRetries.set("a", at: Self.t0Ms + 1)
        await harness.pollAndCollect()
        #expect(collection.rounds.isEmpty)
        #expect(harness.recorder.publishCount == published)

        harness.inventory.set([F.subject("a")])
        for _ in 0..<2 {
            harness.loop.collectNow()
            await harness.loop.collectionSettled()
            await harness.loop.settle()
        }
        #expect(collection.rounds.count == 2)
        #expect(harness.recorder.publishCount == published + 1, "정규 회차는 발행하지 않는다")
    }

    /// 수명이 끝난 뒤에 돌아온 회차는 발행하지 않고 다음 회차도 열지 않는다.
    @Test(.offPool) func answerAfterTheLifetimeIsNotPublished() async throws {
        let collection = LoginFeedTestCollection()
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), collection: collection)
        await harness.start()
        collection.hold()
        harness.readRetries.set("a", at: Self.t0Ms + 1)
        await harness.poll()
        await waitForRounds(collection, 1)
        harness.readRetries.set("a", at: Self.t0Ms + 2)
        await harness.poll()
        let published = harness.recorder.publishCount
        harness.clocks.advance(wall: 0, continuous: 0, uptime: 181)
        harness.loop.checkWatchdog()
        #expect(harness.recorder.exits == [1])
        collection.release()
        await harness.loop.collectionSettled()
        await harness.loop.settle()
        #expect(collection.rounds.count == 1)
        #expect(harness.recorder.publishCount == published)
    }

    /// 배치는 마지막 실패보다 늦은 요청이 있는 계정의 억제만 빼고 판정기에 넘긴다. 다른 계정과 원장은 그대로다.
    @Test(.offPool) func batchDropsTheSuspensionOfARequestedAccount() async throws {
        let until = Self.t0Ms + 3_000_000
        let entries = ["a", "b"].map {
            B.entry($0, token: .ok, observedAt: Self.t0Ms - 1000, lastRemote: Self.t0Ms - 5000, suspensionUntil: until,
                    failureKind: "untrusted-access", failureAt: Self.t0Ms - 1000)
        }
        for (pressed, released) in [(Self.t0Ms - 1001, false), (Self.t0Ms - 1000, true)] {
            let harness = try LoginFeedHarness(trash: trash, names: ["a", "b"], clocks: clocks(),
                                               ledger: try B.data(entries))
            harness.readRetries.set("a", at: pressed)
            await harness.start()
            harness.judge.hold()
            await harness.tick()
            await harness.judge.entered(1)
            let batch = try #require(harness.judge.batches.first)
            let previous = Dictionary(uniqueKeysWithValues: batch.map { ($0.subject.id, $0.previous) })
            let requested = try #require(previous["a"] ?? nil)
            let other = try #require(previous["b"] ?? nil)
            #expect((requested.readSuspension == nil) == released)
            #expect(requested.lastRemoteAttemptAt == loginDate(milliseconds: Self.t0Ms - 5000))
            #expect(other.readSuspension?.until == loginDate(milliseconds: until))
            harness.judge.release()
            await harness.drain()
        }
    }

    // MARK: - 스레드 예산

    /// 막힌 조립과 막힌 키체인 읽기가 있어도 루프는 시도를 하나씩만 들고 있는다 — 틱이 거듭돼도 조립
    /// 시도와 릴레이 호출이 늘지 않는다.
    @Test(.offPool) func blockedCallsDoNotMultiplyAcrossTicks() async throws {
        let hung = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), steps: [.hang])
        hung.loop.start()
        await hung.loop.settle()
        for _ in 0..<20 { await hung.tick() }
        #expect(hung.assembler.attemptCount == 1)
        #expect(hung.recorder.publishCount == 21)

        let clocks = clocks()
        let rig = LoginFeedFixture.rig(["a"], clock: clocks.wall)
        await rig.credentials.holdNextRead(of: F.service("a"))
        let wedged = try LoginFeedHarness(trash: trash, names: ["a"], inner: rig.judge, clocks: clocks,
                                          ledger: try dueLedger())
        await wedged.start()
        await wedged.tick()
        await rig.credentials.waitUntilHeld()
        for _ in 0..<20 { await wedged.tick() }
        #expect(await rig.credentials.readCalls.count == 1)
        #expect(wedged.judge.batches.count == 1)
        #expect(wedged.recorder.publishCount == 22)

        await rig.credentials.release(with: .entryMissing)
        rig.arming.pullLatest()
        await wedged.drain()
        hung.assembler.releaseHang()
        await hung.loop.assemblySettled()
    }
}
