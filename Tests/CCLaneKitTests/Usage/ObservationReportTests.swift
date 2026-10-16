import Testing
import Foundation
@testable import CCLaneKit

/// 대조 명령 `usage w7-report` 와 `usage pass-trace` 의 코어. 시각은 UTC 로 보인다.
@Suite struct ObservationReportTests {
    private let trash = FixtureTrash()

    private static let utc = TimeZone(identifier: "UTC")!
    /// 2026-10-20 12:00 UTC.
    private static let reset: Int64 = 1_792_497_600

    private func core(_ fixture: UsageFixture) -> ObservationReportCore {
        ObservationReportCore(environment: fixture.environment, timeZone: Self.utc)
    }

    private func sources(_ fixture: UsageFixture) -> [String] {
        [
            "원자료: 대조 행 \(fixture.weeklyResetsFile.path)",
            "원자료: 사용량 이력 \(fixture.historyDirectory.path)",
            "원자료: 라우터 관측 로그 \(fixture.routeObserveFile.path)",
            "원자료: 리셋권 기록 \(fixture.environment.resetPassFile.path)",
        ]
    }

    // MARK: - w7-report

    private static func row(members: [String], leftover: Int64, observedAgo: Int64, w7: Int64?,
                            w7Ago: Int64 = 21_600) -> String {
        let w7Fields = w7.map { "\"w7_bp\":\($0),\"w7_at\":\(reset - w7Ago),\"w7_kind\":\"implement\"" }
            ?? "\"w7_bp\":null,\"w7_at\":null,\"w7_kind\":null"
        let list = members.map { "\"\($0)\"" }.joined(separator: ",")
        return "{\"schema\":\"cc-lane-weekly-reset v1\",\"group\":\"org:5f3c\",\"reset_at\":\(reset),"
            + "\"detected_at\":\(reset + 30),\"members\":[\(list)],\"leftover_bp\":\(leftover),"
            + "\"leftover_observed_at\":\(reset - observedAgo),\(w7Fields)}\n"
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
        try FileManager.default.createDirectory(at: fixture.weeklyResetsFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: fixture.weeklyResetsFile)

        let report = core(fixture).w7Report()
        #expect(report.exitCode == 0)
        #expect(report.err.isEmpty)
        #expect(report.out == [
            "구성 계정 u1, u2 · 리셋 2026-10-20 12:00 · W7 12.50% (2026-10-20 06:00 산출) · "
                + "리셋 직전 잔여 54.00% (2026-10-20 11:59 관측) · W7 이상 예",
            "구성 계정 u3 · 리셋 2026-10-20 12:00 · W7 12.50% (2026-10-20 06:00 산출) · "
                + "리셋 직전 잔여 10.00% (2026-10-20 11:30 관측) · W7 이상 아니오",
            "구성 계정 u4 · 리셋 2026-10-20 12:00 · W7 기록 없음 · "
                + "리셋 직전 잔여 30.00% (2026-10-20 11:59 관측) · W7 이상 판정 제외(W7 기록 없음)",
            "구성 계정 u5 · 리셋 2026-10-20 12:00 · W7 9.00% (2026-10-20 06:00 산출) · "
                + "리셋 직전 잔여 30.00% (2026-10-20 11:29 관측) · W7 이상 판정 제외(관측 낡음)",
            "구성 계정 u6 · 리셋 2026-10-20 12:00 · W7 0.00% (2026-10-20 06:00 산출) · "
                + "리셋 직전 잔여 30.00% (2026-10-20 11:59 관측) · W7 이상 판정 제외(W7 0)",
            "구성 계정 u7 · 리셋 2026-10-20 12:00 · W7 0.00% (2026-10-20 06:00 산출) · "
                + "리셋 직전 잔여 30.00% (2026-10-20 11:29 관측) · W7 이상 판정 제외(W7 0)",
            "구성 계정 u8 · 리셋 2026-10-20 12:00 · W7 12.50% (2026-10-19 23:59 산출) · "
                + "리셋 직전 잔여 54.00% (2026-10-20 11:59 관측) · W7 이상 판정 제외(W7 낡음)",
            "구성 계정 u9 · 리셋 2026-10-20 12:00 · W7 12.50% (2026-10-20 00:00 산출) · "
                + "리셋 직전 잔여 54.00% (2026-10-20 11:59 관측) · W7 이상 예",
            "판정 가능한 3번 중 2번이 W7 이상 (W7 기록 없음 1, W7 0 2, W7 낡음 1, 관측 낡음 1)",
        ] + sources(fixture))
        #expect(!report.out.joined().contains("5f3c"))
    }

    @Test func w7ReportWithoutRowsSaysNoRecord() throws {
        let fixture = try UsageFixture(trash: trash)
        let report = core(fixture).w7Report()
        #expect(report.exitCode == 0)
        #expect(report.out == ["기록 없음"] + sources(fixture))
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
}
