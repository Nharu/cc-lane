import Testing
import Foundation
@testable import CCLaneKit

/// 다시 읽기를 누른 계정의 후속 확인 — 누른 뒤의 시도가 발행되거나 상한이 지날 때까지 계정마다 따로 기다린다.
@Suite(.offPool) struct ReadRetryFollowUpTests {
    /// 발행본의 시도 시각이 초 단위라 누른 시각에는 소수 초를 둔다.
    private static let pressed = Date(timeIntervalSince1970: 1_800_000_000.7)
    private static let pressedEpoch: Double = 1_800_000_000

    private static func tick(_ attempts: [String: Double?]) -> TickResult {
        TickResult(usage: UsageSnapshot(fileFailure: nil, accounts: Dictionary(uniqueKeysWithValues: attempts.map { id, at in
            (id, AccountUsage(id: id, fiveHour: .unknown(.windowAbsent), sevenDay: .unknown(.windowAbsent),
                              exhaustedUntilEpoch: nil, status: nil,
                              collection: CollectionReading(state: .failed, reason: "credential-unreadable",
                                                            attemptedAtEpoch: at, succeededAtEpoch: nil)))
        })), keychain: .unlocked)
    }

    private static func followUp(_ accounts: String...) -> ReadRetryFollowUp {
        var followUp = ReadRetryFollowUp()
        for account in accounts { followUp.press(account, at: pressed) }
        return followUp
    }

    @Test func attemptAfterThePressEndsTheWait() {
        for attempted in [Self.pressedEpoch, Self.pressedEpoch + 3] {
            var followUp = Self.followUp("u3")
            #expect(followUp.accounts == ["u3"])
            #expect(followUp.advance(after: Self.tick(["u3": attempted]), now: Self.pressed.addingTimeInterval(5)) == .done)
            #expect(followUp.accounts.isEmpty)
        }
    }

    /// 누르기 전의 시도, 시도 시각이 없는 계정, 쓸 수 없는 발행본은 결과가 아니다.
    @Test func earlierAttemptKeepsWaiting() {
        let results = [Self.tick(["u3": Self.pressedEpoch - 1]), Self.tick(["u3": nil]), Self.tick([:]),
                       TickResult(usage: .unusable(.fileStale), keychain: .unlocked)]
        for result in results {
            var followUp = Self.followUp("u3")
            #expect(followUp.advance(after: result, now: Self.pressed.addingTimeInterval(5)) == .checkAfter(5))
            #expect(followUp.accounts == ["u3"])
        }
    }

    @Test func limitEndsTheWait() {
        let before = Self.tick(["u3": Self.pressedEpoch - 600])
        var followUp = Self.followUp("u3")
        #expect(followUp.advance(after: before, now: Self.pressed.addingTimeInterval(119)) == .checkAfter(5))
        #expect(followUp.advance(after: before, now: Self.pressed.addingTimeInterval(120)) == .done)
        #expect(followUp.accounts.isEmpty)
    }

    @Test func accountsEndSeparately() {
        var followUp = Self.followUp("u3", "u6")
        let first = Self.tick(["u3": Self.pressedEpoch + 2, "u6": Self.pressedEpoch - 60])
        #expect(followUp.advance(after: first, now: Self.pressed.addingTimeInterval(5)) == .checkAfter(5))
        #expect(followUp.accounts == ["u6"])
        let second = Self.tick(["u3": Self.pressedEpoch + 2, "u6": Self.pressedEpoch + 8])
        #expect(followUp.advance(after: second, now: Self.pressed.addingTimeInterval(10)) == .done)
    }

    /// 다시 누르면 앞 누름의 결과로는 끝나지 않고, 상한도 새 누름부터 센다.
    @Test func pressingAgainRestartsTheWait() {
        var followUp = Self.followUp("u3")
        followUp.press("u3", at: Self.pressed.addingTimeInterval(60))
        let answerToTheFirst = Self.tick(["u3": Self.pressedEpoch + 2])
        #expect(followUp.advance(after: answerToTheFirst, now: Self.pressed.addingTimeInterval(130)) == .checkAfter(5))
        #expect(followUp.advance(after: answerToTheFirst, now: Self.pressed.addingTimeInterval(180)) == .done)
    }

    @Test func nothingPressedIsDone() {
        var followUp = ReadRetryFollowUp()
        #expect(followUp.advance(after: Self.tick(["u3": nil]), now: Self.pressed) == .done)
    }
}
