import Foundation
import Testing
@testable import CCLaneKit

// 발행 스냅숏과 null 규칙. 나이 창·주체 일치·조립 실패·던진 조립·조립 전·두 경로의 동등·재기동·인벤토리
// 밖 항목을 잰다.

@Suite struct LoginFeedSnapshotTests {
    private let trash = FixtureTrash()
    private typealias F = LoginFixtures
    private typealias B = LoginFeedLedgerBytes

    private static let t0 = Date(timeIntervalSince1970: 1_900_000_000)
    private static var t0Ms: Int64 { loginMilliseconds(t0) }

    private static func entries(_ list: [(String, LoginFeedEntry)]) -> [String: LoginFeedEntry] {
        Dictionary(list, uniquingKeysWith: { first, _ in first })
    }

    private static func source(_ subjects: [LoginSubject], _ list: [(String, LoginFeedEntry)],
                               now: Date = t0) -> UsageLoginSource {
        LoginFeedSnapshot.source(subjects: subjects, entries: entries(list), now: now, allNull: false)
    }

    // MARK: - 나이 경계

    @Test func ageWindowBoundaries() {
        let subject = F.subject("a")
        for (age, expected) in [(Int64(300_000), true), (301_000, false), (-1_000, false), (0, true)] {
            let source = Self.source([subject], [B.entry("a", token: .revoked, observedAt: Self.t0Ms - age)])
            #expect(source == .judged(expected ? [UsageLoginEntry(subject: subject, token: .revoked)] : []),
                    "\(age)")
        }
    }

    // MARK: - 주체 불일치

    @Test func sameIdOtherDirectoryIsNull() {
        let source = Self.source([LoginSubject(id: "a", configDir: F.directory("b"))],
                                 [B.entry("a", token: .ok, observedAt: Self.t0Ms)])
        #expect(source == .judged([]))
    }

    @Test func entriesOutsideTheInventoryAreNotCarried() {
        let source = Self.source([F.subject("a")], [B.entry("a", token: .ok, observedAt: Self.t0Ms),
                                                    B.entry("gone", token: .revoked, observedAt: Self.t0Ms)])
        #expect(source == .judged([UsageLoginEntry(subject: F.subject("a"), token: .ok)]))
    }

    @Test func unknownTokenSpellingIsNull() {
        var entry = B.entry("a", token: .ok, observedAt: Self.t0Ms)
        entry.1 = LoginFeedEntry(record: LoginCarryRecord(token: "maybe", revokedGeneration: nil, revokedByRemote: false,
                                                          readSuspensionUntil: nil, readFailingSince: nil,
                                                          remoteHeldUntil: nil, lastRemoteAttemptAt: nil,
                                                          configDir: F.directory("a")),
                                 configDir: F.directory("a"), observedAt: Self.t0Ms)
        #expect(Self.source([F.subject("a")], [entry]) == .judged([]))
    }

    // MARK: - 조립 실패 확정

    private func freshLedger() throws -> Data {
        try B.data([B.entry("a", token: .revoked, observedAt: Self.t0Ms - 10_000)])
    }

    private func clocks() -> LoginFeedTestClocks {
        LoginFeedTestClocks(wall: LoginTestClock(Self.t0))
    }

    @Test func confirmedAssemblyFailureNullsEveryAccount() async throws {
        let failures: [(String, LoginFeedHarness)] = [
            ("path", try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(),
                                          steps: [.failed(.keychainPathOutsideHome)], ledger: try freshLedger())),
            ("policy", try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), policy: nil,
                                            ledger: try freshLedger())),
            ("o7", try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), o7Fallback: true,
                                        ledger: try freshLedger())),
        ]
        for (label, harness) in failures {
            await harness.start()
            await harness.tick()
            #expect(harness.recorder.lastSource == .judged([]), "\(label)")
            #expect(harness.judge.batches.isEmpty, "\(label)")
        }
    }

    // MARK: - 던진 조립

    @Test func thrownAssemblyNullsUntilARetrySucceeds() async throws {
        // 기동 순간 old 는 190초, fresh 는 0초 된 판정이다.
        let ledger = try B.data([B.entry("old", token: .revoked, observedAt: Self.t0Ms - 190_000),
                                 B.entry("fresh", token: .revoked, observedAt: Self.t0Ms)])
        let harness = try LoginFeedHarness(trash: trash, names: ["old", "fresh"], clocks: clocks(),
                                           steps: [.throwing, .assembled], ledger: ledger)
        harness.judge.hold()
        await harness.start()
        // 첫 발행은 조립보다 앞이라 원장 그대로다.
        #expect(harness.lastTokens() == ["old": .revoked, "fresh": .revoked])
        #expect(harness.assembler.attemptCount == 1)

        await harness.tick()   // old 250초 — 던진 수명이라 null.
        #expect(harness.recorder.lastSource == .judged([]))
        await harness.loop.assemblySettled()
        #expect(harness.assembler.attemptCount == 2)

        await harness.tick()   // 회복 — 다시 나이 규칙: old 310초 null, fresh 120초 토큰.
        #expect(harness.lastTokens() == ["fresh": .revoked])
        harness.judge.release()
        await harness.drain()
    }

    // MARK: - 조립 전

    @Test func beforeAssemblyFreshEntriesAreCarried() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), steps: [.hang],
                                           ledger: try freshLedger())
        harness.loop.start()
        await harness.loop.settle()
        #expect(harness.lastTokens() == ["a": .revoked])
        await harness.tick()
        #expect(harness.lastTokens() == ["a": .revoked])
        #expect(harness.assembler.attemptCount == 1)
        harness.assembler.releaseHang()
        await harness.loop.assemblySettled()
    }

    // MARK: - 충돌 재기동

    @Test func restartCarriesA250SecondOldRevokedEntryOnTheFirstTick() async throws {
        let ledger = try B.data([B.entry("a", token: .revoked, observedAt: Self.t0Ms - 250_000)])
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks(), ledger: ledger)
        await harness.start()
        let first = try #require(harness.recorder.sources.first)
        #expect(first == .judged([UsageLoginEntry(subject: F.subject("a"), token: .revoked)]))
    }

    // MARK: - 두 경로의 동등

    @Test func loopPathAndLedgerReadPathProduceTheSameSource() async throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: nil)
        let spare = try fixture.account("spare", org: nil)
        let other = try fixture.account("other", org: nil)
        try fixture.writeInventory([("work", work), ("spare", spare), ("other", other)])
        let directory = fixture.environment.usageDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ledger = try B.data([
            B.entry("work", token: .revoked, observedAt: Self.t0Ms - 100_000, configDir: work),
            B.entry("spare", token: .loggedOut, observedAt: Self.t0Ms - 10_000, configDir: spare),
            B.entry("other", token: .ok, observedAt: Self.t0Ms - 400_000, configDir: other),
            B.entry("gone", token: .ok, observedAt: Self.t0Ms, configDir: work),
        ])

        let clocks = clocks()
        let harness = try LoginFeedHarness(trash: trash, names: [], clocks: clocks, steps: [.hang], ledger: ledger,
                                           directory: directory)
        harness.inventory.set(LoginFeed.subjects(fixture.publisher()))
        harness.loop.start()
        await harness.loop.settle()
        let loopSource = try #require(harness.recorder.lastSource)
        let readSource = LoginFeed.snapshot(environment: fixture.environment, now: clocks.wall.now())
        #expect(loopSource == readSource)
        #expect(readSource == .judged([
            UsageLoginEntry(subject: LoginSubject(id: "work", configDir: work), token: .revoked),
            UsageLoginEntry(subject: LoginSubject(id: "spare", configDir: spare), token: .loggedOut),
        ]))
        harness.assembler.releaseHang()
        await harness.loop.assemblySettled()
    }
}
