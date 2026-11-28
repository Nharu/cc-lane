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
        let alerts = ResetPassPresentation.expiryAlerts(record: try Self.record(), now: Self.now, calendar: Self.utc,
                                                        ccCmds: .present)
        #expect(Set(alerts.map(\.content.identifier)) == ["resetpass.expiry.rp-0000000a", "resetpass.expiry.rp-0000000d"])
        #expect(alerts.allSatisfy { $0.badge == .expiringSoon })
    }

    /// cc-cmds 가 없는 기기의 만료 임박 본문은 라우터를 말하지 않고, 식별자는 판정과 무관하게 같다 — 판정이 바뀌어도
    /// 이미 낸 알림이 다시 나가지 않는다.
    @Test func expiringSoonWithoutCCCmdsDropsTheRouterTail() throws {
        let record = try Self.record()
        let present = ResetPassPresentation.expiryAlerts(record: record, now: Self.now, calendar: Self.utc,
                                                         ccCmds: .present)
        let absent = ResetPassPresentation.expiryAlerts(record: record, now: Self.now, calendar: Self.utc,
                                                        ccCmds: .absent)
        #expect(absent.map(\.content.identifier) == present.map(\.content.identifier))
        #expect(present.contains { $0.content.body.contains("라우터 미반영") })
        #expect(!absent.contains { $0.content.body.contains("라우터 미반영") })
        #expect(absent.contains { $0.content.body.hasPrefix("rp-0000000a(모름)가 ") })
        let usage = try Self.usage()
        #expect(ResetPassPresentation.alerts(record: record, usage: usage, now: Self.now, calendar: Self.utc,
                                             ccCmds: .absent).map(\.content.identifier)
                == ResetPassPresentation.alerts(record: record, usage: usage, now: Self.now, calendar: Self.utc,
                                                ccCmds: .present).map(\.content.identifier))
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

    /// 고정 입력의 리셋권 하나를 사용 표시하고, `work` 에 주간 리셋권 하나를 더한 기록.
    private static func pressedRecord(_ id: String, usedAt: Int64) throws -> ResetPassRecord {
        let passes = try record().passes.map { pass in
            pass.id != id ? pass : ResetPass(id: pass.id, account: pass.account, kind: pass.kind,
                                             expiresAtEpoch: pass.expiresAtEpoch, addedAtEpoch: pass.addedAtEpoch,
                                             usedAtEpoch: usedAt, note: pass.note)
        }
        return ResetPassRecord(passes: passes + [ResetPass(
            id: "rp-00000011", account: "work", kind: .sevenDay, expiresAtEpoch: 1_802_000_000,
            addedAtEpoch: 1_799_900_000, usedAtEpoch: nil, note: nil)])
    }

    /// 주간 리셋권을 누르고 사용 표시한 직후 사용량은 아직 리셋 전 96% 다. 그 창은 TTL 동안 판정하지 않으므로
    /// 같은 종류의 다음 리셋권도, 종류를 모르는 리셋권도 누르라고 하지 않는다.
    @Test func justPressedWindowIsNotPressedAgain() throws {
        let usage = Self.replacing(try Self.usage(), "work",
                                   sevenDay: .known(utilization: 0.96, resetsAtEpoch: 1_800_200_000))
        let earlier = try Self.pressedRecord("rp-0000000b", usedAt: Self.now - 3600)
        #expect(ResetPassPresentation.pressAlerts(record: earlier, usage: usage, now: Self.now, calendar: Self.utc)
            .filter { $0.account == "work" }.map(\.content.identifier) == [
                "resetpass.press.rp-0000000a.seven_day.1800200000",
                "resetpass.press.rp-00000011.seven_day.1800200000",
            ])

        let pressed = try Self.pressedRecord("rp-0000000b", usedAt: Self.now - 60)
        let stale = ResetPassPresentation.pressAlerts(record: pressed, usage: usage, now: Self.now, calendar: Self.utc)
        #expect(stale.filter { $0.account == "work" }.isEmpty)
        #expect(ResetPassPresentation.badges(account: "work", alerts: stale) == [])
        #expect(stale.map(\.account) == ["full"])

        let last = Self.now - 60 + ResetPassPresentation.pressedReadingStaleSeconds - 1
        #expect(ResetPassPresentation.pressAlerts(record: pressed, usage: usage, now: last, calendar: Self.utc)
            .filter { $0.account == "work" }.isEmpty)
        let after = last + 1
        #expect(ResetPassPresentation.pressAlerts(record: pressed, usage: usage, now: after, calendar: Self.utc)
            .filter { $0.account == "work" }.map(\.content.identifier) == [
                "resetpass.press.rp-0000000a.seven_day.1800200000",
                "resetpass.press.rp-00000011.seven_day.1800200000",
            ])
    }

    /// 방금 쓴 리셋권이 주간이면 5시간 창은 그대로 판정하고, 종류를 모르면 두 창 다 멈춘다.
    @Test func justPressedWindowFollowsTheUsedKind() throws {
        let usage = Self.replacing(try Self.usage(), "work",
                                   fiveHour: .known(utilization: 0.85, resetsAtEpoch: 1_800_009_000),
                                   sevenDay: .known(utilization: 0.50, resetsAtEpoch: 1_800_200_000))
        let weekly = try Self.pressedRecord("rp-0000000b", usedAt: Self.now - 60)
        #expect(ResetPassPresentation.pressAlerts(record: weekly, usage: usage, now: Self.now, calendar: Self.utc)
            .filter { $0.account == "work" }.map(\.content.identifier) == [
                "resetpass.press.rp-0000000a.five_hour.1800009000",
            ])

        let unknown = try Self.pressedRecord("rp-0000000a", usedAt: Self.now - 60)
        #expect(ResetPassPresentation.pressAlerts(record: unknown, usage: usage, now: Self.now, calendar: Self.utc)
            .filter { $0.account == "work" }.isEmpty)
    }

    /// TTL 은 판독기의 트래커 TTL 과 같다.
    @Test func pressedReadingStaleSecondsIsTheTrackerTTL() {
        #expect(ResetPassPresentation.pressedReadingStaleSeconds == 1800)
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
                                                  calendar: Self.utc, ccCmds: .present)
                == "리셋권 2장 \u{00B7} 다음 만료 01/15 20:00 (D-0) \u{00B7} 모름(라우터 미반영)")
        #expect(ResetPassPresentation.summaryLine(held: record.held(account: "full", now: Self.now), now: Self.now,
                                                  calendar: Self.utc, ccCmds: .present)
                == "리셋권 1장 \u{00B7} 다음 만료 01/25 08:00 (D-10) \u{00B7} 주간")
        #expect(ResetPassPresentation.summaryLine(held: [], now: Self.now, calendar: Self.utc, ccCmds: .present) == nil)
    }

    /// cc-cmds 가 없는 기기에서는 라우터가 세지 않는다는 꼬리 없이 종류만 적는다.
    @Test func summaryLineWithoutCCCmds() throws {
        let record = try Self.record()
        #expect(ResetPassPresentation.summaryLine(held: record.held(account: "work", now: Self.now), now: Self.now,
                                                  calendar: Self.utc, ccCmds: .absent)
                == "리셋권 2장 \u{00B7} 다음 만료 01/15 20:00 (D-0) \u{00B7} 모름")
        #expect(ResetPassPresentation.summaryLine(held: record.held(account: "full", now: Self.now), now: Self.now,
                                                  calendar: Self.utc, ccCmds: .absent)
                == "리셋권 1장 \u{00B7} 다음 만료 01/25 08:00 (D-10) \u{00B7} 주간")
        #expect(ResetPassPresentation.summaryLine(held: [], now: Self.now, calendar: Self.utc, ccCmds: .absent) == nil)
    }

    /// 사람이 고르는 두 종류는 Resets 화면의 칸 이름이고, 옛 기록의 종류는 지금 표시를 유지한다.
    @Test func kindText() {
        #expect(ResetPassPresentation.kindText(.both, ccCmds: .present) == "전체 초기화")
        #expect(ResetPassPresentation.kindText(.fiveHour, ccCmds: .present) == "5시간 초기화")
        #expect(ResetPassPresentation.kindText(.sevenDay, ccCmds: .present) == "주간")
        #expect(ResetPassPresentation.kindText(.unknown, ccCmds: .present) == "모름(라우터 미반영)")
        #expect(ResetPassPresentation.kindText(.other("bogus"), ccCmds: .present) == "bogus(라우터 미반영)")
    }

    /// cc-cmds 가 없는 기기에서는 모르는 종류가 「모름」, 옛 기록의 종류가 원시 값이고, 알려진 세 종류는 그대로다.
    @Test func kindTextWithoutCCCmds() {
        #expect(ResetPassPresentation.kindText(.unknown, ccCmds: .absent) == "모름")
        #expect(ResetPassPresentation.kindText(.other("bogus"), ccCmds: .absent) == "bogus")
        for kind in [ResetPassKind.both, .fiveHour, .sevenDay] {
            #expect(ResetPassPresentation.kindText(kind, ccCmds: .absent)
                    == ResetPassPresentation.kindText(kind, ccCmds: .present))
        }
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
