import Testing
import Foundation
@testable import CCLaneKit

/// 등록 뒤 카드의 후속 확인 — 발행본에 그 계정이 없고 상한 안이면 짧은 간격으로 다시 보고, 그 밖은 멈춘다.
@Suite(.offPool) struct RegistrationFollowUpTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)
    private static let followUp = RegistrationFollowUp(accountID: "work2", startedAt: start)

    private static func tick(_ usage: UsageSnapshot) -> TickResult {
        TickResult(usage: usage, keychain: .unlocked)
    }

    private static let withoutAccount = tick(UsageSnapshot(fileFailure: nil, accounts: [
        "a": AccountUsage(id: "a", fiveHour: .known(utilization: 0.1, resetsAtEpoch: nil),
                          sevenDay: .unknown(.windowAbsent), exhaustedUntilEpoch: nil, status: nil),
    ]))

    @Test func absentAccountWithinTheLimitIsCheckedAgainSoon() {
        #expect(Self.followUp.next(after: Self.withoutAccount, now: Self.start) == .checkAfter(5))
        #expect(Self.followUp.next(after: Self.withoutAccount, now: Self.start.addingTimeInterval(59)) == .checkAfter(5))
    }

    @Test func publishedAccountEndsTheFollowUp() {
        let published = Self.tick(UsageSnapshot(fileFailure: nil, accounts: [
            "work2": AccountUsage(id: "work2", fiveHour: .unknown(.windowAbsent), sevenDay: .unknown(.windowAbsent),
                                  exhaustedUntilEpoch: nil, status: nil),
        ]))
        #expect(Self.followUp.next(after: published, now: Self.start.addingTimeInterval(5)) == .done)
    }

    @Test(arguments: [UsageUnknownReason.fileMissing, .fileStale, .parseFailed])
    func fileFailureEndsTheFollowUp(_ reason: UsageUnknownReason) {
        #expect(Self.followUp.next(after: Self.tick(.unusable(reason)), now: Self.start) == .done)
    }

    @Test func limitEndsTheFollowUp() {
        #expect(Self.followUp.next(after: Self.withoutAccount, now: Self.start.addingTimeInterval(60)) == .done)
    }
}
