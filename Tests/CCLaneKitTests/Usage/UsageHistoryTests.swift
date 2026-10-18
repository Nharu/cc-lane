import Testing
import Foundation
@testable import CCLaneKit

/// 사용량 이력. 발행기가 usage.json 잠금 안에서 계정마다 한 줄을 그날 UTC 날짜 파일에 덧붙인다. 그 계정이
/// 마지막으로 쓴 줄과 `at` 을 뺀 값이 같고 발행 주기 안이면 쓰지 않는다.
@Suite struct UsageHistoryTests {
    private let trash = FixtureTrash()

    /// `UsageFixture.now`(1800000000)의 UTC 날짜.
    private static let today = "2027-01-15.jsonl"

    private func standard() throws -> UsageFixture {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        let spare = try fixture.account("spare", org: nil)
        try fixture.writeInventory([("work", work), ("spare", spare)])
        try fixture.writeTracker("[\(UsageFixture.profile(org: UsageFixture.orgA))]")
        return fixture
    }

    private func names(_ fixture: UsageFixture) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: fixture.historyDirectory.path).sorted()
    }

    private func todaysLines(_ fixture: UsageFixture) throws -> [UsageHistoryLine] {
        UsageHistoryLine.parse(try Data(contentsOf: fixture.historyDirectory.appendingPathComponent(Self.today)))
    }

    private func at(_ offset: TimeInterval) -> Date { UsageFixture.now.addingTimeInterval(offset) }

    /// 창 없는 계정 하나의 문서. 발행기를 거치지 않고 시각과 `status` 를 고른다.
    private func document(at epoch: Int64, status: String? = nil) -> UsageDocument {
        let account = UsageAccount(id: "work", configDir: "/fixture/work", orgHash: nil, login: nil, status: status,
                                   fiveHour: nil, sevenDay: nil, resetPasses: nil)
        return UsageDocument(writtenAtEpoch: epoch, publishIntervalSeconds: 60, accounts: [account])
    }

    @Test func onePublishWritesOneLinePerAccountToTodaysFile() throws {
        let fixture = try standard()
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report.sideWarnings.isEmpty)
        #expect(try names(fixture) == [Self.today])
        let text = try String(contentsOf: fixture.historyDirectory.appendingPathComponent(Self.today), encoding: .utf8)
        #expect(text == """
            {"schema":"cc-lane-usage-history v1","at":1800000000,"account":"work","org_hash":"\(UsageFixture.orgAHash)",\
            "status":null,"five_hour":{"u":0.125,"resets_at":1800003600,"observed_at":1799999940},\
            "seven_day":{"u":0.45,"resets_at":1800086400,"observed_at":1799999940}}
            {"schema":"cc-lane-usage-history v1","at":1800000000,"account":"spare","org_hash":null,"status":null,\
            "five_hour":null,"seven_day":null}

            """)
        let attributes = try FileManager.default.attributesOfItem(
            atPath: fixture.historyDirectory.appendingPathComponent(Self.today).path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func secondPublishAppends() throws {
        let fixture = try standard()
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        try fixture.publisher().publishOnce(now: UsageFixture.now.addingTimeInterval(60))
        let lines = UsageHistoryLine.parse(try Data(contentsOf: fixture.historyDirectory.appendingPathComponent(Self.today)))
        #expect(lines.map(\.at) == [1_800_000_000, 1_800_000_000, 1_800_000_060, 1_800_000_060])
        #expect(lines.map(\.account) == ["work", "spare", "work", "spare"])
    }

    /// 한 틱의 틱 발행과 배치 완료 발행이 같은 초 또는 1초 뒤에 같은 값으로 와도 계정마다 한 줄이다.
    @Test func sameValueRepublishWithinTheIntervalIsSkipped() throws {
        let fixture = try standard()
        for offset: TimeInterval in [0, 0, 1] {
            try fixture.publisher().publishOnce(now: at(offset))
        }
        let lines = try todaysLines(fixture)
        #expect(lines.map(\.at) == [1_800_000_000, 1_800_000_000])
        #expect(lines.map(\.account) == ["work", "spare"])
    }

    /// 값이 바뀐 재발행은 남고, 판정은 계정마다 갈린다 — 값이 그대로인 계정은 한 줄이다.
    @Test func changedValueRepublishIsKeptPerAccount() throws {
        let fixture = try standard()
        try fixture.publisher().publishOnce(now: at(0))
        try fixture.writeTracker("[\(UsageFixture.profile(org: UsageFixture.orgA, weekly: "50"))]")
        try fixture.publisher().publishOnce(now: at(1))
        let lines = try todaysLines(fixture)
        #expect(lines.filter { $0.account == "work" }.map(\.at) == [1_800_000_000, 1_800_000_001])
        #expect(lines.filter { $0.account == "spare" }.map(\.at) == [1_800_000_000])
    }

    /// `status` 만 바뀐 재발행도 남는다. 발행기는 `status` 를 채우지 않으므로 문서를 직접 넘긴다.
    @Test func changedStatusRepublishIsKept() throws {
        let fixture = try UsageFixture(trash: trash)
        let history = UsageHistory(directory: fixture.historyDirectory)
        #expect(history.append(document: document(at: 1_800_000_000)).isEmpty)
        #expect(history.append(document: document(at: 1_800_000_001, status: "rate_limited")).isEmpty)
        #expect(try todaysLines(fixture).map(\.at) == [1_800_000_000, 1_800_000_001])
    }

    /// 건너뛴 줄은 창을 밀지 않는다 — 마지막으로 쓴 줄에서 59초는 건너뛰고 60초는 쓴다.
    @Test func nextTickWritesAgainAndSkippedLinesDoNotSlideTheWindow() throws {
        let fixture = try standard()
        for offset: TimeInterval in [0, 1, 59, 60] {
            try fixture.publisher().publishOnce(now: at(offset))
        }
        let lines = try todaysLines(fixture)
        for account in ["work", "spare"] {
            #expect(lines.filter { $0.account == account }.map(\.at) == [1_800_000_000, 1_800_000_060])
        }
    }

    /// 그날 파일이 없으면 전날 파일의 꼬리와 비교한다 — 날짜 경계를 넘은 1초 뒤의 같은 값은 쓰지 않는다.
    @Test func firstSecondOfNextDayComparesWithPreviousDaysTail() throws {
        let fixture = try UsageFixture(trash: trash)
        let today = UTCDay(epoch: 1_800_000_000)
        let history = UsageHistory(directory: fixture.historyDirectory)
        #expect(history.append(document: document(at: today.epoch - 1)).isEmpty)
        #expect(history.append(document: document(at: today.epoch)).isEmpty)
        #expect(try names(fixture) == [UTCDay(number: today.number - 1).fileName])
    }

    /// 벽시계가 되감겨 시각 차가 음수면 값이 같아도 쓴다.
    @Test func wallClockRewindStillWrites() throws {
        let fixture = try standard()
        try fixture.publisher().publishOnce(now: at(0))
        try fixture.publisher().publishOnce(now: at(-5))
        let lines = try todaysLines(fixture)
        for account in ["work", "spare"] {
            #expect(lines.filter { $0.account == account }.map(\.at) == [1_800_000_000, 1_799_999_995])
        }
    }

    /// 이력 디렉터리 자리를 같은 이름의 파일로 막아도 발행은 성공하고 usage.json 은 막지 않은 실행과 같다.
    @Test func blockedHistoryLeavesThePublishIntact() throws {
        let fixture = try standard()
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let unblocked = try fixture.usageBytes()
        try FileManager.default.removeItem(at: fixture.historyDirectory)
        try FileManager.default.removeItem(at: fixture.usageFile)
        try Data("block\n".utf8).write(to: fixture.historyDirectory)

        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(try fixture.usageBytes() == unblocked)
        #expect(report.accountCount == 2)
        #expect(report.sideWarnings.count == 1)
        #expect(report.sideWarnings.allSatisfy { $0.contains(fixture.historyDirectory.path) })
    }

    /// 날짜가 바뀐 첫 발행이 42일보다 오래된 날짜 파일을 지운다. 경계(42일)와 41일은 남는다.
    @Test func newDayPrunesFilesOlderThanRetention() throws {
        let fixture = try standard()
        let today = UTCDay(epoch: 1_800_000_000)
        for age: Int64 in [43, 42, 41] {
            try fixture.writeHistory(day: UTCDay(number: today.number - age), "{}\n")
        }
        try Data("keep\n".utf8).write(to: fixture.historyDirectory.appendingPathComponent("notes.txt"))
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(try names(fixture) == ["2026-12-04.jsonl", "2026-12-05.jsonl", Self.today, "notes.txt"])
    }

    /// 그날 파일이 이미 있으면 디렉터리를 읽지 않는다 — 오래된 파일도 다음 날짜 전환까지 남는다.
    @Test func sameDayPublishDoesNotPrune() throws {
        let fixture = try standard()
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let old = UTCDay(number: UTCDay(epoch: 1_800_000_000).number - 50)
        try fixture.writeHistory(day: old, "{}\n")
        try fixture.publisher().publishOnce(now: UsageFixture.now.addingTimeInterval(60))
        #expect(try names(fixture).contains(old.fileName))
    }

    /// 합이 크기 상한을 넘으면 가장 오래된 날짜 파일부터 지우고, 그날 파일은 남긴다.
    @Test func sizeLimitRemovesOldestFirst() throws {
        let fixture = try UsageFixture(trash: trash)
        let today = UTCDay(epoch: 1_800_000_000)
        let hundred = String(repeating: "x", count: 99) + "\n"
        for age: Int64 in [3, 2, 1, 0] {
            try fixture.writeHistory(day: UTCDay(number: today.number - age), hundred)
        }
        let history = UsageHistory(directory: fixture.historyDirectory, retentionDays: 42, sizeLimitBytes: 250)
        #expect(history.prune(today: today).isEmpty)
        #expect(try names(fixture) == [UTCDay(number: today.number - 1).fileName, today.fileName])
    }

    @Test func utcDayNamesRoundTrip() {
        #expect(UTCDay(epoch: 0).name == "1970-01-01")
        #expect(UTCDay(epoch: 1_800_000_000).name == "2027-01-15")
        #expect(UTCDay(epoch: 951_782_400).name == "2000-02-29")
        #expect(UTCDay(epoch: -1).name == "1969-12-31")
        #expect(UTCDay(fileName: "2000-02-29.jsonl")?.epoch == 951_782_400)
        #expect(UTCDay(fileName: "2001-02-29.jsonl") == nil)
        #expect(UTCDay(fileName: "2027-1-15.jsonl") == nil)
        #expect(UTCDay(fileName: "2027-01-15.json") == nil)
    }
}
