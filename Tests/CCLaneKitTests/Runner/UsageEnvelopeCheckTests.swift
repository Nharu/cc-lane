import Testing
import Foundation
@testable import CCLaneKit

/// `usage.json` 봉투 확인. 정상 봉투는 발행기가 실제로 쓴 파일이다.
@Suite struct UsageEnvelopeCheckTests {
    private let trash = FixtureTrash()
    private static let now = RunnerFixture.nowEpoch

    private func published() throws -> RunnerFixture {
        let fixture = try RunnerFixture(trash: trash)
        try fixture.publish(into: fixture.usage.environment)
        return fixture
    }

    private func check(_ fixture: RunnerFixture, interval: Int64 = 60, owner: uid_t? = nil, now: Int64 = now,
                       mode: UsageEnvelopeCheck.Mode = .register(notBefore: now)) -> [UsageEnvelopeCheck.Failure] {
        UsageEnvelopeCheck.check(file: fixture.usage.usageFile, expectedInterval: interval,
                                 ownerUid: owner ?? getuid(), now: now, mode: mode)
    }

    /// 사용량 파일 자리에 원시 JSON 을 0600 으로 쓴다.
    private func write(_ text: String, to fixture: RunnerFixture) throws {
        try StoreIO.ensureDirectory(at: fixture.usage.environment.usageDirectory)
        try StoreIO.writeAtomic(Data(text.utf8), to: fixture.usage.usageFile)
    }

    private func envelope(schema: String = "\"cc-lane-usage v1\"", written: String = "\(now)",
                          interval: String = "60", accounts: String = "[]") -> String {
        "{\"schema\": \(schema), \"written_at_epoch\": \(written), \"publish_interval_s\": \(interval), "
            + "\"accounts\": \(accounts)}"
    }

    @Test func publishedFilePassesAndReaderSeesItFresh() throws {
        let fixture = try published()
        #expect(check(fixture).isEmpty)
        #expect(check(fixture, mode: .status).isEmpty)
        let bytes = try #require(try fixture.usage.usageBytes())
        let snapshot = UsageSnapshotReader.decode(bytes, now: RunnerFixture.now)
        #expect(snapshot.fileFailure == nil)
    }

    @Test func symlinkFails() throws {
        let fixture = try published()
        let target = fixture.usage.usageFile.deletingLastPathComponent().appendingPathComponent("real.json")
        #expect(rename(fixture.usage.usageFile.path, target.path) == 0)
        #expect(symlink(target.path, fixture.usage.usageFile.path) == 0)
        #expect(check(fixture) == [.notRegularFile])
    }

    @Test func missingFileFails() throws {
        let fixture = try RunnerFixture(trash: trash)
        #expect(check(fixture) == [.missing(errno: ENOENT)])
    }

    @Test func mode644Fails() throws {
        let fixture = try published()
        #expect(chmod(fixture.usage.usageFile.path, 0o644) == 0)
        let failures = check(fixture)
        #expect(failures.count == 1)
        guard case .modeMismatch = failures.first else {
            Issue.record("모드 실패가 아님: \(failures)")
            return
        }
        #expect(!failures[0].isStale)
    }

    @Test func ownerMismatchFails() throws {
        let fixture = try published()
        let other = getuid() + 1
        #expect(check(fixture, owner: other) == [.ownerMismatch(actual: getuid(), expected: other)])
    }

    @Test func nonJSONAndNonObjectFail() throws {
        let fixture = try RunnerFixture(trash: trash)
        try write("not json", to: fixture)
        #expect(check(fixture) == [.notJSONObject])
        try write("[1, 2]", to: fixture)
        #expect(check(fixture) == [.notJSONObject])
    }

    @Test func schemaMismatchFails() throws {
        let fixture = try RunnerFixture(trash: trash)
        try write(envelope(schema: "\"cc-lane-usage v2\""), to: fixture)
        #expect(check(fixture) == [.schemaMismatch("cc-lane-usage v2")])
    }

    @Test func intervalMismatchFails() throws {
        let fixture = try published()
        #expect(check(fixture, interval: 120) == [.intervalMismatch(actual: 60, expected: 120)])
        try write(envelope(interval: "60.5"), to: fixture)
        #expect(check(fixture) == [.intervalMismatch(actual: nil, expected: 60)])
    }

    @Test func writtenBeforeRegistrationFails() throws {
        let fixture = try published()
        let failures = check(fixture, now: Self.now + 1, mode: .register(notBefore: Self.now + 1))
        #expect(failures == [.writtenBeforeRegistration(writtenAt: Self.now, notBefore: Self.now + 1)])
        #expect(failures.allSatisfy { $0.isStale })
    }

    @Test func futureTimestampFailsInBothModes() throws {
        let fixture = try published()
        let expected: [UsageEnvelopeCheck.Failure] = [.writtenInFuture(writtenAt: Self.now, now: Self.now - 1)]
        #expect(check(fixture, now: Self.now - 1, mode: .register(notBefore: Self.now - 1)) == expected)
        #expect(check(fixture, now: Self.now - 1, mode: .status) == expected)
        #expect(!expected[0].isStale)
    }

    @Test func registerFailsBeyondOneInterval() throws {
        let fixture = try published()
        #expect(check(fixture, now: Self.now + 60).isEmpty)
        #expect(check(fixture, now: Self.now + 61) == [.stale(age: 61, limit: 60)])
    }

    @Test func accountsNotArrayFails() throws {
        let fixture = try RunnerFixture(trash: trash)
        try write(envelope(accounts: "{}"), to: fixture)
        #expect(check(fixture) == [.accountsNotArray])
        try write(envelope(), to: fixture)
        #expect(check(fixture).isEmpty)
    }

    @Test func statusModeUsesThreeIntervals() throws {
        let fixture = try published()
        #expect(check(fixture, now: Self.now + 180, mode: .status).isEmpty)
        let failures = check(fixture, now: Self.now + 181, mode: .status)
        #expect(failures == [.stale(age: 181, limit: 180)])
        #expect(failures.allSatisfy { $0.isStale })
    }

    @Test func staleMultiplierMatchesTheAppReader() {
        #expect(UsageEnvelopeCheck.statusStaleMultiplier == 3)
        #expect(Double(UsageEnvelopeCheck.statusStaleMultiplier) == UsageSnapshotReader.staleMultiplier)
    }
}
