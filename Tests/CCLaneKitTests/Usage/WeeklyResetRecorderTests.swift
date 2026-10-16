import Testing
import Foundation
@testable import CCLaneKit

/// 주간 리셋 대조 행. 발행기가 덮어쓰기 전 usage.json 에서 리셋을 넘은 그룹을 찾아 행을 덧붙인다.
@Suite struct WeeklyResetRecorderTests {
    private let trash = FixtureTrash()

    /// 관측 로그 픽스처의 `org:5f3c` 주간 리셋.
    private static let reset: Double = 1_792_497_600
    private static let now = Date(timeIntervalSince1970: reset + 30)

    private func previous(_ fixture: UsageFixture, _ accounts: [String]) throws {
        try fixture.writeUsage(UsageFixture.usageDocument(writtenAt: Int64(Self.reset) - 30, accounts: accounts))
    }

    private func rows(_ fixture: UsageFixture) throws -> [String] {
        guard FileManager.default.fileExists(atPath: fixture.weeklyResetsFile.path) else { return [] }
        return try String(contentsOf: fixture.weeklyResetsFile, encoding: .utf8)
            .split(separator: "\n").map(String.init)
    }

    private static let single = UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.46", resetsAt: reset,
                                                         observedAt: reset - 60)

    @Test func resetPastPublishWritesOneRowAndNoDuplicate() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeRouteObserve(try UsageFixture.routeObserveContract())
        try previous(fixture, [Self.single])
        let report = try fixture.publisher().publishOnce(now: Self.now)
        #expect(report.sideWarnings.isEmpty)
        let expected = "{\"schema\":\"cc-lane-weekly-reset v1\",\"group\":\"org:5f3c\",\"reset_at\":1792497600,"
            + "\"detected_at\":1792497630,\"members\":[\"u1\"],\"leftover_bp\":5400,"
            + "\"leftover_observed_at\":1792497540,\"w7_bp\":1180,\"w7_at\":1792109400,\"w7_kind\":\"implement\"}"
        #expect(try rows(fixture) == [expected])

        // 다음 발행이 같은 직전 문서를 보아도 같은 (group, R) 행은 더 생기지 않는다.
        try previous(fixture, [Self.single])
        try fixture.publisher().publishOnce(now: Self.now.addingTimeInterval(60))
        #expect(try rows(fixture) == [expected])
    }

    /// 같은 리셋의 시각은 발행마다 1초 미만으로 흔들린다. 라우터 줄의 정수 `resets_at` 과도 맞고, 다음 발행의
    /// 흔들린 R 은 같은 리셋이라 행이 더 생기지 않으며, 처음 쓴 R 이 행 키로 남는다.
    @Test func jitteredResetMatchesRouterLineAndDoesNotDuplicate() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeRouteObserve(try UsageFixture.routeObserveContract())
        try fixture.writeUsage(UsageFixture.usageDocument(writtenAt: Int64(Self.reset) - 30, accounts: [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.46", resetsAt: Self.reset + 0.4,
                                      observedAt: Self.reset - 60),
        ]))
        try fixture.publisher().publishOnce(now: Self.now)
        try fixture.writeUsage(UsageFixture.usageDocument(writtenAt: Int64(Self.reset) - 30, accounts: [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.46", resetsAt: Self.reset - 0.7,
                                      observedAt: Self.reset - 60),
        ]))
        try fixture.publisher().publishOnce(now: Self.now.addingTimeInterval(60))
        let written = WeeklyResetRow.parse(try Data(contentsOf: fixture.weeklyResetsFile))
        #expect(written.count == 1)
        #expect(written.first?.resetAt == Self.reset + 0.4)
        #expect(written.first?.w7Bp == 1180)
        #expect(written.first?.w7At == 1_792_109_400)
    }

    /// 한 주 뒤의 리셋은 다른 리셋이다. 새 행이 붙고, 앞선 리셋의 라우터 줄은 그 행의 W7 이 되지 않는다.
    @Test func resetAWeekLaterIsANewRow() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeRouteObserve(try UsageFixture.routeObserveContract())
        try previous(fixture, [Self.single])
        try fixture.publisher().publishOnce(now: Self.now)
        let next = Self.reset + 604_800
        try fixture.writeUsage(UsageFixture.usageDocument(writtenAt: Int64(next) - 30, accounts: [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.3", resetsAt: next, observedAt: next - 60),
        ]))
        try fixture.publisher().publishOnce(now: Date(timeIntervalSince1970: next + 30))
        let written = WeeklyResetRow.parse(try Data(contentsOf: fixture.weeklyResetsFile))
        #expect(written.map(\.resetAt) == [Self.reset, next])
        #expect(written.last?.w7Bp == nil)
    }

    /// 같은 리셋의 경계는 두 발행 확인의 허용 오차(120초)다.
    @Test func sameResetUsesTheTwoPublishTolerance() {
        #expect(WeeklyResetRecorder.sameReset(Self.reset, Self.reset + 0.4))
        #expect(WeeklyResetRecorder.sameReset(Self.reset, Self.reset - 120))
        #expect(!WeeklyResetRecorder.sameReset(Self.reset, Self.reset + 121))
        #expect(!WeeklyResetRecorder.sameReset(Self.reset, Self.reset + 604_800))
    }

    @Test func resetNotYetPassedWritesNothing() throws {
        let fixture = try UsageFixture(trash: trash)
        try previous(fixture, [Self.single])
        try fixture.publisher().publishOnce(now: Date(timeIntervalSince1970: Self.reset - 1))
        #expect(try rows(fixture).isEmpty)
    }

    /// 같은 조직의 두 계정은 한 그룹이고, 그룹 창은 관측이 늦은 계정의 것이다.
    @Test func sameOrgAccountsFormOneGroup() throws {
        let fixture = try UsageFixture(trash: trash)
        try previous(fixture, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.46", resetsAt: Self.reset,
                                      observedAt: Self.reset - 600),
            UsageFixture.usageAccount("u2", orgHash: "5f3c", weekly: "0.9", resetsAt: Self.reset,
                                      observedAt: Self.reset - 60),
            UsageFixture.usageAccount("u3", orgHash: nil, weekly: "0.2", resetsAt: Self.reset + 86_400,
                                      observedAt: Self.reset - 60),
        ])
        try fixture.publisher().publishOnce(now: Self.now)
        let written = WeeklyResetRow.parse(try Data(contentsOf: fixture.weeklyResetsFile))
        #expect(written.count == 1)
        #expect(written.first?.group == "org:5f3c")
        #expect(written.first?.members == ["u1", "u2"])
        #expect(written.first?.leftoverBp == 1000)
        #expect(written.first?.leftoverObservedAt == Self.reset - 60)
    }

    /// W7 은 `at ≤ R − 6시간` 인 마지막 줄이다. 경계 위의 줄은 들고, 1초 뒤의 줄은 빠진다.
    @Test func w7IsTheLastLineAtOrBeforeSixHoursAhead() throws {
        let fixture = try UsageFixture(trash: trash)
        let boundary = Int64(Self.reset) - 21_600
        func line(_ at: Int64, _ w7: Int, kind: String) -> String {
            "{\"schema\":\"cc-cmds-route-observe v1\",\"at\":\(at),\"run_id\":\"r\",\"lineage\":\"I3\",\"event\":\"first\","
                + "\"kind\":\"\(kind)\",\"verdict\":\"WAIT\",\"basis\":null,\"op\":\"none\",\"account\":null,"
                + "\"group\":\"org:5f3c\",\"groups\":[{\"group\":\"org:5f3c\",\"w7_bp\":\(w7),\"u7_bp\":5600,"
                + "\"sigma7_bp\":0,\"resets_at\":1792497600}]}\n"
        }
        var log = try UsageFixture.routeObserveContract()
        log.append(Data(line(boundary, 1300, kind: "review").utf8))
        log.append(Data(line(boundary + 1, 1400, kind: "implement").utf8))
        log.append(Data("{\"schema\":\"cc-cmds-route-observe v1\",\"at\":\n".utf8))
        try fixture.writeRouteObserve(log)
        try previous(fixture, [Self.single])
        try fixture.publisher().publishOnce(now: Self.now)
        let row = try #require(WeeklyResetRow.parse(try Data(contentsOf: fixture.weeklyResetsFile)).first)
        #expect(row.w7Bp == 1300)
        #expect(row.w7At == boundary)
        #expect(row.w7Kind == "review")
    }

    /// 그 그룹 항목의 `u7_bp` 가 null 인 줄은 라우터가 W7 을 계산하지 않고 0 을 실은 것이다. 경계 안 가장 늦은
    /// 줄이어도 건너뛰고, 그 앞의 `u7_bp` 가 있는 줄을 고른다.
    @Test func w7SkipsALaterLineWithoutU7() throws {
        let fixture = try UsageFixture(trash: trash)
        let boundary = Int64(Self.reset) - 21_600
        var log = try UsageFixture.routeObserveContract()
        log.append(Data(("{\"schema\":\"cc-cmds-route-observe v1\",\"at\":\(boundary),\"run_id\":\"r\",\"lineage\":\"I3\","
            + "\"event\":\"first\",\"kind\":\"review\",\"verdict\":\"WAIT\",\"basis\":null,\"op\":\"none\","
            + "\"account\":null,\"group\":\"org:5f3c\",\"groups\":[{\"group\":\"org:5f3c\",\"w7_bp\":0,"
            + "\"u7_bp\":null,\"sigma7_bp\":0,\"resets_at\":1792497600}]}\n").utf8))
        try fixture.writeRouteObserve(log)
        try previous(fixture, [Self.single])
        try fixture.publisher().publishOnce(now: Self.now)
        let row = try #require(WeeklyResetRow.parse(try Data(contentsOf: fixture.weeklyResetsFile)).first)
        #expect(row.w7Bp == 1180)
        #expect(row.w7At == 1_792_109_400)
        #expect(row.w7Kind == "implement")
    }

    /// `u7_bp` 가 있는 줄의 0 은 라우터가 계산한 예측이라 그대로 고른다.
    @Test func w7KeepsAComputedZero() throws {
        let fixture = try UsageFixture(trash: trash)
        let boundary = Int64(Self.reset) - 21_600
        var log = try UsageFixture.routeObserveContract()
        log.append(Data(("{\"schema\":\"cc-cmds-route-observe v1\",\"at\":\(boundary),\"run_id\":\"r\",\"lineage\":\"I3\","
            + "\"event\":\"first\",\"kind\":\"review\",\"verdict\":\"WAIT\",\"basis\":null,\"op\":\"none\","
            + "\"account\":null,\"group\":\"org:5f3c\",\"groups\":[{\"group\":\"org:5f3c\",\"w7_bp\":0,"
            + "\"u7_bp\":9900,\"sigma7_bp\":0,\"resets_at\":1792497600}]}\n").utf8))
        try fixture.writeRouteObserve(log)
        try previous(fixture, [Self.single])
        try fixture.publisher().publishOnce(now: Self.now)
        let row = try #require(WeeklyResetRow.parse(try Data(contentsOf: fixture.weeklyResetsFile)).first)
        #expect(row.w7Bp == 0)
        #expect(row.w7At == boundary)
        #expect(row.w7Kind == "review")
    }

    /// 경계 안의 줄이 모두 `u7_bp` 가 null 이면 W7 은 없다.
    @Test func w7IsNullWhenNoLineHasU7() throws {
        let fixture = try UsageFixture(trash: trash)
        let boundary = Int64(Self.reset) - 21_600
        try fixture.writeRouteObserve(Data(("{\"schema\":\"cc-cmds-route-observe v1\",\"at\":\(boundary),\"run_id\":\"r\","
            + "\"lineage\":\"I3\",\"event\":\"first\",\"kind\":\"review\",\"verdict\":\"WAIT\",\"basis\":null,"
            + "\"op\":\"none\",\"account\":null,\"group\":\"org:5f3c\",\"groups\":[{\"group\":\"org:5f3c\","
            + "\"w7_bp\":0,\"u7_bp\":null,\"sigma7_bp\":0,\"resets_at\":1792497600}]}\n").utf8))
        try previous(fixture, [Self.single])
        try fixture.publisher().publishOnce(now: Self.now)
        let text = try #require(try rows(fixture).first)
        #expect(text.hasSuffix(",\"w7_bp\":null,\"w7_at\":null,\"w7_kind\":null}"))
    }

    @Test func missingObserveLogLeavesW7Null() throws {
        let fixture = try UsageFixture(trash: trash)
        try previous(fixture, [Self.single])
        try fixture.publisher().publishOnce(now: Self.now)
        let text = try #require(try rows(fixture).first)
        #expect(text.hasSuffix(",\"w7_bp\":null,\"w7_at\":null,\"w7_kind\":null}"))
    }

    @Test func unreadablePreviousDocumentWritesNoRow() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeUsage("{\"schema\": \"cc-lane-usage v1\", \"accounts\": [")
        let report = try fixture.publisher().publishOnce(now: Self.now)
        #expect(report.sideWarnings.isEmpty)
        #expect(try rows(fixture).isEmpty)
    }
}
