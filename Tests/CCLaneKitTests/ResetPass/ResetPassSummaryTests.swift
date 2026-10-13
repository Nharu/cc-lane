import Testing
import Foundation
@testable import CCLaneKit

/// 계정별 리셋권 요약 — 덮개 우선 규칙, null 창, 클램프, 정렬.
@Suite struct ResetPassSummaryTests {
    private static let now: Int64 = 1_800_000_000

    private func pass(_ id: String, _ kind: ResetPassKind, expires: Int64, account: String = "work",
                      used: Int64? = nil) -> ResetPass {
        ResetPass(id: id, account: account, kind: kind, expiresAtEpoch: expires, addedAtEpoch: 1_799_900_000,
                  usedAtEpoch: used, note: nil)
    }

    private func summary(_ passes: [ResetPass], five: Double?, seven: Double?, account: String = "work") -> ResetPassSummary {
        ResetPassSummary.make(record: ResetPassRecord(passes: passes), account: account, fiveHourUtilization: five,
                              sevenDayUtilization: seven, now: Self.now)
    }

    @Test func noCoveringPassGivesZeroEvenForNullWindows() {
        #expect(summary([], five: nil, seven: nil) == .empty)
        #expect(summary([], five: 0.4, seven: 0.9) == .empty)
        let unknown = summary([pass("rp-0000000a", .unknown, expires: Self.now + 100)], five: nil, seven: nil)
        #expect(unknown.reserveFiveHour == 0)
        #expect(unknown.reserveSevenDay == 0)
        #expect(unknown.held.map(\.id) == ["rp-0000000a"])
    }

    @Test func coveringPassTakesTheWindowUtilization() {
        let weekly = summary([pass("rp-0000000b", .sevenDay, expires: Self.now + 100)], five: 0.125, seven: 0.35)
        #expect(weekly.reserveFiveHour == 0)
        #expect(weekly.reserveSevenDay == 0.35)
        let session = summary([pass("rp-0000000c", .fiveHour, expires: Self.now + 100)], five: 0.4, seven: 0.3)
        #expect(session.reserveFiveHour == 0.4)
        #expect(session.reserveSevenDay == 0)
        let both = summary([pass("rp-0000000d", .both, expires: Self.now + 100)], five: 0.4, seven: 0.3)
        #expect(both.reserveFiveHour == 0.4)
        #expect(both.reserveSevenDay == 0.3)
    }

    @Test func coveringPassOnNullWindowGivesNull() {
        let result = summary([pass("rp-0000000b", .sevenDay, expires: Self.now + 100)], five: nil, seven: nil)
        #expect(result.reserveSevenDay == nil)
        #expect(result.reserveFiveHour == 0)
    }

    @Test func utilizationIsClamped() {
        let over = summary([pass("rp-0000000b", .both, expires: Self.now + 100)], five: 1.25, seven: -0.5)
        #expect(over.reserveFiveHour == 1)
        #expect(over.reserveSevenDay == 0)
    }

    @Test func heldExcludesUsedExpiredAndOtherAccountsAndIsSorted() {
        let result = summary([
            pass("rp-0000000b", .sevenDay, expires: 1_802_592_000),
            pass("rp-0000000a", .unknown, expires: 1_800_043_200),
            pass("rp-0000000f", .sevenDay, expires: 1_802_000_000, used: 1_799_950_000),
            pass("rp-00000010", .sevenDay, expires: 1_799_990_000),
            pass("rp-00000011", .sevenDay, expires: Self.now),
            pass("rp-0000000c", .fiveHour, expires: 1_801_209_600, account: "busy"),
        ], five: 0.125, seven: 0.35)
        #expect(result.held == [
            ResetPassHeld(id: "rp-0000000a", kind: .unknown, expiresAtEpoch: 1_800_043_200),
            ResetPassHeld(id: "rp-0000000b", kind: .sevenDay, expiresAtEpoch: 1_802_592_000),
        ])
        #expect(result.reserveFiveHour == 0)
        #expect(result.reserveSevenDay == 0.35)
    }

    /// 쓰였거나 만료된 리셋권은 덮개로 세지 않는다.
    @Test func endedPassesDoNotCover() {
        let result = summary([
            pass("rp-0000000f", .sevenDay, expires: 1_802_000_000, used: 1_799_950_000),
            pass("rp-00000010", .fiveHour, expires: 1_799_990_000),
        ], five: 0.5, seven: 0.5)
        #expect(result == .empty)
    }
}
