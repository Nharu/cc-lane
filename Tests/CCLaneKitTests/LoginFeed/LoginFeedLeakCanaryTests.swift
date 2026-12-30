import Foundation
import os
import Testing
@testable import CCLaneKit

/// 카나리 자격으로 상주 루프를 돌려 원장·사용량 파일·로그 바이트에 비밀이 남지 않음을 잰다.
///
/// 판정기는 실제 판정기에 카나리를 심은 대역 자격과 원격을 넣고, 발행은 실제 발행기로 임시 홈의
/// 사용량 파일에 쓴다. 로그 클로저가 받은 줄은 임시 파일에 이어 쓴다.
@Suite struct LoginFeedLeakCanaryTests {
    private let trash = FixtureTrash()
    private typealias F = LoginFixtures

    private static let t0 = Date(timeIntervalSince1970: 1_900_000_000)

    /// 카나리 넷 — 두 계정의 액세스·리프레시 토큰. 조직 식별자도 함께 찾는다.
    private static let canaries = [F.accessCanary(0), F.refreshCanary(0), F.accessCanary(1), F.refreshCanary(1)]
    private static let organization = "LHCANARYORG0000"

    private final class LogFile: Sendable {
        let url: URL
        private let lock = OSAllocatedUnfairLock(initialState: ())

        init(url: URL) {
            self.url = url
        }

        func append(_ line: String) {
            lock.withLock {
                let existing = (try? StoreIO.readData(at: url)) ?? nil
                var data = existing ?? Data()
                data.append(Data((line + "\n").utf8))
                try? StoreIO.writeAtomic(data, to: url, permissions: .ownerReadWrite)
            }
        }
    }

    @Test(.offPool) func secretsNeverReachTheLedgerTheUsageFileOrTheLog() async throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        let spare = try fixture.account("spare", org: UsageFixture.orgB)
        let denied = try fixture.account("denied", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work), ("spare", spare), ("denied", denied)])
        let directory = fixture.environment.usageDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // 원격 기한이 이미 지난 원장과 깨진 원장 토큰을 함께 거치도록 먼저 깨진 바이트를 둔다.
        try LoginFeedLedger.durableWrite(Data("{\"schema\":1,".utf8), LoginFeedLedger.file(in: directory))

        let clock = LoginTestClock(Self.t0)
        let expiry = clock.milliseconds + 6 * 3600 * 1000
        var exists: [String: [LoginSlotPresence]] = [:]
        var reads: [String: [LoginCredentialRead]] = [:]
        for (index, configDir) in [work, spare, denied].enumerated() {
            guard case .service(let service) = LoginSlotNaming.service(forConfigDir: configDir) else {
                Issue.record("임시 홈의 계정 디렉터리가 슬롯을 유도하지 못했다")
                return
            }
            exists[service] = [.present]
            reads[service] = [configDir == denied ? .failed(.untrustedAccess) : F.live(index, expiresAt: expiry)]
        }
        let remote = LoginScriptedRemote(clock: clock, answers: [
            (F.bearer(0), [.confirmed]),
            (F.bearer(1), [.unauthorized, .unauthorized]),
        ])
        let rig = LoginJudgeRig(clock: clock, credentials: LoginScriptedCredentials(exists: exists, reads: reads),
                                remote: remote)
        let judge = LoginFeedTestJudge(rig.judge)
        let recorder = LoginFeedRecorder()
        let assembler = LoginFeedAssembler([.assembled], judge: judge, recorder: recorder)
        let log = LogFile(url: try LoginFeedFixture.scratchDirectory(trash).appendingPathComponent("feed.log"))
        let clocks = LoginFeedTestClocks(wall: clock)
        let publisher = fixture.publisher()

        let lifetime = try #require(await OffPool.runNonThrowing {
            LoginFeed.start(environment: fixture.environment, assemble: { try assembler.assemble() },
                            policy: LoginFeedFixture.policy, o7: .absent, userEnvironmentSet: true,
                            publish: { source in
                                (try? publisher.publishOnce(now: clock.now(), login: source)) == nil ? 1 : 0
                            },
                            runLine: { log.append("publish-agent run exit=\($0)") },
                            log: { log.append($0) }, exit: { log.append("exit \($0)") },
                            clocks: clocks.clocks, write: LoginFeedLedger.durableWrite, pacing: .manual,
                            lockBudget: .seconds(1), readFailure: { log.append($0) })
        })
        defer { lifetime.lock.release() }
        let loop = lifetime.loop
        await loop.settle()
        await loop.assemblySettled()
        // 원장이 깨졌으니 첫 원격은 적재 + 720 초다. 그때까지 presence, 그 뒤 원격.
        for _ in 0..<13 {
            clocks.advance(60)
            loop.pollNow()
            await loop.settle()
            await loop.batchSettled()
            await loop.settle()
        }
        #expect(judge.batches.contains { $0.first?.depth == .remote })
        #expect(await remote.calls.count >= 1)

        let ledger = String(decoding: try #require(try StoreIO.readData(at: LoginFeedLedger.file(in: directory))),
                            as: UTF8.self)
        let usage = String(decoding: try #require(try fixture.usageBytes()), as: UTF8.self)
        let lines = String(decoding: try #require(try StoreIO.readData(at: log.url)), as: UTF8.self)
        for (label, text) in [("원장", ledger), ("사용량 파일", usage), ("로그", lines)] {
            #expect(!loginContainsCanary(text, Self.canaries + [Self.organization]), "\(label)")
        }
        // 스캔이 공허하지 않다 — 세 바이트가 모두 실제 내용을 담는다.
        #expect(ledger.contains("\"entries\""))
        #expect(usage.contains("\"login\": \"ok\""))
        #expect(lines.contains("ledger=unreadable reason=json"))
        #expect(lines.contains("assembled=yes"))
        #expect(lines.contains("read-failed denied kind=untrusted-access"))
        #expect(ledger.contains("\"read_failure_kind\":\"untrusted-access\""))
        #expect(ledger.contains("\"read_failure_at\":"))
        #expect(loginContainsCanary("x" + F.accessCanary(0), Self.canaries))
    }
}
