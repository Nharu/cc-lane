import Testing
import Foundation
import Darwin
@testable import CCLaneKit

/// `usage backfill-resets` 의 코어. 사용량 이력에서 대조 행이 없는 지나간 주간 리셋을 찾아 행을 덧붙인다.
/// 시각은 UTC 로 보인다.
@Suite(.offPool) struct WeeklyResetBackfillTests {
    private let trash = FixtureTrash()

    private static let utc = TimeZone(identifier: "UTC")!
    private static let day: Int64 = 86_400
    private static let week: Int64 = 604_800
    /// 2026-10-20 12:00 UTC. 그룹마다 하루씩 뒤의 리셋을 쓴다.
    private static let r1: Int64 = 1_792_497_600
    private static let r2 = r1 + day
    private static let r3 = r1 + 2 * day
    private static let r4 = r1 + 3 * day
    private static let r5 = r1 + 4 * day
    private static let now = r1 + 6 * day
    /// 이 계정은 조직 해시가 없어 계정 자신이 그룹이다.
    private static let soloGroup = BorrowPolicy.groupKey(orgHash: nil, id: "u4")

    private struct HistoryLine {
        let at: Int64
        let account: String
        let org: String?
        let u: String
        let resetsAt: Int64
        let observedAt: Int64

        var text: String {
            let org = self.org.map { "\"\($0)\"" } ?? "null"
            return "{\"schema\":\"cc-lane-usage-history v1\",\"at\":\(at),\"account\":\"\(account)\","
                + "\"org_hash\":\(org),\"status\":null,\"five_hour\":null,"
                + "\"seven_day\":{\"u\":\(u),\"resets_at\":\(resetsAt),\"observed_at\":\(observedAt)}}\n"
        }
    }

    /// 놓친 리셋 다섯 모양.
    /// - u3: 리셋 전 마지막 관측이 R1 을 보였고 리셋 뒤 첫 관측은 다음 주 리셋을 보인다.
    /// - cc: R2 전에 다른 조직으로 관측되다가, 리셋 뒤 돌아와 자리값 리셋을 잠시 보인 뒤 다음 주 리셋을 보인다.
    /// - u1·u2: 같은 조직의 두 계정. R3 앞뒤로 몇 시간 관측이 비고, 비운 뒤 첫 줄은 자리값 리셋을 보인다.
    /// - u4: 조직 해시가 없는 계정. R4 앞뒤로 관측이 빈다.
    /// - u5: R5 의 행이 이미 있다.
    private static let lines: [HistoryLine] = [
        HistoryLine(at: r1 - 3600, account: "u3", org: "cccc", u: "0.4", resetsAt: r1, observedAt: r1 - 3660),
        HistoryLine(at: r1 + 3600, account: "u3", org: "cccc", u: "0.05", resetsAt: r1 + week,
                    observedAt: r1 + 3540),
        HistoryLine(at: r2 - 7200, account: "cc", org: "aaaa", u: "0.3", resetsAt: r2, observedAt: r2 - 7260),
        HistoryLine(at: r2 - 3600, account: "cc", org: "dddd", u: "0.1", resetsAt: now + week,
                    observedAt: r2 - 3660),
        HistoryLine(at: r2 + 1800, account: "cc", org: "aaaa", u: "0", resetsAt: r2 + 10_800, observedAt: r2 + 1800),
        HistoryLine(at: r2 + 7200, account: "cc", org: "aaaa", u: "0.01", resetsAt: r2 + week,
                    observedAt: r2 + 7140),
        HistoryLine(at: r3 - 7200, account: "u1", org: "bbbb", u: "0.5", resetsAt: r3, observedAt: r3 - 7260),
        HistoryLine(at: r3 - 7200, account: "u2", org: "bbbb", u: "0.7", resetsAt: r3, observedAt: r3 - 7260),
        HistoryLine(at: r3 + 14_400, account: "u1", org: "bbbb", u: "0", resetsAt: r3 + 21_600,
                    observedAt: r3 + 14_400),
        HistoryLine(at: r3 + 18_000, account: "u1", org: "bbbb", u: "0.02", resetsAt: r3 + week,
                    observedAt: r3 + 17_940),
        HistoryLine(at: r4 - 5400, account: "u4", org: nil, u: "0.25", resetsAt: r4, observedAt: r4 - 5460),
        HistoryLine(at: r4 + 10_800, account: "u4", org: nil, u: "0", resetsAt: r4 + week, observedAt: r4 + 10_740),
        HistoryLine(at: r5 - 3600, account: "u5", org: "eeee", u: "0.6", resetsAt: r5, observedAt: r5 - 3660),
        HistoryLine(at: r5 + 3600, account: "u5", org: "eeee", u: "0.1", resetsAt: r5 + week,
                    observedAt: r5 + 3540),
    ]

    /// 줄을 UTC 날짜 파일로 나눠 쓴다.
    private func writeHistory(_ fixture: UsageFixture, _ lines: [HistoryLine]) throws {
        var days: [Int64: String] = [:]
        var order: [Int64] = []
        for line in lines {
            let number = UTCDay(epoch: line.at).number
            if days[number] == nil { order.append(number) }
            days[number, default: ""] += line.text
        }
        for number in order {
            try fixture.writeHistory(day: UTCDay(number: number), days[number]!)
        }
    }

    /// 리셋 6시간 전의 라우터 관측 줄 하나.
    private static func observe(_ group: String, resetAt: Int64, w7: Int64) -> String {
        "{\"schema\":\"cc-cmds-route-observe v1\",\"at\":\(resetAt - 21_600),\"run_id\":\"r\",\"lineage\":\"I3\","
            + "\"event\":\"first\",\"kind\":\"implement\",\"verdict\":\"WAIT\",\"basis\":null,\"op\":\"none\","
            + "\"account\":null,\"group\":\"\(group)\",\"groups\":[{\"group\":\"\(group)\",\"w7_bp\":\(w7),"
            + "\"u7_bp\":5000,\"sigma7_bp\":0,\"resets_at\":\(resetAt)}]}\n"
    }

    private static func row(_ group: String, resetAt: Int64, detectedAt: Int64, members: [String], leftover: Int64,
                            observedAt: Int64, w7: Int64) -> String {
        let list = members.map { "\"\($0)\"" }.joined(separator: ",")
        return "{\"schema\":\"cc-lane-weekly-reset v1\",\"group\":\"\(group)\",\"reset_at\":\(resetAt),"
            + "\"detected_at\":\(detectedAt),\"members\":[\(list)],\"leftover_bp\":\(leftover),"
            + "\"leftover_observed_at\":\(observedAt),\"w7_bp\":\(w7),\"w7_at\":\(resetAt - 21_600),"
            + "\"w7_kind\":\"implement\"}\n"
    }

    /// u5 의 R5 는 이미 기록된 행이다.
    private static let existingRow = row("org:eeee", resetAt: r5, detectedAt: r5 + 30, members: ["u5"],
                                         leftover: 4000, observedAt: r5 - 3660, w7: 1050)

    private func writeRows(_ fixture: UsageFixture, _ text: String) throws {
        try FileManager.default.createDirectory(at: fixture.weeklyResetsFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: fixture.weeklyResetsFile)
    }

    /// 다섯 모양의 이력, 리셋마다 W7 줄 하나인 관측 로그, u5 의 기존 행을 둔 픽스처.
    private func seeded() throws -> UsageFixture {
        let fixture = try UsageFixture(trash: trash)
        try writeHistory(fixture, Self.lines)
        try fixture.writeRouteObserve(Data((Self.observe("org:cccc", resetAt: Self.r1, w7: 1010)
            + Self.observe("org:aaaa", resetAt: Self.r2, w7: 1020)
            + Self.observe("org:bbbb", resetAt: Self.r3, w7: 1030)
            + Self.observe(Self.soloGroup, resetAt: Self.r4, w7: 1040)
            + Self.observe("org:eeee", resetAt: Self.r5, w7: 1050)).utf8))
        try writeRows(fixture, Self.existingRow)
        return fixture
    }

    private func core(_ fixture: UsageFixture, ccCmds: CCCmdsPresence = .present) -> WeeklyResetBackfill {
        WeeklyResetBackfill(environment: fixture.environment, timeZone: Self.utc, ccCmds: ccCmds)
    }

    private func sources(_ fixture: UsageFixture) -> [String] {
        [
            "원자료: 대조 행 \(fixture.weeklyResetsFile.path)",
            "원자료: 사용량 이력 \(fixture.historyDirectory.path)",
            "원자료: 라우터 관측 로그 \(fixture.routeObserveFile.path)",
        ]
    }

    private static let previews = [
        "보충 · 구성 계정 u3 · 리셋 2026-10-20 12:00 · 리셋 직전 잔여 60.00% (2026-10-20 10:59 관측) · "
            + "W7 10.10% (2026-10-20 06:00 산출)",
        "보충 · 구성 계정 cc · 리셋 2026-10-21 12:00 · 리셋 직전 잔여 70.00% (2026-10-21 09:59 관측) · "
            + "W7 10.20% (2026-10-21 06:00 산출)",
        "보충 · 구성 계정 u1, u2 · 리셋 2026-10-22 12:00 · 리셋 직전 잔여 30.00% (2026-10-22 09:59 관측) · "
            + "W7 10.30% (2026-10-22 06:00 산출)",
        "보충 · 구성 계정 u4 · 리셋 2026-10-23 12:00 · 리셋 직전 잔여 75.00% (2026-10-23 10:29 관측) · "
            + "W7 10.40% (2026-10-23 06:00 산출)",
    ]

    /// 네 모양에서 행이 하나씩 붙고 이미 행이 있는 그룹에는 붙지 않는다. 다시 돌려도 파일은 그대로다.
    @Test func backfillsEachMissedResetOnce() throws {
        let fixture = try seeded()
        let report = core(fixture).run(now: Self.now, dryRun: false)
        #expect(report.exitCode == 0)
        #expect(report.err.isEmpty)
        #expect(report.out == Self.previews + ["보충한 행 4개"] + sources(fixture))
        let expected = Self.existingRow
            + Self.row("org:cccc", resetAt: Self.r1, detectedAt: Self.now, members: ["u3"], leftover: 6000,
                       observedAt: Self.r1 - 3660, w7: 1010)
            + Self.row("org:aaaa", resetAt: Self.r2, detectedAt: Self.now, members: ["cc"], leftover: 7000,
                       observedAt: Self.r2 - 7260, w7: 1020)
            + Self.row("org:bbbb", resetAt: Self.r3, detectedAt: Self.now, members: ["u1", "u2"], leftover: 3000,
                       observedAt: Self.r3 - 7260, w7: 1030)
            + Self.row(Self.soloGroup, resetAt: Self.r4, detectedAt: Self.now, members: ["u4"], leftover: 7500,
                       observedAt: Self.r4 - 5460, w7: 1040)
        let written = try Data(contentsOf: fixture.weeklyResetsFile)
        #expect(String(decoding: written, as: UTF8.self) == expected)
        #expect(!report.out.joined().contains("aaaa"))

        let again = core(fixture).run(now: Self.now + 60, dryRun: false)
        #expect(again.exitCode == 0)
        #expect(again.out == ["보충할 행 없음"] + sources(fixture))
        #expect(try Data(contentsOf: fixture.weeklyResetsFile) == written)
    }

    /// 지나간 것이 자리값 리셋뿐이면 행은 없다 — 자리값은 그 시각 전에 진짜 다음 리셋으로 바뀌었다.
    @Test func placeholderAloneIsNotAPassedReset() throws {
        let fixture = try UsageFixture(trash: trash)
        try writeHistory(fixture, Self.lines.filter { $0.account == "cc" && $0.at > Self.r2 })
        let report = core(fixture).run(now: Self.now, dryRun: false)
        #expect(report.exitCode == 0)
        #expect(report.out == ["보충할 행 없음"] + sources(fixture))
        #expect(!FileManager.default.fileExists(atPath: fixture.weeklyResetsFile.path))
    }

    /// 미리 보기는 쓸 행만 보이고 행 파일도 잠금 파일도 건드리지 않는다.
    @Test func dryRunWritesNothing() throws {
        let fixture = try seeded()
        let before = try Data(contentsOf: fixture.weeklyResetsFile)
        let lockFile = UsagePublisher.lockFile(fixture.environment)
        let lockExisted = FileManager.default.fileExists(atPath: lockFile.path)
        let report = core(fixture).run(now: Self.now, dryRun: true)
        #expect(report.exitCode == 0)
        #expect(report.out == Self.previews + ["보충할 행 4개 — --dry-run 이라 쓰지 않았다"] + sources(fixture))
        #expect(try Data(contentsOf: fixture.weeklyResetsFile) == before)
        #expect(FileManager.default.fileExists(atPath: lockFile.path) == lockExisted)
    }

    /// cc-cmds 가 없을 때의 원자료 줄. 라우터 관측 로그 줄만 빠진다.
    private func absentSources(_ fixture: UsageFixture) -> [String] {
        Array(sources(fixture).prefix(2))
    }

    /// cc-cmds 가 없을 때의 보충 줄. W7 토막만 빠진다.
    private static let absentPreviews = previews.map { $0.components(separatedBy: " · W7 ")[0] }

    /// cc-cmds 가 없으면 관측 로그가 있어도 읽지 않아, 보충 줄에 W7 토막이 없고 원자료에 관측 로그가 없다. 덧붙이는
    /// 행은 관측 로그가 없는 기기에서 cc-cmds 가 있을 때 덧붙이는 행과 바이트로 같다.
    @Test func backfillWithoutCcCmdsOmitsRouterObservations() throws {
        let absent = try seeded()
        let report = core(absent, ccCmds: .absent).run(now: Self.now, dryRun: false)
        #expect(report.exitCode == 0)
        #expect(report.err.isEmpty)
        #expect(report.out == Self.absentPreviews + ["보충한 행 4개"] + absentSources(absent))
        #expect(!report.out.contains { $0.contains("W7") })

        let present = try seeded()
        try FileManager.default.removeItem(at: present.routeObserveFile)
        let presentReport = core(present).run(now: Self.now, dryRun: false)
        #expect(presentReport.exitCode == 0)
        #expect(presentReport.out.filter { $0.hasPrefix("보충 · ") }.allSatisfy { $0.hasSuffix(" · W7 기록 없음") })
        let absentBytes = try Data(contentsOf: absent.weeklyResetsFile)
        #expect(absentBytes == (try Data(contentsOf: present.weeklyResetsFile)))
        #expect(String(decoding: absentBytes, as: UTF8.self).components(separatedBy: "\"w7_bp\":null").count == 5)
    }

    @Test func dryRunWithoutCcCmdsFollowsTheSameLineRule() throws {
        let fixture = try seeded()
        let before = try Data(contentsOf: fixture.weeklyResetsFile)
        let report = core(fixture, ccCmds: .absent).run(now: Self.now, dryRun: true)
        #expect(report.exitCode == 0)
        #expect(report.out == Self.absentPreviews + ["보충할 행 4개 — --dry-run 이라 쓰지 않았다"]
                + absentSources(fixture))
        #expect(try Data(contentsOf: fixture.weeklyResetsFile) == before)
    }

    /// 날짜 파일 하나라도 읽지 못하면 거부하고 행을 쓰지 않는다.
    @Test func unreadableDayFileIsRefused() throws {
        let fixture = try seeded()
        let broken = fixture.historyDirectory.appendingPathComponent(UTCDay(epoch: Self.r1 + 5 * Self.day).fileName)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let before = try Data(contentsOf: fixture.weeklyResetsFile)
        let report = core(fixture).run(now: Self.now, dryRun: false)
        #expect(report.exitCode == 1)
        #expect(report.out.isEmpty)
        #expect(report.err == ["cc-lane: 거부: 사용량 이력을 읽지 못했다(\(broken.path))"])
        #expect(try Data(contentsOf: fixture.weeklyResetsFile) == before)
    }

    /// 발행기가 잠금을 쥐고 있으면 예산 안에 잡지 못해 거부하고 행을 쓰지 않는다.
    @Test func heldPublisherLockIsRefused() async throws {
        let fixture = try seeded()
        let lockFile = UsagePublisher.lockFile(fixture.environment)
        try FileManager.default.createDirectory(at: lockFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let fd = Darwin.open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(fd >= 0)
        defer { close(fd) }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let before = try Data(contentsOf: fixture.weeklyResetsFile)
        var held = core(fixture)
        held.lockBudget = .milliseconds(100)
        let blocked = held
        let report = await OffPool.runNonThrowing { blocked.run(now: Self.now, dryRun: false) }
        _ = flock(fd, LOCK_UN)
        #expect(report.exitCode == 1)
        #expect(report.err.count == 1)
        #expect(report.err.first?.hasPrefix("cc-lane: 거부: lock-timeout ") == true)
        #expect(try Data(contentsOf: fixture.weeklyResetsFile) == before)
    }
}
