import Testing
import Foundation
@testable import CCLaneKit

// 리셋권 카드 요약 줄·지금 누르세요·만료 임박. 계약 고정 입력 한 쌍(기록과 발행된 사용량)을 지금 = 1800000000
// 에서 읽고, 창 하나씩 바꾼 변형으로 경계를 잰다.
@Suite struct ResetPassPresentationTests {
    private static let now: Int64 = 1_800_000_000
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../Fixtures/UsageContract/\(name)")
            .standardizedFileURL
    }

    private static func record() throws -> ResetPassRecord {
        guard case .present(let record) = ResetPassStore(file: fixture("reset-passes.record.json")).read() else {
            throw FixtureError.recordUnreadable
        }
        return record
    }

    private static func usage() throws -> UsageSnapshot {
        let data = try Data(contentsOf: fixture("usage-reset-passes.json"))
        return UsageSnapshotReader.decode(data, now: Date(timeIntervalSince1970: TimeInterval(now)))
    }

    private enum FixtureError: Error { case recordUnreadable }

    /// 계정 하나의 창을 바꾼 사용량.
    private static func replacing(_ usage: UsageSnapshot, _ id: String, fiveHour: WindowReading? = nil,
                                  sevenDay: WindowReading? = nil) -> UsageSnapshot {
        var accounts = usage.accounts
        let old = usage.usage(for: id)
        accounts[id] = AccountUsage(id: id, fiveHour: fiveHour ?? old.fiveHour, sevenDay: sevenDay ?? old.sevenDay,
                                    exhaustedUntilEpoch: old.exhaustedUntilEpoch, status: old.status)
        return UsageSnapshot(fileFailure: usage.fileFailure, accounts: accounts)
    }

    private static func press(_ usage: UsageSnapshot) throws -> [ResetPassAlert] {
        ResetPassPresentation.pressAlerts(record: try record(), usage: usage, now: now, calendar: utc)
    }

    @Test func fixtureReadsAsPublished() throws {
        let usage = try Self.usage()
        #expect(usage.fileFailure == nil)
        #expect(usage.accountIDs == ["work", "busy", "late", "full", "spare"])
        #expect(usage.usage(for: "full").sevenDay == .known(utilization: 0.99, resetsAtEpoch: 1_800_432_000))
    }

    /// 만료 임박은 72시간 안의 보유 리셋권만 — 쓴 것과 이미 만료된 것은 빠진다.
    @Test func expiringSoonOnTheFixture() throws {
        let alerts = ResetPassPresentation.expiryAlerts(record: try Self.record(), now: Self.now, calendar: Self.utc)
        #expect(Set(alerts.map(\.content.identifier)) == ["resetpass.expiry.rp-0000000a", "resetpass.expiry.rp-0000000d"])
        #expect(alerts.allSatisfy { $0.badge == .expiringSoon })
    }

    /// 고정 입력 그대로는 `full` 의 주간 리셋권 하나만 지금 누를 때다.
    @Test func pressNowOnTheFixture() throws {
        let alerts = try Self.press(try Self.usage())
        #expect(alerts.map(\.content.identifier) == ["resetpass.press.rp-0000000e.seven_day.1800432000"])
        #expect(alerts.map(\.account) == ["full"])
        #expect(alerts.allSatisfy { $0.badge == .pressNow })
    }

    /// `busy` 5시간 85% — 리셋이 1시간 뒤면 기다리고, 2.5시간 뒤면 누를 때다.
    @Test func sessionWindowWaitsForANearReset() throws {
        let usage = try Self.usage()
        let near = Self.replacing(usage, "busy", fiveHour: .known(utilization: 0.85, resetsAtEpoch: 1_800_003_600))
        #expect(try Self.press(near).map(\.account) == ["full"])

        let far = Self.replacing(usage, "busy", fiveHour: .known(utilization: 0.85, resetsAtEpoch: 1_800_009_000))
        #expect(try Self.press(far).map(\.content.identifier) == [
            "resetpass.press.rp-0000000c.five_hour.1800009000",
            "resetpass.press.rp-0000000e.seven_day.1800432000",
        ])
    }

    /// `work` 주간 96% — 종류를 모르는 리셋권과 주간 리셋권 둘이 서고, 모름은 종류부터 확인하라고 적는다.
    @Test func unknownKindPassIsPressedWithACheckNote() throws {
        let usage = Self.replacing(try Self.usage(), "work",
                                   sevenDay: .known(utilization: 0.96, resetsAtEpoch: 1_800_086_400))
        let work = try Self.press(usage).filter { $0.account == "work" }
        #expect(work.map(\.content.identifier) == [
            "resetpass.press.rp-0000000a.seven_day.1800086400",
            "resetpass.press.rp-0000000b.seven_day.1800086400",
        ])
        #expect(work[0].content.body.contains(ResetPassPresentation.unknownKindText))
        #expect(!work[1].content.body.contains(ResetPassPresentation.unknownKindText))
    }

    /// 주간 리셋이 24시간에서 1초 모자라면 그 전에 만료되는 리셋권만 누른다.
    @Test func weeklyResetMarginBoundary() throws {
        let usage = Self.replacing(try Self.usage(), "work",
                                   sevenDay: .known(utilization: 0.96, resetsAtEpoch: 1_800_086_399))
        #expect(try Self.press(usage).filter { $0.account == "work" }.map(\.content.identifier) == [
            "resetpass.press.rp-0000000a.seven_day.1800086399",
        ])
    }

    /// 다음 만료 리셋권의 종류를 모르면 라우터가 세지 않는다는 사실을 함께 적는다.
    @Test func summaryLine() throws {
        let record = try Self.record()
        #expect(ResetPassPresentation.summaryLine(held: record.held(account: "work", now: Self.now), now: Self.now,
                                                  calendar: Self.utc)
                == "리셋권 2장 \u{00B7} 다음 만료 01/15 20:00 (D-0) \u{00B7} 모름(라우터 미반영)")
        #expect(ResetPassPresentation.summaryLine(held: record.held(account: "full", now: Self.now), now: Self.now,
                                                  calendar: Self.utc)
                == "리셋권 1장 \u{00B7} 다음 만료 01/25 08:00 (D-10) \u{00B7} 주간")
        #expect(ResetPassPresentation.summaryLine(held: [], now: Self.now, calendar: Self.utc) == nil)
        #expect(ResetPassPresentation.kindText(.both) == "5시간\u{00B7}주간")
        #expect(ResetPassPresentation.kindText(.other("bogus")) == "bogus(라우터 미반영)")
    }

    /// 기록 경로를 풀지 못했으면 리셋권 메뉴는 꺼진다.
    @Test func menuIsDisabledWithoutAPath() {
        #expect(!ResetPassPresentation.menuEnabled(resetPassFile: nil))
        #expect(ResetPassPresentation.menuEnabled(resetPassFile: URL(fileURLWithPath: "/tmp/reset-passes.json")))
    }

    /// 0.80 은 실행 속도 제한의 세션 창 상한(80%)과 같은 값이다.
    @Test func thresholds() {
        #expect(ResetPassPresentation.sessionPressUtilization == 0.80)
        #expect(ResetPassPresentation.weeklyPressUtilization == 0.95)
        #expect(ResetPassPresentation.expirySoonSeconds == 72 * 3600)
    }
}
