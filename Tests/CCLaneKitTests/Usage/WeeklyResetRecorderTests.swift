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

    /// 조직이 빈 행은 계정 단독 그룹이고, 같은 리셋의 다른 조직 그룹에 섞이지 않는다.
    @Test func accountWithoutAnOrgIsItsOwnGroup() throws {
        let fixture = try UsageFixture(trash: trash)
        try previous(fixture, [
            UsageFixture.usageAccount("cc", orgHash: nil, weekly: "0.9", resetsAt: Self.reset,
                                      observedAt: Self.reset - 60),
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.46", resetsAt: Self.reset,
                                      observedAt: Self.reset - 60),
        ])
        try fixture.publisher().publishOnce(now: Self.now)
        let written = WeeklyResetRow.parse(try Data(contentsOf: fixture.weeklyResetsFile))
        let byGroup = Dictionary(uniqueKeysWithValues: written.map { ($0.group, $0) })
        #expect(Set(byGroup.keys) == ["acct:cc", "org:5f3c"])
        #expect(byGroup["acct:cc"]?.members == ["cc"])
        #expect(byGroup["acct:cc"]?.leftoverBp == 1000)
        #expect(byGroup["org:5f3c"]?.members == ["u1"])
        #expect(byGroup["org:5f3c"]?.leftoverBp == 5400)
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

    // MARK: - 그룹별 리셋 기억

    private static let week: Double = 604_800

    /// 발행 시각 `at` 보다 1분 앞에 쓰인 직전 문서를 두고 그 시각에 발행한다.
    @discardableResult
    private func publish(_ fixture: UsageFixture, at: Double, _ accounts: [String]) throws -> UsagePublishReport {
        try fixture.writeUsage(UsageFixture.usageDocument(writtenAt: Int64(at) - 60, accounts: accounts))
        return try fixture.publisher().publishOnce(now: Date(timeIntervalSince1970: at))
    }

    private func written(_ fixture: UsageFixture) throws -> [WeeklyResetRow] {
        guard FileManager.default.fileExists(atPath: fixture.weeklyResetsFile.path) else { return [] }
        return WeeklyResetRow.parse(try Data(contentsOf: fixture.weeklyResetsFile))
    }

    /// 리셋 전에 창이 관측된 뒤 리셋 전후로 창이 null 이어도, 리셋을 처음 넘긴 발행이 리셋 전 마지막 관측으로
    /// 행을 쓴다. 다음 주 리셋이 관측돼도 행은 더 생기지 않는다.
    @Test func windowUnobservedAroundResetStillWritesOneRow() throws {
        let fixture = try UsageFixture(trash: trash)
        let r = Self.reset
        try publish(fixture, at: r - 3600, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.46", resetsAt: r, observedAt: r - 3660),
        ])
        #expect(try written(fixture).isEmpty)
        try publish(fixture, at: r - 1800, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: nil, resetsAt: r, observedAt: r),
        ])
        #expect(try written(fixture).isEmpty)
        try publish(fixture, at: r + 600, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: nil, resetsAt: r, observedAt: r),
        ])
        let rows = try written(fixture)
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.group == "org:5f3c")
        #expect(row.resetAt == r)
        #expect(row.members == ["u1"])
        #expect(row.leftoverBp == 5400)
        #expect(row.leftoverObservedAt == r - 3660)
        #expect(row.detectedAt == Int64(r) + 600)
        try publish(fixture, at: r + 1200, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.1", resetsAt: r + Self.week,
                                      observedAt: r + 1140),
        ])
        #expect(try written(fixture).count == 1)
    }

    /// 두 그룹의 리셋이 발행 공백 사이에 지나도, 공백 뒤 첫 발행이 공백 앞 관측으로 그룹마다 행을 하나씩 쓴다.
    @Test func resetsDuringAPublishGapWriteOneRowEach() throws {
        let fixture = try UsageFixture(trash: trash)
        let r1 = Self.reset
        let r2 = Self.reset + 3600
        try publish(fixture, at: r1 - 600, [
            UsageFixture.usageAccount("u1", orgHash: "aaaa", weekly: "0.5", resetsAt: r1, observedAt: r1 - 660),
            UsageFixture.usageAccount("u2", orgHash: "bbbb", weekly: "0.7", resetsAt: r2, observedAt: r1 - 660),
        ])
        #expect(try written(fixture).isEmpty)
        let after = r2 + 72_000
        try publish(fixture, at: after, [
            UsageFixture.usageAccount("u1", orgHash: "aaaa", weekly: nil, resetsAt: r1, observedAt: r1),
            UsageFixture.usageAccount("u2", orgHash: "bbbb", weekly: nil, resetsAt: r2, observedAt: r2),
        ])
        let rows = try written(fixture)
        #expect(rows.count == 2)
        #expect(rows.first { $0.group == "org:aaaa" }?.resetAt == r1)
        #expect(rows.first { $0.group == "org:bbbb" }?.resetAt == r2)
        try publish(fixture, at: after + 60, [
            UsageFixture.usageAccount("u1", orgHash: "aaaa", weekly: "0.1", resetsAt: r1 + Self.week,
                                      observedAt: after),
            UsageFixture.usageAccount("u2", orgHash: "bbbb", weekly: "0.1", resetsAt: r2 + Self.week,
                                      observedAt: after),
        ])
        #expect(try written(fixture).count == 2)
    }

    /// 계정이 리셋 시각에 다른 조직으로 관측돼도 원래 그룹의 기억이 남아 원래 그룹의 행을 쓴다. 옮겨 간 조직의
    /// 그룹은 아직 리셋 전이라 행이 없다.
    @Test func accountMovedToAnotherOrgStillWritesTheOriginalGroupRow() throws {
        let fixture = try UsageFixture(trash: trash)
        let r = Self.reset
        let later = Self.reset + 43_200
        try publish(fixture, at: r - 600, [
            UsageFixture.usageAccount("cc", orgHash: "d6be", weekly: "0.4", resetsAt: r, observedAt: r - 660),
            UsageFixture.usageAccount("u4", orgHash: "af73", weekly: "0.2", resetsAt: later, observedAt: r - 660),
        ])
        #expect(try written(fixture).isEmpty)
        try publish(fixture, at: r + 600, [
            UsageFixture.usageAccount("cc", orgHash: "af73", weekly: "0.3", resetsAt: later, observedAt: r + 540),
            UsageFixture.usageAccount("u4", orgHash: "af73", weekly: "0.3", resetsAt: later, observedAt: r + 540),
        ])
        let rows = try written(fixture)
        #expect(rows.count == 1)
        #expect(rows.first?.group == "org:d6be")
        #expect(rows.first?.resetAt == r)
        #expect(rows.first?.members == ["cc"])
        #expect(!rows.contains { $0.group == "org:af73" })
        try publish(fixture, at: r + 1200, [
            UsageFixture.usageAccount("cc", orgHash: "d6be", weekly: "0.1", resetsAt: r + Self.week,
                                      observedAt: r + 1140),
            UsageFixture.usageAccount("u4", orgHash: "af73", weekly: "0.3", resetsAt: later, observedAt: r + 1140),
        ])
        #expect(try written(fixture).count == 1)
    }

    /// 리셋 직후 트래커가 내는 자리값 리셋 시각을 관측한 발행도 진짜 리셋의 행을 먼저 쓴다. 자리값이 지나기 전에
    /// 진짜 다음 리셋이 관측되면 자리값의 행은 생기지 않는다.
    @Test func placeholderResetAfterTheResetKeepsTheRealRow() throws {
        let fixture = try UsageFixture(trash: trash)
        let r = Self.reset
        let placeholder = Self.reset + 5 * 86_400
        try publish(fixture, at: r - 600, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.46", resetsAt: r, observedAt: r - 660),
        ])
        try publish(fixture, at: r + 600, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0", resetsAt: placeholder,
                                      observedAt: r + 540),
        ])
        let rows = try written(fixture)
        #expect(rows.count == 1)
        #expect(rows.first?.resetAt == r)
        #expect(rows.first?.leftoverBp == 5400)
        try publish(fixture, at: r + 1200, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.01", resetsAt: r + Self.week,
                                      observedAt: r + 1140),
        ])
        let after = try written(fixture)
        #expect(after.count == 1)
        #expect(!after.contains { $0.resetAt == placeholder })
    }

    /// 기억된 리셋보다 2주 뒤의 리셋이 관측되면 그 사이의 리셋 하나가 관측 없이 지난 것이라 경고 한 줄을 싣는다.
    /// 한 주 뒤의 리셋은 정상이라 경고가 없다.
    @Test func resetSkippedWithoutObservationIsWarned() throws {
        let prefix = "주간 리셋을 관측하지 못하고 지난 그룹"
        let r0 = Self.reset
        let skipped = try UsageFixture(trash: trash)
        try publish(skipped, at: r0 - 600, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.46", resetsAt: r0, observedAt: r0 - 660),
        ])
        let late = r0 + Self.week + 3600
        let report = try publish(skipped, at: late, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.2", resetsAt: r0 + 2 * Self.week,
                                      observedAt: late - 60),
        ])
        let lines = report.sideWarnings.filter { $0.hasPrefix(prefix) }
        #expect(lines.count == 1)
        #expect(lines.first?.hasPrefix(prefix + " 1개") == true)
        #expect(lines.first?.contains(skipped.weeklyResetsFile.path) == true)

        let normal = try UsageFixture(trash: trash)
        try publish(normal, at: r0 - 600, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.46", resetsAt: r0, observedAt: r0 - 660),
        ])
        let next = try publish(normal, at: r0 + 3600, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.2", resetsAt: r0 + Self.week,
                                      observedAt: r0 + 3540),
        ])
        #expect(!next.sideWarnings.contains { $0.hasPrefix(prefix) })
    }

    /// 놓친 리셋을 세면 그 사건 한 줄이 놓친 리셋 기록에 남고 경고 줄도 그대로다. 기억을 R0 를 기억한 바이트로
    /// 되돌려 같은 놓침을 다시 세어도 줄은 하나다. 한 주 뒤 리셋만 관측한 그룹에서는 기록 파일이 생기지 않는다.
    @Test func skippedResetLeavesOneMissLine() throws {
        let prefix = "주간 리셋을 관측하지 못하고 지난 그룹"
        let r0 = Self.reset
        let skipped = try UsageFixture(trash: trash)
        try publish(skipped, at: r0 - 600, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.46", resetsAt: r0, observedAt: r0 - 660),
        ])
        let remembered = try Data(contentsOf: skipped.weeklyResetStateFile)
        let late = r0 + Self.week + 3600
        let next = r0 + 2 * Self.week
        let skippedDocument = [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.2", resetsAt: next, observedAt: late - 60),
        ]
        let report = try publish(skipped, at: late, skippedDocument)
        #expect(report.sideWarnings.filter { $0.hasPrefix(prefix + " 1개") }.count == 1)
        #expect(!report.sideWarnings.contains { $0.contains(skipped.weeklyResetMissesFile.path) })
        let expected = "{\"schema\":\"cc-lane-weekly-reset-miss v1\",\"group\":\"org:5f3c\",\"members\":[\"u1\"],"
            + "\"last_reset_at\":\(Int64(r0)),\"next_reset_at\":\(Int64(next)),\"detected_at\":\(Int64(late))}\n"
        #expect(try String(contentsOf: skipped.weeklyResetMissesFile, encoding: .utf8) == expected)
        let mode = try FileManager.default.attributesOfItem(atPath: skipped.weeklyResetMissesFile.path)[.posixPermissions]
            as? NSNumber
        #expect(mode?.intValue == 0o600)

        try skipped.writeWeeklyResetState(remembered)
        let again = try publish(skipped, at: late + 60, skippedDocument)
        #expect(again.sideWarnings.filter { $0.hasPrefix(prefix + " 1개") }.count == 1)
        #expect(try String(contentsOf: skipped.weeklyResetMissesFile, encoding: .utf8) == expected)

        let normal = try UsageFixture(trash: trash)
        try publish(normal, at: r0 - 600, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.46", resetsAt: r0, observedAt: r0 - 660),
        ])
        try publish(normal, at: r0 + 3600, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.2", resetsAt: r0 + Self.week,
                                      observedAt: r0 + 3540),
        ])
        #expect(!FileManager.default.fileExists(atPath: normal.weeklyResetMissesFile.path))
    }

    /// 기억 파일이 깨졌으면 경고 한 줄을 남기고 빈 기억에서 시작한다. 직전 문서의 리셋은 그대로 행이 되고, 기억
    /// 파일은 새로 쓰여 다시 읽힌다.
    @Test func corruptStateFileIsWarnedAndRewritten() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeWeeklyResetState(Data("not json\n".utf8))
        try previous(fixture, [Self.single])
        let report = try fixture.publisher().publishOnce(now: Self.now)
        #expect(try written(fixture).count == 1)
        #expect(report.sideWarnings.filter { $0.contains(fixture.weeklyResetStateFile.path) }.count == 1)
        guard case .present(let state, _) = WeeklyResetStateStore(file: fixture.weeklyResetStateFile).read() else {
            Issue.record("기억 파일이 다시 읽히지 않는다")
            return
        }
        #expect(state.groups.map(\.group) == ["org:5f3c"])
        let text = try String(contentsOf: fixture.weeklyResetStateFile, encoding: .utf8)
        #expect(text.contains("\"cc-lane-weekly-reset-state v1\""))
    }

    /// 리셋 시각이 보존 기한(42일)보다 오래된 항목은 행을 쓴 뒤 기억에서 지워진다.
    @Test func entriesOlderThanRetentionAreDropped() throws {
        let fixture = try UsageFixture(trash: trash)
        let r = Self.reset
        try publish(fixture, at: r - 600, [
            UsageFixture.usageAccount("u1", orgHash: "5f3c", weekly: "0.46", resetsAt: r, observedAt: r - 660),
        ])
        let expired = r + 42 * 86_400 + 1
        try publish(fixture, at: expired, [
            UsageFixture.usageAccount("u9", orgHash: "9999", weekly: "0.2", resetsAt: expired + 86_400,
                                      observedAt: expired - 60),
        ])
        let rows = try written(fixture)
        #expect(rows.count == 1)
        #expect(rows.first?.group == "org:5f3c")
        guard case .present(let state, _) = WeeklyResetStateStore(file: fixture.weeklyResetStateFile).read() else {
            Issue.record("기억 파일이 읽히지 않는다")
            return
        }
        #expect(!state.groups.contains { $0.group == "org:5f3c" })
        #expect(state.groups.map(\.group) == ["org:9999"])
    }
}
