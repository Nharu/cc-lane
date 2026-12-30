import Foundation
import Testing
@testable import CCLaneKit

/// 곧 풀리는 읽기 실패 뒤의 회복. 로그인 판정과 사용량 수집이 같은 원장을 사이에 두고 도는 순서를 그대로 밟는다.
/// 키체인은 대역이고 시계는 시험이 민다.
@Suite(.offPool) struct TransientReadRecoveryTests {
    private typealias F = LoginFixtures

    /// 판정기가 `failure` 를 겪고 남긴 원장 항목.
    private static func ledgerEntry(after failure: ReadFailure) async -> LoginFeedEntry {
        let clock = LoginTestClock(Date(timeIntervalSince1970: TimeInterval(UsageCollectorTests.start)))
        let credentials = LoginScriptedCredentials(exists: [F.service("a"): [.present]],
                                                   reads: [F.service("a"): [.failed(failure)]])
        let judgment = await LoginJudgeRig(clock: clock, credentials: credentials).judge
            .judge([loginRequest("a", depth: .credential)])[0]
        return LoginFeedEntry(record: judgment.record, configDir: judgment.subject.configDir,
                              observedAt: loginMilliseconds(judgment.observedAt))
    }

    /// 판정기의 시간 초과는 원장에 종류를 남기지만 수집을 멈추지 않는다. 접근 거부는 멈춘다.
    @Test func judgeTimeoutDoesNotStopTheCollector() async throws {
        let account = UsageCollectorTests.account("a")
        let timedOut = await Self.ledgerEntry(after: .timedOut)
        #expect(timedOut.record.readFailureKind == "timed-out")
        #expect(timedOut.record.readSuspensionUntil == nil)
        let rig = try UsageCollectorTests.Rig(blobs: ["a": UsageCollectorTests.freshBlob(1)])
        try rig.writeLedger(["a": timedOut])
        let round = await rig.collector.runRound(accounts: [account])
        #expect(round.state.accounts["a"]?.lastReason == nil)
        #expect(round.state.accounts["a"]?.lastSuccess != nil)

        let denied = try UsageCollectorTests.Rig(blobs: ["a": UsageCollectorTests.freshBlob(1)])
        try denied.writeLedger(["a": await Self.ledgerEntry(after: .untrustedAccess)])
        let held = await denied.collector.runRound(accounts: [account])
        #expect(held.state.accounts["a"]?.lastFailureKind == .untrustedAccess)
        #expect(held.state.accounts["a"]?.nextAttemptAtEpoch == UsageCollectorTests.start + 3600)
        #expect(await denied.keychain.reads(of: F.slot("a")) == 0)
    }

    /// 수집기 자신의 시간 초과는 300초 뒤 회차에서 회복한다. 되풀이해도 간격이 늘지 않는다.
    @Test func collectorTimeoutRecoversAfterFiveMinutes() async throws {
        let account = UsageCollectorTests.account("a")
        let rig = try UsageCollectorTests.Rig(blobs: ["a": UsageCollectorTests.freshBlob(1)])
        await rig.keychain.failReads(of: F.slot("a"), with: .timedOut(op: .read, budget: .seconds(5)))
        for failures in 1...3 {
            let round = await rig.collector.runRound(accounts: [account])
            #expect(round.attempted == ["a"])
            #expect(round.state.accounts["a"]?.consecutiveFailures == failures)
            rig.clock.advance(299)
            #expect(await rig.collector.runRound(accounts: [account]).attempted.isEmpty)
            rig.clock.advance(1)
        }
        await rig.keychain.failReads(of: F.slot("a"), with: nil)
        let recovered = await rig.collector.runRound(accounts: [account])
        let entry = try #require(recovered.state.accounts["a"])
        #expect(entry.lastReason == nil)
        #expect(entry.lastFailureKind == nil)
        #expect(entry.consecutiveFailures == 0)
        #expect(entry.lastSuccess?.observedAtEpoch == UsageCollectorTests.start + 900)
    }

    /// 종류를 적지 않던 때의 긴 대기는 마지막 시도 300초 뒤에 풀린다.
    @Test func entryFromBeforeKindsIsPickedAfterFiveMinutes() async throws {
        let account = UsageCollectorTests.account("a")
        let rig = try UsageCollectorTests.Rig(blobs: ["a": UsageCollectorTests.freshBlob(1)])
        try UsageCollectionStore.write(UsageCollectionState(accounts: [
            "a": UsageCollectionEntry(configDir: account.configDir, lastAttemptAtEpoch: UsageCollectorTests.start,
                                      lastReason: .credentialUnreadable,
                                      nextAttemptAtEpoch: UsageCollectorTests.start + 1800, consecutiveFailures: 7),
        ]), to: rig.stateFile)
        rig.clock.advance(299)
        #expect(await rig.collector.runRound(accounts: [account]).attempted.isEmpty)
        rig.clock.advance(1)
        let round = await rig.collector.runRound(accounts: [account])
        #expect(round.attempted == ["a"])
        #expect(round.state.accounts["a"]?.consecutiveFailures == 0)
    }
}
