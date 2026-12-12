import Foundation
import Testing
@testable import CCLaneKit

/// 본인 계정 확인 — 매번 묻고 기록하지 않는다.
@Suite(.offPool) struct OwnAccountConfirmationTests {
    private let trash = FixtureTrash()

    @Test func nonInteractiveWithoutTheFlagIsRefused() {
        let transcript = ConfirmationTranscript(answers: ["yes"])
        #expect(OwnAccountConfirmation.confirm(transcript.input()) == "cc-lane: 거부: own_account_unconfirmed")
        #expect(transcript.shown == OwnAccountConfirmation.noticeLines)
        #expect(transcript.reads == 0)
    }

    @Test func theFlagPassesAfterShowingTheNotice() {
        let transcript = ConfirmationTranscript()
        #expect(OwnAccountConfirmation.confirm(transcript.input(flag: true)) == nil)
        #expect(transcript.shown == OwnAccountConfirmation.noticeLines)
        #expect(transcript.reads == 0)
    }

    @Test func interactiveYesPassesAndOtherAnswersAreRefused() {
        let accepted = ConfirmationTranscript(answers: [" yes"])
        #expect(OwnAccountConfirmation.confirm(accepted.input(interactive: true)) == nil)
        #expect(accepted.shown == OwnAccountConfirmation.noticeLines + [OwnAccountConfirmation.question])
        for answers in [["no"], ["Yes"], []] {
            let refused = ConfirmationTranscript(answers: answers)
            #expect(OwnAccountConfirmation.confirm(refused.input(interactive: true))
                        == "cc-lane: 거부: own_account_unconfirmed", "\(answers)")
        }
    }

    /// 같은 입력으로 두 번 부르면 두 번 모두 고지와 질문이 나오고, 어디에도 파일이 생기지 않는다.
    @Test func asksEveryTimeAndRecordsNothing() throws {
        let directory = testTemporaryRoot
            .appendingPathComponent("cc-lane-own-account-\(UUID().uuidString)", isDirectory: true)
        trash.track(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let transcript = ConfirmationTranscript(answers: ["yes", "yes"])
        let input = transcript.input(interactive: true)
        #expect(OwnAccountConfirmation.confirm(input) == nil)
        #expect(OwnAccountConfirmation.confirm(input) == nil)
        let round = OwnAccountConfirmation.noticeLines + [OwnAccountConfirmation.question]
        #expect(transcript.shown == round + round)
        #expect(transcript.reads == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
}
