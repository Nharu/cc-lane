import Testing
import Foundation
@testable import CCLaneKit

/// 대조 명령 `usage w7-report` 와 `usage pass-trace` 의 코어. 시각은 UTC 로 보인다.
@Suite struct ObservationReportTests {
    private let trash = FixtureTrash()

    private static let utc = TimeZone(identifier: "UTC")!
    /// 2026-10-20 12:00 UTC.
    private static let reset: Int64 = 1_792_497_600

    private func core(_ fixture: UsageFixture, ccCmds: CCCmdsPresence = .present) -> ObservationReportCore {
        ObservationReportCore(environment: fixture.environment, timeZone: Self.utc, ccCmds: ccCmds)
    }

    private func sources(_ fixture: UsageFixture) -> [String] {
        [
            "원자료: 대조 행 \(fixture.weeklyResetsFile.path)",
            "원자료: 사용량 이력 \(fixture.historyDirectory.path)",
            "원자료: 라우터 관측 로그 \(fixture.routeObserveFile.path)",
            "원자료: 리셋권 기록 \(fixture.environment.resetPassFile.path)",
        ]
    }

    /// cc-cmds 가 없을 때의 원자료 줄. 라우터 관측 로그 줄만 빠지고 순서는 그대로다.
    private func absentSources(_ fixture: UsageFixture) -> [String] {
        [
            "원자료: 대조 행 \(fixture.weeklyResetsFile.path)",
            "원자료: 사용량 이력 \(fixture.historyDirectory.path)",
            "원자료: 리셋권 기록 \(fixture.environment.resetPassFile.path)",
        ]
    }

    // MARK: - w7-report

    private static func row(members: [String], leftover: Int64, observedAgo: Int64, w7: Int64?,
                            w7Ago: Int64 = 21_600, group: String = "org:5f3c") -> String {
        let w7Fields = w7.map { "\"w7_bp\":\($0),\"w7_at\":\(reset - w7Ago),\"w7_kind\":\"implement\"" }
            ?? "\"w7_bp\":null,\"w7_at\":null,\"w7_kind\":null"
        let list = members.map { "\"\($0)\"" }.joined(separator: ",")
        return "{\"schema\":\"cc-lane-weekly-reset v1\",\"group\":\"\(group)\",\"reset_at\":\(reset),"
            + "\"detected_at\":\(reset + 30),\"members\":[\(list)],\"leftover_bp\":\(leftover),"
            + "\"leftover_observed_at\":\(reset - observedAgo),\(w7Fields)}\n"
    }

    private func writeRows(_ fixture: UsageFixture, _ text: String) throws {
        try FileManager.default.createDirectory(at: fixture.weeklyResetsFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: fixture.weeklyResetsFile)
    }

    @Test func w7ReportJudgesEachRowAndSummarises() throws {
        let fixture = try UsageFixture(trash: trash)
        let text = Self.row(members: ["u1", "u2"], leftover: 5400, observedAgo: 60, w7: 1250)
            + Self.row(members: ["u3"], leftover: 1000, observedAgo: 1800, w7: 1250)
            + Self.row(members: ["u4"], leftover: 3000, observedAgo: 60, w7: nil)
            + Self.row(members: ["u5"], leftover: 3000, observedAgo: 1801, w7: 900)
            + Self.row(members: ["u6"], leftover: 3000, observedAgo: 60, w7: 0)
            + Self.row(members: ["u7"], leftover: 3000, observedAgo: 1801, w7: 0)
            + Self.row(members: ["u8"], leftover: 5400, observedAgo: 60, w7: 1250, w7Ago: 43_201)
            + Self.row(members: ["u9"], leftover: 5400, observedAgo: 60, w7: 1250, w7Ago: 43_200)
            + "broken\n"
        try writeRows(fixture, text)

        let report = core(fixture).w7Report()
        #expect(report.exitCode == 0)
        #expect(report.err.isEmpty)
        let burn = " · 6시간 소진 판정 제외(ρ7 기록 없음)"
        #expect(report.out == [
            "구성 계정 u1, u2 · 리셋 2026-10-20 12:00 · W7 12.50% (2026-10-20 06:00 산출) · "
                + "리셋 직전 잔여 54.00% (2026-10-20 11:59 관측) · W7 이상 예" + burn,
            "구성 계정 u3 · 리셋 2026-10-20 12:00 · W7 12.50% (2026-10-20 06:00 산출) · "
                + "리셋 직전 잔여 10.00% (2026-10-20 11:30 관측) · W7 이상 아니오" + burn,
            "구성 계정 u4 · 리셋 2026-10-20 12:00 · W7 기록 없음 · "
                + "리셋 직전 잔여 30.00% (2026-10-20 11:59 관측) · W7 이상 판정 제외(W7 기록 없음)" + burn,
            "구성 계정 u5 · 리셋 2026-10-20 12:00 · W7 9.00% (2026-10-20 06:00 산출) · "
                + "리셋 직전 잔여 30.00% (2026-10-20 11:29 관측) · W7 이상 판정 제외(관측 낡음)" + burn,
            "구성 계정 u6 · 리셋 2026-10-20 12:00 · W7 0.00% (2026-10-20 06:00 산출) · "
                + "리셋 직전 잔여 30.00% (2026-10-20 11:59 관측) · W7 이상 판정 제외(W7 0)" + burn,
            "구성 계정 u7 · 리셋 2026-10-20 12:00 · W7 0.00% (2026-10-20 06:00 산출) · "
                + "리셋 직전 잔여 30.00% (2026-10-20 11:29 관측) · W7 이상 판정 제외(W7 0)" + burn,
            "구성 계정 u8 · 리셋 2026-10-20 12:00 · W7 12.50% (2026-10-19 23:59 산출) · "
                + "리셋 직전 잔여 54.00% (2026-10-20 11:59 관측) · W7 이상 판정 제외(W7 낡음)" + burn,
            "구성 계정 u9 · 리셋 2026-10-20 12:00 · W7 12.50% (2026-10-20 00:00 산출) · "
                + "리셋 직전 잔여 54.00% (2026-10-20 11:59 관측) · W7 이상 예" + burn,
            "판정 가능한 3번 중 2번이 W7 이상 (W7 기록 없음 1, W7 0 2, W7 낡음 1, 관측 낡음 1)",
            "6시간 소진 판정 가능한 0번 중 0번이 ρ7 이하 (ρ7 기록 없음 8, 5시간 한도 없음 0, 대조 구간 없음 0)",
        ] + sources(fixture))
        #expect(!report.out.joined().contains("5f3c"))
    }

    @Test func w7ReportWithoutRowsSaysNoRecord() throws {
        let fixture = try UsageFixture(trash: trash)
        let report = core(fixture).w7Report()
        #expect(report.exitCode == 0)
        #expect(report.out == ["기록 없음"] + sources(fixture))
    }

    /// W7 기록 없는 대조 행 하나. 리셋 시각을 정해 쓴다.
    private static func row(resetAt: Int64, members: [String], group: String) -> String {
        let list = members.map { "\"\($0)\"" }.joined(separator: ",")
        return "{\"schema\":\"cc-lane-weekly-reset v1\",\"group\":\"\(group)\",\"reset_at\":\(resetAt),"
            + "\"detected_at\":\(resetAt + 30),\"members\":[\(list)],\"leftover_bp\":3000,"
            + "\"leftover_observed_at\":\(resetAt - 60),\"w7_bp\":null,\"w7_at\":null,\"w7_kind\":null}\n"
    }

    /// 한 그룹의 이웃한 두 행이 두 주 떨어져 있으면 그 사이에 주차 빈칸 한 줄과 요약 한 줄이 나온다.
    /// 한 주 간격인 그룹에는 빈칸 줄이 없다.
    @Test func w7ReportShowsAWeeklyGap() throws {
        let fixture = try UsageFixture(trash: trash)
        let week: Int64 = 604_800
        try writeRows(fixture, Self.row(resetAt: Self.reset, members: ["u1"], group: "org:aaaa")
            + Self.row(resetAt: Self.reset, members: ["u3"], group: "org:bbbb")
            + Self.row(resetAt: Self.reset + week, members: ["u3"], group: "org:bbbb")
            + Self.row(resetAt: Self.reset + 2 * week, members: ["u1", "u2"], group: "org:aaaa"))
        let report = core(fixture).w7Report()
        #expect(report.exitCode == 0)
        #expect(report.err.isEmpty)
        let gap = "주차 빈칸 · 구성 계정 u1, u2 · 리셋 2026-10-20 12:00 ~ 2026-11-03 12:00 사이 대조 행 없음"
        let summary = "주차 빈칸 1곳 — 놓친 리셋 기록 \(fixture.weeklyResetMissesFile.path), "
            + "이력이 남아 있으면 cc-lane usage backfill-resets 로 보충한다"
        let out = report.out
        #expect(out.filter { $0.hasPrefix("주차 빈칸 · ") } == [gap])
        let gapIndex = try #require(out.firstIndex(of: gap))
        let lastRow = try #require(out.lastIndex { $0.hasPrefix("구성 계정 ") })
        let judged = try #require(out.firstIndex { $0.hasPrefix("판정 가능한 ") })
        #expect(out.filter { $0.hasPrefix("구성 계정 ") }.count == 4)
        #expect(lastRow < gapIndex && gapIndex < judged)
        let summaryIndex = try #require(out.firstIndex(of: summary))
        let burnSummary = try #require(out.firstIndex { $0.hasPrefix("6시간 소진 판정 가능한 ") })
        #expect(summaryIndex == burnSummary + 1)
        #expect(Array(out.suffix(from: summaryIndex + 1)) == sources(fixture))
        #expect(!out.contains { $0.contains("u3") && $0.hasPrefix("주차 빈칸") })
    }

    /// cc-cmds 가 없으면 행 줄은 구성 계정·리셋·리셋 직전 잔여만 싣고, W7·6시간 소진 토막과 두 요약 줄이 없다.
    /// 관측 로그가 있어도 읽지 않는다. 주차 빈칸 줄과 그 요약은 그대로다.
    @Test func w7ReportWithoutCcCmdsShowsOnlyLaneObservations() throws {
        let fixture = try UsageFixture(trash: trash)
        let week: Int64 = 604_800
        try writeRows(fixture, Self.row(members: ["u1"], leftover: 5400, observedAgo: 60, w7: 1250, group: "org:aaaa")
            + Self.row(resetAt: Self.reset + 2 * week, members: ["u1", "u2"], group: "org:aaaa"))
        try fixture.writeRouteObserve(Data((Self.burn(Self.week, u: 1000, rho: Self.rho, group: "org:aaaa")
            + Self.burn(Self.week + 21_600, u: 1500, group: "org:aaaa")).utf8))
        let report = core(fixture, ccCmds: .absent).w7Report()
        #expect(report.exitCode == 0)
        #expect(report.err.isEmpty)
        #expect(report.out == [
            "구성 계정 u1 · 리셋 2026-10-20 12:00 · 리셋 직전 잔여 54.00% (2026-10-20 11:59 관측)",
            "구성 계정 u1, u2 · 리셋 2026-11-03 12:00 · 리셋 직전 잔여 30.00% (2026-11-03 11:59 관측)",
            "주차 빈칸 · 구성 계정 u1, u2 · 리셋 2026-10-20 12:00 ~ 2026-11-03 12:00 사이 대조 행 없음",
            "주차 빈칸 1곳 — 놓친 리셋 기록 \(fixture.weeklyResetMissesFile.path), "
                + "이력이 남아 있으면 cc-lane usage backfill-resets 로 보충한다",
        ] + absentSources(fixture))
        #expect(!report.out.contains { $0.contains("W7") || $0.contains("6시간 소진") })
    }

    /// 관측 로그를 읽지 못하는 자리여도 cc-cmds 가 없으면 「판정 불가」 줄이 나오지 않는다.
    @Test func w7ReportWithoutCcCmdsIgnoresAnUnreadableObserveLog() throws {
        let fixture = try UsageFixture(trash: trash)
        try writeRows(fixture, Self.row(members: ["u1"], leftover: 5400, observedAgo: 60, w7: 1250))
        try FileManager.default.createDirectory(at: fixture.routeObserveFile, withIntermediateDirectories: true)
        let report = core(fixture, ccCmds: .absent).w7Report()
        #expect(report.exitCode == 0)
        #expect(report.out == ["구성 계정 u1 · 리셋 2026-10-20 12:00 · 리셋 직전 잔여 54.00% (2026-10-20 11:59 관측)"]
                + absentSources(fixture))
    }

    @Test func w7ReportWithoutRowsOrCcCmdsSaysNoRecord() throws {
        let fixture = try UsageFixture(trash: trash)
        let report = core(fixture, ccCmds: .absent).w7Report()
        #expect(report.exitCode == 0)
        #expect(report.out == ["기록 없음"] + absentSources(fixture))
    }

    /// 대조 행 판독 거부는 cc-cmds 판정과 무관하다.
    @Test func unreadableRowsAreRefusedAlikeWithoutCcCmds() throws {
        let fixture = try UsageFixture(trash: trash)
        try FileManager.default.createDirectory(at: fixture.weeklyResetsFile, withIntermediateDirectories: true)
        let present = core(fixture).w7Report()
        let absent = core(fixture, ccCmds: .absent).w7Report()
        #expect(present.exitCode == 1)
        #expect(absent.exitCode == present.exitCode)
        #expect(absent.err == present.err)
    }

    // MARK: - w7-report 의 6시간 소진 판정

    /// 리셋 한 주 전. 관측 줄은 이 시각부터 쓴다.
    private static let week: Int64 = reset - 604_800
    /// 하루 ρ7 4000 bp 를 6시간에 적용한 허용량은 1000 bp 다.
    private static let rho: Int64 = 4000

    /// 그룹 항목 하나를 지닌 관측 줄. `rho` 가 `nil` 이면 `rho7_bp_d` 키를, `m7` 이 `nil` 이면 `m7` 키를(값은 JSON
    /// 그대로 싣는다), `state` 가 `nil` 이면 `five_hour_state` 키를 싣지 않는다.
    private static func burn(_ at: Int64, u: Int64?, rho: Int64? = nil, m7: String? = nil, state: String? = nil,
                             group: String = "org:5f3c", resetsAt: Int64 = reset) -> String {
        let rhoField = rho.map { ",\"rho7_bp_d\":\($0)" } ?? ""
        let m7Field = m7.map { ",\"m7\":\($0)" } ?? ""
        let stateField = state.map { ",\"five_hour_state\":\"\($0)\"" } ?? ""
        return "{\"schema\":\"cc-cmds-route-observe v1\",\"at\":\(at),\"run_id\":\"r\",\"lineage\":\"I1\","
            + "\"event\":\"first\",\"kind\":\"implement\",\"verdict\":\"WAIT\",\"basis\":null,\"op\":\"none\","
            + "\"account\":null,\"group\":\"\(group)\",\"groups\":[{\"group\":\"\(group)\",\"w7_bp\":0,"
            + "\"u7_bp\":\(u.map { "\($0)" } ?? "null"),\"sigma7_bp\":0,\"resets_at\":\(resetsAt)"
            + "\(rhoField)\(m7Field)\(stateField)}]}\n"
    }

    /// `m7` 값의 JSON. 비용비 k 는 기본 0.1 이다.
    private static func m7(k: Int64 = 100_000, u5: Int64?, t5: Int64?, p5: Int64 = 0) -> String {
        "{\"k_ppm\":\(k),\"u5_bp\":\(u5.map { "\($0)" } ?? "null"),\"t5_s\":\(t5.map { "\($0)" } ?? "null"),"
            + "\"p5\":\(p5)}"
    }

    private static func judge(_ lines: String...) -> RouteBurnJudgment {
        RouteObserveLog.burnJudgment(RouteObserveLog.parse(Data(lines.joined().utf8)), group: "org:5f3c",
                                     resetAt: Double(reset))
    }

    /// 행 하나와 관측 로그로 리포트를 낸다.
    private func burnReport(_ observe: String) throws -> ObservationReport {
        let fixture = try UsageFixture(trash: trash)
        try writeRows(fixture, Self.row(members: ["u1"], leftover: 5400, observedAgo: 60, w7: 1250))
        try fixture.writeRouteObserve(Data(observe.utf8))
        let report = core(fixture).w7Report()
        #expect(report.exitCode == 0)
        return report
    }

    private static let rowHead = "구성 계정 u1 · 리셋 2026-10-20 12:00 · W7 12.50% (2026-10-20 06:00 산출) · "
        + "리셋 직전 잔여 54.00% (2026-10-20 11:59 관측) · W7 이상 예 · "

    @Test func burnWithinAllowanceSaysYes() throws {
        let report = try burnReport(Self.burn(Self.week, u: 1000, rho: Self.rho)
            + Self.burn(Self.week + 21_600, u: 1500))
        #expect(Array(report.out.prefix(3)) == [
            Self.rowHead + "6시간 소진 ρ7 이하 예 (구간 1 · 초과 0 · 최대 소진비 0.40)",
            "판정 가능한 1번 중 1번이 W7 이상 (W7 기록 없음 0, W7 0 0, W7 낡음 0, 관측 낡음 0)",
            "6시간 소진 판정 가능한 1번 중 1번이 ρ7 이하 (ρ7 기록 없음 0, 5시간 한도 없음 0, 대조 구간 없음 0)",
        ])
    }

    @Test func burnOverAllowanceSaysNo() throws {
        let report = try burnReport(Self.burn(Self.week, u: 1000, rho: Self.rho)
            + Self.burn(Self.week + 21_600, u: 2200))
        #expect(report.out.first == Self.rowHead + "6시간 소진 ρ7 이하 아니오 (구간 1 · 초과 1 · 최대 소진비 1.10)")
        #expect(report.out.dropFirst(2).first
                == "6시간 소진 판정 가능한 1번 중 0번이 ρ7 이하 (ρ7 기록 없음 0, 5시간 한도 없음 0, 대조 구간 없음 0)")
    }

    /// 6시간 간격 줄 n+1 개로 구간 n 개를 만들고, 마지막 구간만 초과시킨다.
    private static func steps(_ count: Int) -> String {
        (0...count).map { k in
            Self.burn(Self.week + Int64(k) * 21_600, u: k == count ? 2200 : 1000, rho: Self.rho)
        }.joined()
    }

    @Test func overRatioAtTenPercentStillSaysYes() throws {
        let ten = try burnReport(Self.steps(10))
        #expect(ten.out.first == Self.rowHead + "6시간 소진 ρ7 이하 예 (구간 10 · 초과 1 · 최대 소진비 1.10)")
        let nine = try burnReport(Self.steps(9))
        #expect(nine.out.first == Self.rowHead + "6시간 소진 ρ7 이하 아니오 (구간 9 · 초과 1 · 최대 소진비 1.10)")
    }

    @Test func linesWithoutPositiveRho7HaveNoRecord() {
        #expect(Self.judge(Self.burn(Self.week, u: 1000), Self.burn(Self.week + 21_600, u: 2200)) == .noRho7)
        #expect(Self.judge(Self.burn(Self.week, u: 1000, rho: 0), Self.burn(Self.week + 21_600, u: 2200, rho: 0))
                == .noRho7)
    }

    /// 9800 − u_i 가 허용량 이하이면 9900 까지 올라도 넘을 수 없어 판정 가능에서 빠진다.
    @Test func windowsThatCannotExceedAreNotTestable() {
        #expect(Self.judge(Self.burn(Self.week, u: 9000, rho: Self.rho), Self.burn(Self.week + 21_600, u: 9900))
                == .noWindow)
        #expect(Self.judge(Self.burn(Self.week, u: 8800, rho: Self.rho), Self.burn(Self.week + 21_600, u: 9900))
                == .noWindow)
        #expect(Self.judge(Self.burn(Self.week, u: 8700, rho: Self.rho), Self.burn(Self.week + 21_600, u: 9900))
                == .judged(windows: 1, over: 1, maxRatioCenti: 110))
    }

    @Test func dropWithinWindowExcludesIt() {
        let start = Self.burn(Self.week, u: 3000, rho: Self.rho)
        let end = Self.burn(Self.week + 21_600, u: 3000)
        #expect(Self.judge(start, Self.burn(Self.week + 10_000, u: 2500), end) == .noWindow)
        #expect(Self.judge(start, Self.burn(Self.week + 10_000, u: 2501), end)
                == .judged(windows: 1, over: 0, maxRatioCenti: -10))
        #expect(Self.judge(start, Self.burn(Self.week + 5000, u: 2700), Self.burn(Self.week + 10_000, u: 2400), end)
                == .noWindow)
        // 하락은 그때까지의 최댓값에서 잰다: 올랐다가 500 낮아진 끝 줄도 빠진다.
        #expect(Self.judge(start, Self.burn(Self.week + 10_000, u: 3600), Self.burn(Self.week + 21_600, u: 3100))
                == .noWindow)
    }

    @Test func otherResetLaterLinesAndOtherGroupsAreNotCounted() {
        let judged = Self.judge(
            Self.burn(Self.week, u: 1000, rho: Self.rho),
            Self.burn(Self.week + 5000, u: 5000, resetsAt: Self.reset + 604_800),
            Self.burn(Self.week + 6000, u: 5000, group: "org:9e1d"),
            Self.burn(Self.week + 21_600, u: 1500, rho: Self.rho),
            Self.burn(Self.reset, u: 9000),
            Self.burn(Self.reset + 100, u: 9000))
        #expect(judged == .judged(windows: 1, over: 0, maxRatioCenti: 40))
    }

    @Test func endLineIsTheFirstAtLeastSixHoursLater() {
        #expect(Self.judge(Self.burn(Self.week, u: 1000, rho: Self.rho), Self.burn(Self.week + 21_599, u: 1000),
                           Self.burn(Self.week + 21_600, u: 2200), Self.burn(Self.week + 30_000, u: 1100))
                == .judged(windows: 1, over: 1, maxRatioCenti: 110))
        #expect(Self.judge(Self.burn(Self.week, u: 1000, rho: Self.rho), Self.burn(Self.week + 21_599, u: 2200))
                == .noWindow)
    }

    /// 같은 `at` 의 두 줄은 파일 순서를 지키고, 파일 순서가 시각 순이 아니어도 시각 순으로 놓인다.
    @Test func sameTimeLinesKeepFileOrder() {
        #expect(Self.judge(Self.burn(Self.week + 21_600, u: 2200), Self.burn(Self.week, u: 1000, rho: Self.rho),
                           Self.burn(Self.week + 21_600, u: 1500))
                == .judged(windows: 1, over: 1, maxRatioCenti: 110))
        #expect(Self.judge(Self.burn(Self.week + 21_600, u: 1500), Self.burn(Self.week, u: 1000, rho: Self.rho),
                           Self.burn(Self.week + 21_600, u: 2200))
                == .judged(windows: 1, over: 0, maxRatioCenti: 40))
    }

    /// `u7_bp` 가 null 인 줄은 빠져 그 앞뒤 줄이 이웃이 되고, 허용량은 실제 길이로 셈한다.
    @Test func nullUsageLineIsSkipped() {
        // 30000초의 허용량은 4000 × 30000 / 86400 ≈ 1388.9 bp, 소진비는 400 / 1388.9 ≈ 0.288 이다.
        #expect(Self.judge(Self.burn(Self.week, u: 1000, rho: Self.rho), Self.burn(Self.week + 21_600, u: nil),
                           Self.burn(Self.week + 30_000, u: 1500))
                == .judged(windows: 1, over: 0, maxRatioCenti: 29))
    }

    @Test func excessEqualToAllowanceIsNotOver() {
        #expect(Self.judge(Self.burn(Self.week, u: 1000, rho: Self.rho), Self.burn(Self.week + 21_600, u: 2100))
                == .judged(windows: 1, over: 0, maxRatioCenti: 100))
        #expect(Self.judge(Self.burn(Self.week, u: 1000, rho: Self.rho), Self.burn(Self.week + 21_600, u: 2101))
                == .judged(windows: 1, over: 1, maxRatioCenti: 101))
    }

    @Test func maxRatioRoundsTowardPositiveInfinity() throws {
        let negative = try burnReport(Self.burn(Self.week, u: 2000, rho: Self.rho)
            + Self.burn(Self.week + 21_600, u: 1800))
        #expect(negative.out.first == Self.rowHead + "6시간 소진 ρ7 이하 예 (구간 1 · 초과 0 · 최대 소진비 -0.30)")
        let above = try burnReport(Self.burn(Self.week, u: 1000, rho: Self.rho)
            + Self.burn(Self.week + 21_600, u: 2104))
        #expect(above.out.first == Self.rowHead + "6시간 소진 ρ7 이하 아니오 (구간 1 · 초과 1 · 최대 소진비 1.01)")
        let nearZero = try burnReport(Self.burn(Self.week, u: 1000, rho: Self.rho)
            + Self.burn(Self.week + 21_600, u: 1096))
        #expect(nearZero.out.first == Self.rowHead + "6시간 소진 ρ7 이하 예 (구간 1 · 초과 0 · 최대 소진비 0.00)")
    }

    @Test func unreadableObserveLogIsReportedNotRefused() throws {
        let fixture = try UsageFixture(trash: trash)
        try writeRows(fixture, Self.row(members: ["u1"], leftover: 5400, observedAgo: 60, w7: 1250)
            + Self.row(members: ["u2"], leftover: 5400, observedAgo: 60, w7: nil))
        try FileManager.default.createDirectory(at: fixture.routeObserveFile, withIntermediateDirectories: true)
        let report = core(fixture).w7Report()
        #expect(report.exitCode == 0)
        #expect(report.err.isEmpty)
        #expect(Array(report.out.prefix(4)) == [
            Self.rowHead + "6시간 소진 판정 제외(관측 로그 판독 불가)",
            "구성 계정 u2 · 리셋 2026-10-20 12:00 · W7 기록 없음 · 리셋 직전 잔여 54.00% (2026-10-20 11:59 관측) · "
                + "W7 이상 판정 제외(W7 기록 없음) · 6시간 소진 판정 제외(관측 로그 판독 불가)",
            "판정 가능한 1번 중 1번이 W7 이상 (W7 기록 없음 1, W7 0 0, W7 낡음 0, 관측 낡음 0)",
            "6시간 소진 판정 불가 — 관측 로그를 읽지 못했다(\(fixture.routeObserveFile.path))",
        ])
    }

    @Test func burnSummaryCountsEachOutcome() throws {
        let fixture = try UsageFixture(trash: trash)
        try writeRows(fixture, Self.row(members: ["u1"], leftover: 5400, observedAgo: 60, w7: 1250)
            + Self.row(members: ["u2"], leftover: 5400, observedAgo: 60, w7: 1250, group: "org:1a2b")
            + Self.row(members: ["u3"], leftover: 5400, observedAgo: 60, w7: 1250, group: "org:3c4d")
            + Self.row(members: ["u4"], leftover: 5400, observedAgo: 60, w7: 1250, group: "org:5e6f")
            + Self.row(members: ["u5"], leftover: 5400, observedAgo: 60, w7: 1250, group: "org:7a8b"))
        try fixture.writeRouteObserve(Data((
            Self.burn(Self.week, u: 1000, rho: Self.rho) + Self.burn(Self.week + 21_600, u: 1500)
            + Self.burn(Self.week, u: 1000, rho: Self.rho, group: "org:1a2b")
            + Self.burn(Self.week + 21_600, u: 2200, group: "org:1a2b")
            + Self.burn(Self.week, u: 1000, group: "org:3c4d")
            + Self.burn(Self.week + 21_600, u: 2200, group: "org:3c4d")
            + Self.burn(Self.week, u: 1000, rho: Self.rho, group: "org:5e6f")
            + Self.burn(Self.week + 600, u: 2200, group: "org:5e6f")
            + Self.unlimited(Self.week, u: 1000, group: "org:7a8b")
            + Self.unlimited(Self.week + 21_600, u: 2200, group: "org:7a8b")).utf8))
        let report = core(fixture).w7Report()
        #expect(report.exitCode == 0)
        #expect(report.out.map { $0.components(separatedBy: "W7 이상 예 · ").last ?? "" }.prefix(5) == [
            "6시간 소진 ρ7 이하 예 (구간 1 · 초과 0 · 최대 소진비 0.40)",
            "6시간 소진 ρ7 이하 아니오 (구간 1 · 초과 1 · 최대 소진비 1.10)",
            "6시간 소진 판정 제외(ρ7 기록 없음)",
            "6시간 소진 판정 제외(대조 구간 없음)",
            "6시간 소진 판정 제외(5시간 한도 없음)",
        ])
        #expect(report.out.dropFirst(6).first
                == "6시간 소진 판정 가능한 2번 중 1번이 ρ7 이하 (ρ7 기록 없음 1, 5시간 한도 없음 1, 대조 구간 없음 1)")
    }

    @Test func unboundedRowSaysNoFiveHourLimit() throws {
        let report = try burnReport(Self.unlimited(Self.week, u: 1000) + Self.unlimited(Self.week + 21_600, u: 2200))
        #expect(Array(report.out.prefix(3)) == [
            Self.rowHead + "6시간 소진 판정 제외(5시간 한도 없음)",
            "판정 가능한 1번 중 1번이 W7 이상 (W7 기록 없음 0, W7 0 0, W7 낡음 0, 관측 낡음 0)",
            "6시간 소진 판정 가능한 0번 중 0번이 ρ7 이하 (ρ7 기록 없음 0, 5시간 한도 없음 1, 대조 구간 없음 0)",
        ])
    }

    // MARK: - 창 경계 판정

    /// 라우터가 5시간 한도 없음 그룹에 싣는 모양의 관측 줄: `rho7_bp_d`·`m7` 이 null 이다.
    private static func unlimited(_ at: Int64, u: Int64, group: String = "org:5f3c") -> String {
        "{\"schema\":\"cc-cmds-route-observe v1\",\"at\":\(at),\"run_id\":\"r\",\"lineage\":\"I1\","
            + "\"event\":\"first\",\"kind\":\"implement\",\"verdict\":\"WAIT\",\"basis\":null,\"op\":\"none\","
            + "\"account\":null,\"group\":\"\(group)\",\"groups\":[{\"group\":\"\(group)\",\"w7_bp\":0,"
            + "\"u7_bp\":\(u),\"sigma7_bp\":0,\"resets_at\":\(reset),\"rho7_bp_d\":null,\"m7\":null,"
            + "\"five_hour_state\":\"unlimited\"}]}\n"
    }

    /// 6시간 구간 하나: 시작 줄은 `m7` 을 싣고, 끝 줄은 사용률만 싣는다.
    private static func window(_ m7: String, from: Int64, to: Int64, state: String = "known") -> RouteBurnJudgment {
        judge(burn(week, u: from, rho: 6400, m7: m7, state: state), burn(week + 21_600, u: to))
    }

    /// 창 상태를 모르면 X5 = 10000 × (1 + ceil(21600/18000)) = 30000 이고 k 0.1 의 허용량은 3000 bp 다.
    @Test func unknownWindowCountsTheCurrentWindowAndTwoMore() {
        let m7 = Self.m7(u5: nil, t5: nil)
        #expect(Self.window(m7, from: 1000, to: 4100, state: "unknown")
                == .judged(windows: 1, over: 0, maxRatioCenti: 100))
        #expect(Self.window(m7, from: 1000, to: 4101, state: "unknown")
                == .judged(windows: 1, over: 1, maxRatioCenti: 101))
        // u5 와 t5 가운데 하나만 알아도 모르는 경우다.
        #expect(Self.window(Self.m7(u5: 2500, t5: nil), from: 1000, to: 4101)
                == .judged(windows: 1, over: 1, maxRatioCenti: 101))
    }

    /// 지금 쓰는 창이 없으면 X5 = 10000 × ceil(21600/18000) = 20000 이고 허용량은 2000 bp 다.
    @Test func noCurrentWindowCountsNewWindowsOnly() {
        #expect(Self.window(Self.m7(u5: 0, t5: 0), from: 1000, to: 3100)
                == .judged(windows: 1, over: 0, maxRatioCenti: 100))
        #expect(Self.window(Self.m7(u5: 9000, t5: -30), from: 1000, to: 3101, state: "reset_elapsed")
                == .judged(windows: 1, over: 1, maxRatioCenti: 101))
    }

    /// 아는 창은 남은 몫 10000 − u5 에 그 뒤의 창 ceil((span − t5)/18000) 개를 더한다.
    @Test func knownWindowAddsItsRemainderAndLaterWindows() {
        // 7500 + 10000 × ceil(14400/18000) = 17500, 허용량 1750 bp.
        let known = Self.m7(u5: 2500, t5: 7200)
        #expect(Self.window(known, from: 1000, to: 2850) == .judged(windows: 1, over: 0, maxRatioCenti: 100))
        #expect(Self.window(known, from: 1000, to: 2851) == .judged(windows: 1, over: 1, maxRatioCenti: 101))
        // 창이 구간보다 늦게 끝나면 남은 몫만 남는다: 7500, 허용량 750 bp.
        let long = Self.m7(u5: 2500, t5: 30_000)
        #expect(Self.window(long, from: 1000, to: 1850) == .judged(windows: 1, over: 0, maxRatioCenti: 100))
        #expect(Self.window(long, from: 1000, to: 1851) == .judged(windows: 1, over: 1, maxRatioCenti: 101))
        // 10000 을 넘은 사용률은 남은 몫이 0 이다: 10000 × 1, 허용량 1000 bp.
        #expect(Self.window(Self.m7(u5: 10_400, t5: 7200), from: 1000, to: 2100, state: "exhausted")
                == .judged(windows: 1, over: 0, maxRatioCenti: 100))
    }

    /// 5시간 리셋권 하나는 X5 에 10000 을 더한다: 17500 + 10000 = 27500, 허용량 2750 bp.
    @Test func fiveHourPassAddsAFullWindow() {
        let pass = Self.m7(u5: 2500, t5: 7200, p5: 1)
        #expect(Self.window(pass, from: 1000, to: 3850) == .judged(windows: 1, over: 0, maxRatioCenti: 100))
        #expect(Self.window(pass, from: 1000, to: 3851) == .judged(windows: 1, over: 1, maxRatioCenti: 101))
        #expect(Self.window(Self.m7(u5: nil, t5: nil, p5: 2), from: 1000, to: 6100, state: "unknown")
                == .judged(windows: 1, over: 0, maxRatioCenti: 100))
    }

    /// `m7` 이 있으면 ρ7 이 있어도 창 경계 허용량으로 판정한다: 선형이면 ρ 6400 의 6시간 허용량 1600 bp 로 초과다.
    @Test func m7TakesPrecedenceOverRho7() {
        #expect(Self.window(Self.m7(u5: 0, t5: 0), from: 1000, to: 2800)
                == .judged(windows: 1, over: 0, maxRatioCenti: 85))
    }

    /// 9800 − u_s 가 창 경계 허용량 이하인 구간은 판정 가능에서 빠진다.
    @Test func nearCapWindowsAreNotTestableUnderM7() {
        let m7 = Self.m7(u5: nil, t5: nil)
        #expect(Self.window(m7, from: 6800, to: 9900, state: "unknown") == .noWindow)
        #expect(Self.window(m7, from: 6799, to: 9900, state: "unknown")
                == .judged(windows: 1, over: 1, maxRatioCenti: 101))
    }

    /// 허용량이 0 이하이거나 셈이 넘치는 구간은 판정 가능에서 빠진다.
    @Test func zeroAndOverflowingAllowancesAreNotTestable() {
        #expect(Self.window(Self.m7(k: 0, u5: 0, t5: 0), from: 1000, to: 3000) == .noWindow)
        #expect(Self.window(Self.m7(u5: 0, t5: 0, p5: -2), from: 1000, to: 3000) == .noWindow)
        #expect(Self.window(Self.m7(k: Int64.max, u5: 0, t5: 0), from: 1000, to: 3000) == .noWindow)
        #expect(Self.window(Self.m7(u5: 0, t5: 0, p5: Int64.max), from: 1000, to: 3000) == .noWindow)
        #expect(Self.window(Self.m7(u5: Int64.min, t5: 7200), from: 1000, to: 3000) == .noWindow)
    }

    /// `unlimited` 인 줄만 있는 리셋은 `.unbounded` 이고, `m7` 을 실었어도 시작점에서 건너뛴다.
    @Test func unlimitedOnlyResetIsUnbounded() {
        #expect(Self.judge(Self.unlimited(Self.week, u: 1000), Self.unlimited(Self.week + 21_600, u: 9000))
                == .unbounded)
        #expect(Self.window(Self.m7(u5: 0, t5: 0), from: 1000, to: 9000, state: "unlimited") == .unbounded)
        // 판정할 수 있는 시작점이 있으면 `unlimited` 줄이 섞여도 `.unbounded` 가 아니다.
        #expect(Self.judge(Self.unlimited(Self.week, u: 1000),
                           Self.burn(Self.week + 600, u: 1000, m7: Self.m7(u5: 0, t5: 0), state: "known"),
                           Self.unlimited(Self.week + 21_600, u: 1500))
                == .noWindow)
    }

    /// 지난 선형 줄, 창 경계 줄, `unlimited` 줄이 한 리셋에 섞이면 각 시작 줄이 자기 판정을 쓴다.
    @Test func mixedLinesUseEachStartLinesJudgment() {
        // 선형: 허용량 1000, 소진 400 → 0.40. 창 경계(모름): 허용량 3000, 소진 3400 → 초과, 1.14.
        // `unlimited` 시작 줄은 건너뛴다.
        #expect(Self.judge(Self.burn(Self.week, u: 1000, rho: Self.rho),
                           Self.burn(Self.week + 21_600, u: 1500, m7: Self.m7(u5: nil, t5: nil), state: "unknown"),
                           Self.unlimited(Self.week + 43_200, u: 5000),
                           Self.burn(Self.week + 64_800, u: 9000))
                == .judged(windows: 2, over: 1, maxRatioCenti: 114))
    }

    // MARK: - pass-trace

    /// 2026-10-16 00:20 UTC.
    private static let used: Int64 = 1_792_110_000

    private static func history(_ at: Int64, account: String = "u1", five: Double, fiveReset: Int64,
                                seven: Double) -> String {
        "{\"schema\":\"cc-lane-usage-history v1\",\"at\":\(at),\"account\":\"\(account)\",\"org_hash\":\"5f3c\","
            + "\"status\":null,\"five_hour\":{\"u\":\(five),\"resets_at\":\(fiveReset),\"observed_at\":\(at)},"
            + "\"seven_day\":{\"u\":\(seven),\"resets_at\":\(reset),\"observed_at\":\(at)}}\n"
    }

    private static func observe(_ at: Int64, op: String, account: String = "u1", basis: String = "first") -> String {
        "{\"schema\":\"cc-cmds-route-observe v1\",\"at\":\(at),\"run_id\":\"r\",\"lineage\":\"I1\",\"event\":\"first\","
            + "\"kind\":\"implement\",\"verdict\":\"GRANT\",\"basis\":\"\(basis)\",\"op\":\"\(op)\","
            + "\"account\":\"\(account)\",\"group\":\"org:5f3c\",\"groups\":[]}\n"
    }

    private static func pass(_ id: String, account: String, kind: ResetPassKind, used: Int64?) -> ResetPass {
        ResetPass(id: id, account: account, kind: kind, expiresAtEpoch: Self.used + 86_400 * 7,
                  addedAtEpoch: Self.used - 86_400, usedAtEpoch: used, note: nil)
    }

    /// `u1` 은 사용 표시 2분 뒤 두 창이 함께 내려가고, `u2` 는 1%p 씩만 내려가 하락으로 치지 않는다.
    private func traceInputs() throws -> UsageFixture {
        let fixture = try UsageFixture(trash: trash)
        let early = Self.used + 10_800
        let late = Self.used + 18_120
        let day = UTCDay(epoch: Self.used)
        try fixture.writeHistory(day: day,
            Self.history(Self.used - 2000, five: 0.8, fiveReset: early, seven: 0.5)
            + Self.history(Self.used - 120, five: 0.8, fiveReset: early, seven: 0.5)
            + Self.history(Self.used - 120, account: "u2", five: 0.3, fiveReset: early, seven: 0.4)
            + Self.history(Self.used + 60, five: 0.8, fiveReset: early, seven: 0.5)
            + Self.history(Self.used + 60, account: "u2", five: 0.29, fiveReset: early, seven: 0.4)
            + Self.history(Self.used + 120, five: 0.02, fiveReset: late, seven: 0.1)
            + Self.history(Self.used + 120, account: "u2", five: 0.28, fiveReset: early, seven: 0.4))
        try fixture.writeRouteObserve(Data((
            Self.observe(Self.used + 100, op: "write", account: "u9")
            + Self.observe(Self.used + 130, op: "hold")
            + Self.observe(Self.used + 200, op: "write", basis: "sticky")
            + Self.observe(Self.used + 300, op: "write", account: "u7")).utf8))
        try fixture.writeResetPasses([
            Self.pass("rp-0000000a", account: "u1", kind: .both, used: Self.used),
            Self.pass("rp-0000000b", account: "u1", kind: .fiveHour, used: Self.used),
            Self.pass("rp-0000000c", account: "u2", kind: .both, used: Self.used),
            Self.pass("rp-0000000d", account: "u1", kind: .both, used: nil),
            Self.pass("rp-0000000e", account: "u1", kind: .both, used: Self.used - 43 * 86_400),
        ])
        return fixture
    }

    @Test func passTraceShowsDropsAndTheFirstWriteGrant() throws {
        let fixture = try traceInputs()
        let report = core(fixture).passTrace(id: "rp-0000000a", now: Self.used + 1000)
        #expect(report.exitCode == 0)
        #expect(report.out == [
            "리셋권 rp-0000000a · 계정 u1 · 종류 both · 사용 표시 2026-10-16 00:20",
            "  5시간 창: 처음 낮아진 발행 2026-10-16 00:22 · 사용률 80.0% → 2.0% · "
                + "resets_at 2026-10-16 03:20 → 2026-10-16 05:22",
            "  주간 창: 처음 낮아진 발행 2026-10-16 00:22 · 사용률 50.0% → 10.0%",
            "  첫 GRANT 2026-10-16 00:23 · 계정 u1 · basis sticky",
        ] + sources(fixture))
    }

    @Test func fiveHourPassLooksAtOneWindow() throws {
        let fixture = try traceInputs()
        let report = core(fixture).passTrace(id: "rp-0000000b", now: Self.used + 1000)
        #expect(report.out.filter { $0.hasPrefix("  ") && $0.contains("창:") }.count == 1)
        #expect(report.out.contains { $0.hasPrefix("  5시간 창: 처음 낮아진 발행 2026-10-16 00:22") })
    }

    /// 하락이 없으면 「없음」이고, 첫 GRANT 는 사용 표시 시각 뒤 첫 write GRANT 다.
    @Test func noDropFallsBackToTheMarkTime() throws {
        let fixture = try traceInputs()
        let report = core(fixture).passTrace(id: "rp-0000000c", now: Self.used + 1000)
        #expect(Array(report.out.prefix(4)) == [
            "리셋권 rp-0000000c · 계정 u2 · 종류 both · 사용 표시 2026-10-16 00:20",
            "  5시간 창: 처음 낮아진 발행 없음",
            "  주간 창: 처음 낮아진 발행 없음",
            "  첫 GRANT 2026-10-16 00:21 · 계정 u9 · basis first",
        ])
    }

    @Test func withoutIdShowsPassesMarkedWithinRetention() throws {
        let fixture = try traceInputs()
        let report = core(fixture).passTrace(id: nil, now: Self.used + 1000)
        let heads = report.out.filter { $0.hasPrefix("리셋권 ") }
        #expect(heads.map { $0.split(separator: " ")[1] } == ["rp-0000000a", "rp-0000000b", "rp-0000000c"])
    }

    @Test func unmarkedAndUnknownPasses() throws {
        let fixture = try traceInputs()
        #expect(core(fixture).passTrace(id: "rp-0000000d", now: Self.used).out.first
                == "리셋권 rp-0000000d · 계정 u1 · 종류 both · 사용 표시 없음")
        let unknown = core(fixture).passTrace(id: "rp-ffffffff", now: Self.used)
        #expect(unknown.exitCode == 0)
        #expect(unknown.out == ["기록 없음"] + sources(fixture))
    }

    @Test func brokenResetPassRecordIsRefused() throws {
        let fixture = try UsageFixture(trash: trash)
        try FileManager.default.createDirectory(at: fixture.environment.resetPassFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("{\"schema\": \"cc-lane-reset-passes v1\", \"passes\": [".utf8).write(to: fixture.environment.resetPassFile)
        let report = core(fixture).passTrace(id: nil, now: Self.used)
        #expect(report.exitCode == 1)
        #expect(report.out.isEmpty)
        #expect(report.err == ["cc-lane: 거부: 리셋권 기록 판독 실패(\(fixture.environment.resetPassFile.path))"])
    }

    /// cc-cmds 가 없으면 첫 GRANT 줄이 없고, 창별 줄과 머리 줄은 그대로다.
    @Test func passTraceWithoutCcCmdsOmitsTheFirstGrant() throws {
        let fixture = try traceInputs()
        let report = core(fixture, ccCmds: .absent).passTrace(id: "rp-0000000a", now: Self.used + 1000)
        #expect(report.exitCode == 0)
        #expect(report.out == [
            "리셋권 rp-0000000a · 계정 u1 · 종류 both · 사용 표시 2026-10-16 00:20",
            "  5시간 창: 처음 낮아진 발행 2026-10-16 00:22 · 사용률 80.0% → 2.0% · "
                + "resets_at 2026-10-16 03:20 → 2026-10-16 05:22",
            "  주간 창: 처음 낮아진 발행 2026-10-16 00:22 · 사용률 50.0% → 10.0%",
        ] + absentSources(fixture))
        let all = core(fixture, ccCmds: .absent).passTrace(id: nil, now: Self.used + 1000)
        #expect(!all.out.contains { $0.contains("첫 GRANT") })
        #expect(core(fixture, ccCmds: .absent).passTrace(id: "rp-ffffffff", now: Self.used).out
                == ["기록 없음"] + absentSources(fixture))
    }

    @Test func brokenResetPassRecordIsRefusedWithoutCcCmds() throws {
        let fixture = try UsageFixture(trash: trash)
        try FileManager.default.createDirectory(at: fixture.environment.resetPassFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("{\"schema\": \"cc-lane-reset-passes v1\", \"passes\": [".utf8).write(to: fixture.environment.resetPassFile)
        let report = core(fixture, ccCmds: .absent).passTrace(id: nil, now: Self.used)
        #expect(report.exitCode == 1)
        #expect(report.out.isEmpty)
        #expect(report.err == ["cc-lane: 거부: 리셋권 기록 판독 실패(\(fixture.environment.resetPassFile.path))"])
    }
}
