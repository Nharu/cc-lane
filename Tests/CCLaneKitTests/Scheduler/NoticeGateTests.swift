import Testing
import Foundation
@testable import CCLaneKit

/// 「한 창에 한 번」의 문지기.
@Suite struct NoticeGateTests {
    private func makeGate() -> (NoticeGate, RecordingNoticeSink) {
        let sink = RecordingNoticeSink()
        return (NoticeGate(sink: sink), sink)
    }

    private func window(resetsAt: Int64?, account: String = "alpha") -> NoticeWindow {
        NoticeWindow(account: account, kind: "five_hour", lengthSeconds: 18_000, resetsAt: resetsAt)
    }

    @Test func knownResetPostsOncePerReset() {
        let (gate, sink) = makeGate()
        #expect(gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: 2_000), now: 1_000))
        #expect(!gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: 2_000), now: 1_500))
        #expect(gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: 20_000), now: 2_100))
        #expect(sink.recorded() == [.noCandidate, .noCandidate])
    }

    @Test func keysAreSeparatedByNoticeAndAccount() {
        let (gate, sink) = makeGate()
        #expect(gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: 2_000), now: 1_000))
        #expect(gate.postOncePerWindow(.sessionOpen, name: "session_open", window: window(resetsAt: 2_000), now: 1_000))
        #expect(gate.postOncePerWindow(.noCandidate, name: "no_candidate",
                                       window: window(resetsAt: 2_000, account: "beta"), now: 1_000))
        #expect(sink.recorded().count == 3)
    }

    @Test func unknownResetSlidesByWindowLength() {
        let (gate, _) = makeGate()
        let unknown = window(resetsAt: nil)
        #expect(gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: unknown, now: 1_000))
        #expect(!gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: unknown, now: 1_000 + 17_999))
        #expect(gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: unknown, now: 1_000 + 18_000))
        #expect(!gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: unknown, now: 1_000 + 18_001))
    }

    @Test func wallClockGoingBackReanchorsWithoutPosting() {
        let (gate, sink) = makeGate()
        let unknown = window(resetsAt: nil)
        #expect(gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: unknown, now: 100_000))
        #expect(!gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: unknown, now: 50_000))
        #expect(!gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: unknown, now: 50_000 + 17_999))
        #expect(gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: unknown, now: 50_000 + 18_000))
        #expect(sink.recorded().count == 2)
    }

    @Test func learningTheResetPostsAtMostOnceMore() {
        let (gate, sink) = makeGate()
        #expect(gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: nil), now: 1_000))
        #expect(gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: 9_000), now: 1_100))
        #expect(!gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: 9_000), now: 1_200))
        // 리셋이 다시 모름이 되어도 방금 잡은 미끄럼 기준점이 막는다.
        #expect(!gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: nil), now: 1_300))
        #expect(sink.recorded().count == 2)
    }

    @Test func latchSuppressesWindowNoticesButNotResultBanners() {
        let (gate, sink) = makeGate()
        gate.setLatched(true)
        #expect(!gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: 2_000), now: 1_000))
        gate.post(.swapRolledBack(target: "beta"))
        gate.setLatched(false)
        #expect(gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: 2_000), now: 1_000))
        #expect(sink.recorded() == [.swapRolledBack(target: "beta"), .noCandidate])
    }

    @Test func ledgerRoundTripsAndPrunesOldResets() {
        let (gate, _) = makeGate()
        gate.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: 2_000), now: 1_000)
        let saved = gate.takeDirtyLedger()
        #expect(saved != nil)
        #expect(gate.takeDirtyLedger() == nil)
        let (restored, sink) = makeGate()
        restored.restore(saved ?? [:])
        #expect(!restored.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: 2_000), now: 1_500))
        #expect(sink.recorded().isEmpty)
        let later: Int64 = 2_000 + 8 * 86_400
        restored.postOncePerWindow(.noCandidate, name: "no_candidate", window: window(resetsAt: later + 100), now: later)
        #expect(!restored.ledger().keys.contains { $0.hasSuffix("|reset:2000") })
    }
}
