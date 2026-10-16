import Testing
import Foundation
@testable import CCLaneKit

// 틱 보고 → 표시·최근 알림·배너 사상과 메모리 배너 원장.
@Suite struct BorrowPresentationTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let epoch = Int64(1_800_000_000)

    static func record(_ phase: BorrowPhase, nonce: String = "n1", donor: String? = "u3",
                               trigger: BorrowTriggerWindow? = .fiveHour) -> BorrowRecord {
        BorrowRecord(phase: phase, laneConfigDir: "/acct/cc",
                     donor: donor.map { BorrowRecordDonor(id: $0, configDir: "/acct/\($0)", group: []) },
                     triggerWindow: phase == .none ? nil : trigger, homeWindows: .unknown,
                     home: phase == .none ? nil : "cc", sinceEpoch: phase == .none ? 0 : epoch - 600, nonce: nonce,
                     writtenAtEpoch: epoch - 60, notBeforeEpoch: nil, attempt: 0)
    }

    private static func report(_ read: BorrowRecordRead, blocked: BorrowController.BlockReason? = nil,
                               trigger: Bool = false, hold: BorrowTickReport.SteadyHold? = nil,
                               donorFiveHour: BorrowWindowReading? = nil, submitted: BorrowTickReport.Submitted? = nil,
                               publishOverdue: Bool = false, resetsAt: Int64? = nil,
                               resetWindow: BorrowTriggerWindow? = nil,
                               interactive: String? = "cc", stalled: Bool = false) -> BorrowTickReport {
        BorrowTickReport(recordAtEnd: read, blocked: blocked, newBorrowTriggerStood: trigger, steadyHold: hold,
                         donorFiveHour: donorFiveHour, submitted: submitted, publishOverdue: publishOverdue,
                         lockBusySkipped: false, homeResetsAtEpoch: resetsAt, homeResetWindow: resetWindow,
                         interactiveAccountID: interactive, stalled: stalled)
    }

    private static func borrowIntent(_ donor: String) -> MutationIntent {
        .borrow(lane: .cc, donor: BorrowDonor(id: donor, configDir: "/acct/\(donor)", triggerWindow: .fiveHour,
                                              homeWindows: .unknown))
    }

    private static func submitted(_ outcome: MutationOutcome, donor: String = "u5",
                                  chained: Bool = false) -> BorrowTickReport.Submitted {
        BorrowTickReport.Submitted(intent: borrowIntent(donor), outcome: outcome, chained: chained)
    }

    private static func ids(_ ingest: BorrowPresentation.Ingest) -> [String] {
        ingest.events.map(\.notice.id)
    }

    private static let steady = BorrowRecordRead.valid(record(.borrowed(.steady)))

    // MARK: 배너 원장

    /// 앱이 켜진 뒤 첫 틱의 `borrowed` 기록은 한 번 알리고, 같은 nonce 는 다시 알리지 않는다.
    @Test func borrowedIsAnnouncedOncePerNonce() {
        var presentation = BorrowPresentation()
        let first = presentation.ingest(Self.report(Self.steady), now: Self.now)
        #expect(Self.ids(first) == ["borrowed.n1"])
        #expect(first.events[0].notice.kind == .borrowed)
        #expect(first.events[0].banner?.identifier == "borrow.borrowed.n1")
        #expect(first.events[0].banner?.body == "cc 가 u3 를 빌려 씁니다")
        #expect(!first.events[0].isCondition)
        #expect(presentation.ingest(Self.report(Self.steady), now: Self.now).events.isEmpty)
        #expect(presentation.ingest(Self.report(.valid(Self.record(.borrowed(.settle)))), now: Self.now).events
            .isEmpty)
        let next = presentation.ingest(Self.report(.valid(Self.record(.borrowed(.steady), nonce: "n2"))),
                                       now: Self.now)
        #expect(Self.ids(next) == ["borrowed.n2"])
    }

    /// 앞 틱에 `returning/*` 이던 nonce 가 `none` 이나 기록 없음으로 끝나면 반환을 한 번 알린다.
    @Test(arguments: [BorrowRecordRead.absent, .valid(BorrowPresentationTests.record(.none))])
    func returnIsAnnouncedAfterReturning(_ end: BorrowRecordRead) {
        var presentation = BorrowPresentation()
        _ = presentation.ingest(Self.report(Self.steady), now: Self.now)
        #expect(presentation.ingest(Self.report(.valid(Self.record(.returning(.publish)))), now: Self.now).events
            .isEmpty)
        let returned = presentation.ingest(Self.report(end), now: Self.now)
        #expect(Self.ids(returned) == ["returned.n1"])
        #expect(returned.events[0].banner != nil)
        #expect(presentation.ingest(Self.report(end), now: Self.now).events.isEmpty)
    }

    /// `returning` 을 거치지 않은 `none` 은 반환이 아니다.
    @Test func noneWithoutReturningIsNotAReturn() {
        var presentation = BorrowPresentation()
        #expect(presentation.ingest(Self.report(.valid(Self.record(.none))), now: Self.now).events.isEmpty)
        #expect(presentation.ingest(Self.report(.absent), now: Self.now).events.isEmpty)
    }

    /// 체인 하나는 배너 하나다 — 체인 행이 선 틱은 체인만 알리고, 그 새 nonce 의 차용은 알린 것으로 적는다.
    @Test func chainTickAnnouncesOnlyTheChain() {
        var presentation = BorrowPresentation()
        let transition = BorrowTransition(lane: .cc, before: .none, after: .borrowed(.settle), donorID: "u5",
                                          notBeforeEpoch: nil)
        let chained = presentation.ingest(
            Self.report(.valid(Self.record(.borrowed(.settle), nonce: "n2", donor: "u5")),
                        submitted: Self.submitted(.borrowTransitioned(transition), chained: true)),
            now: Self.now)
        #expect(Self.ids(chained) == ["chained.n2"])
        #expect(chained.events[0].banner?.body == "다음 기증 계정 u5 로 옮겼습니다")
        #expect(presentation.ingest(Self.report(.valid(Self.record(.borrowed(.steady), nonce: "n2", donor: "u5"))),
                                    now: Self.now).events.isEmpty)
    }

    /// 체인 표지 아래의 제출이라도 결과가 전이가 아니면 체인 행이 아니다.
    @Test func chainedSubmissionThatFailedIsNotAChain() {
        var presentation = BorrowPresentation()
        let ingest = presentation.ingest(
            Self.report(.valid(Self.record(.none)),
                        submitted: Self.submitted(.fault(.borrowRefused(.admitRefused)), chained: true)),
            now: Self.now)
        #expect(ingest.events.isEmpty)
    }

    /// exhausted 는 조건이다 — 서 있는 동안 다시 알리지 않고, 내려갔다 다시 서면 다시 알린다.
    @Test func exhaustedIsAConditionEvent() {
        var presentation = BorrowPresentation()
        _ = presentation.ingest(Self.report(Self.steady), now: Self.now)
        let stood = presentation.ingest(Self.report(Self.steady, hold: .noCandidate), now: Self.now)
        #expect(Self.ids(stood) == ["exhausted.n1"])
        #expect(stood.events[0].isCondition)
        #expect(stood.events[0].banner != nil)
        #expect(presentation.ingest(Self.report(Self.steady, hold: .noCandidate), now: Self.now).events.isEmpty)
        #expect(presentation.ingest(Self.report(Self.steady, hold: .notForcing), now: Self.now).events.isEmpty)
        #expect(Self.ids(presentation.ingest(Self.report(Self.steady, hold: .noCandidate), now: Self.now))
            == ["exhausted.n1"])
    }

    /// safe-idle 은 롤백 자체가 실패했을 때만이고, 성공한 자동 롤백은 배너 없는 최근 알림이다.
    @Test func safeIdleOnlyOnRollbackFailure() {
        var presentation = BorrowPresentation()
        let failure = RollbackFailure(lane: .cc, stage: "inject", cause: .other("x"))
        let safeIdle = presentation.ingest(
            Self.report(.valid(Self.record(.intent(.inject))),
                        submitted: Self.submitted(.fault(.rollbackFailedStateUnknown(failure)))),
            now: Self.now)
        #expect(Self.ids(safeIdle) == ["safeIdle.n1"])
        #expect(safeIdle.events[0].banner != nil)

        var other = BorrowPresentation()
        let rollback = RollbackReport(lane: .cc, restoredGeneration: 1, reason: .applyThrew, cause: nil)
        let rolledBack = other.ingest(Self.report(.valid(Self.record(.none)),
                                                  submitted: Self.submitted(.autoRolledBack(rollback))),
                                      now: Self.now)
        #expect(Self.ids(rolledBack) == ["refused.rolledBack.n1"])
        #expect(rolledBack.events[0].notice.kind == .refused)
        #expect(rolledBack.events[0].notice.title == "차용이 되돌려졌습니다")
        #expect(rolledBack.events[0].banner == nil)
    }

    /// 기록이 손상이어도 safe-idle 은 그 틱의 키로 한 번 난다.
    @Test func safeIdleWithoutARecordUsesTheTick() {
        var presentation = BorrowPresentation()
        let failure = RollbackFailure(lane: .cc, stage: "inject", cause: .other("x"))
        let ingest = presentation.ingest(
            Self.report(.corrupt, submitted: Self.submitted(.fault(.rollbackFailedStateUnknown(failure)))),
            now: Self.now)
        #expect(Self.ids(ingest).contains("safeIdle.tick-1800000000"))
    }

    /// ACL 거부는 기증자마다의 조건이다. 같은 기증자에게 다른 결과가 날 때까지 서 있다.
    @Test func aclRefusalStandsPerDonor() {
        var presentation = BorrowPresentation()
        let denied = MutationOutcome.fault(.borrowRefused(.keychainAccessDenied))
        let none = BorrowRecordRead.valid(Self.record(.none))
        let first = presentation.ingest(Self.report(none, submitted: Self.submitted(denied)), now: Self.now)
        #expect(Self.ids(first) == ["refused.acl.u5"])
        #expect(first.events[0].banner?.identifier == "borrow.refused.acl.u5")
        #expect(first.events[0].isCondition)
        #expect(presentation.ingest(Self.report(none), now: Self.now).events.isEmpty)
        #expect(presentation.ingest(Self.report(none, submitted: Self.submitted(denied)), now: Self.now).events
            .isEmpty)
        // 다른 기증자의 거부는 따로 선다.
        #expect(Self.ids(presentation.ingest(Self.report(none, submitted: Self.submitted(denied, donor: "u6")),
                                             now: Self.now)) == ["refused.acl.u6"])
        // 같은 기증자에게 다른 결과가 나면 내려가고, 다시 거부되면 다시 선다.
        _ = presentation.ingest(Self.report(none, submitted: Self.submitted(.fault(.borrowRefused(.admitRefused)))),
                                now: Self.now)
        #expect(Self.ids(presentation.ingest(Self.report(none, submitted: Self.submitted(denied)), now: Self.now))
            == ["refused.acl.u5"])
    }

    /// 사용량 모름과 플래그 꺼짐의 술어.
    @Test func usageUnknownAndFlagOffPredicates() {
        let none = BorrowRecordRead.valid(Self.record(.none))
        #expect(BorrowPresentation.flagOffRefusal(Self.report(none, blocked: .disabled, trigger: true)))
        #expect(BorrowPresentation.flagOffRefusal(Self.report(none, blocked: .interlockClosed, trigger: true)))
        #expect(!BorrowPresentation.flagOffRefusal(Self.report(none, blocked: .disabled)))
        #expect(!BorrowPresentation.flagOffRefusal(Self.report(none, blocked: .recordCorrupt, trigger: true)))
        #expect(!BorrowPresentation.flagOffRefusal(Self.report(none, blocked: .poolUnreadable, trigger: true)))
        #expect(BorrowPresentation.flagOffRefusal(Self.report(Self.steady, hold: .gateClosed)))

        var presentation = BorrowPresentation()
        _ = presentation.ingest(Self.report(Self.steady), now: Self.now)
        let usage = presentation.ingest(Self.report(Self.steady, hold: .usageUnknown), now: Self.now)
        #expect(Self.ids(usage) == ["refused.usageUnknown"])
        #expect(usage.events[0].isCondition)
        let flag = presentation.ingest(Self.report(Self.steady, hold: .gateClosed), now: Self.now)
        #expect(Self.ids(flag) == ["refused.flagOff"])
        #expect(flag.events[0].banner?.identifier == "borrow.refused.flagOff")
        #expect(presentation.ingest(Self.report(Self.steady, hold: .gateClosed), now: Self.now).events.isEmpty)
    }

    /// 슬롯 대조의 처분과 반환 발행 실패는 nonce 마다 한 번이다.
    @Test func disputeAndPublishOverdueAreOneShot() {
        var presentation = BorrowPresentation()
        let returning = BorrowRecordRead.valid(Self.record(.returning(.publish)))
        let dispute = MutationOutcome.fault(.borrowSlotDisputed(
            BorrowDisputeReport(lane: .cc, phase: .returning(.writeback), slot: .donor)))
        let disputed = presentation.ingest(Self.report(returning, submitted: Self.submitted(dispute)), now: Self.now)
        #expect(Self.ids(disputed) == ["slotDisposition.n1"])
        #expect(presentation.ingest(Self.report(returning, submitted: Self.submitted(dispute)), now: Self.now)
            .events.isEmpty)

        let overdue = presentation.ingest(Self.report(returning, publishOverdue: true), now: Self.now)
        #expect(Self.ids(overdue) == ["publishOverdue.n1"])
        #expect(overdue.events[0].notice.kind == .publishOverdue)
        #expect(presentation.ingest(Self.report(returning, publishOverdue: true), now: Self.now).events.isEmpty)
    }

    /// 정체는 배너 없는 조건 알림이라 정체인 동안만 최근 알림에 남는다. 문면에 기간·계정·원인이 없다.
    /// 기존 일회성 분쟁 배너는 그대로다.
    @Test func stalledIsAConditionWhileItStands() {
        var presentation = BorrowPresentation()
        let settling = BorrowRecordRead.valid(Self.record(.returning(.settle)))
        let dispute = MutationOutcome.fault(.borrowSlotDisputed(
            BorrowDisputeReport(lane: .cc, phase: .returning(.settle), slot: .lane)))
        let first = presentation.ingest(Self.report(settling, submitted: Self.submitted(dispute), stalled: true),
                                        now: Self.now)
        #expect(Self.ids(first) == ["slotDisposition.n1", "stalled.n1"])
        let stalled = first.events[1]
        #expect(stalled.notice.kind == .stalled)
        #expect(stalled.isCondition)
        #expect(stalled.banner == nil)
        #expect(stalled.notice.title == "차용 정체")
        for needle in ["n1", "u3", "uuid", "@", "분"] {
            #expect(!(stalled.notice.body ?? "").contains(needle), "\(needle)")
        }
        #expect(presentation.settle(first.events, unposted: [], now: Self.now).map(\.id).contains("stalled.n1"))

        let still = presentation.ingest(Self.report(settling, stalled: true), now: Self.now.addingTimeInterval(30))
        #expect(still.events.isEmpty)
        #expect(presentation.settle([], unposted: [], now: Self.now.addingTimeInterval(30)).map(\.id)
            .contains("stalled.n1"))

        let moved = presentation.ingest(Self.report(settling), now: Self.now.addingTimeInterval(60))
        #expect(moved.events.isEmpty)
        #expect(!presentation.settle([], unposted: [], now: Self.now.addingTimeInterval(60)).map(\.id)
            .contains("stalled.n1"))
    }

    /// 기록 손상은 배너 없는 조건 알림이고 표시는 차용 없음이다.
    @Test func corruptRecordIsANoticeOnlyCondition() {
        var presentation = BorrowPresentation()
        let corrupt = presentation.ingest(Self.report(.corrupt), now: Self.now)
        #expect(Self.ids(corrupt) == [BorrowPresentation.recordCorruptID])
        #expect(corrupt.events[0].banner == nil)
        #expect(corrupt.events[0].isCondition)
        #expect(corrupt.display == nil)
        #expect(presentation.ingest(Self.report(.corrupt), now: Self.now).events.isEmpty)
    }

    /// 배선 불가는 배너 없는 알림 하나이고 다시 세우지 않는다.
    @Test func wiringUnavailableIsOneNotice() {
        var presentation = BorrowPresentation()
        let events = presentation.wiringUnavailable(now: Self.now)
        #expect(events.map(\.notice.id) == [BorrowPresentation.wiringUnavailableID])
        #expect(events[0].notice.kind == .wiringUnavailable)
        #expect(events[0].banner == nil)
        #expect(presentation.settle(events, unposted: [], now: Self.now).map(\.id)
            == [BorrowPresentation.wiringUnavailableID])
        #expect(presentation.wiringUnavailable(now: Self.now).isEmpty)
        // 조건 항목이라 한 시간이 지나도 남는다.
        #expect(presentation.settle([], unposted: [], now: Self.now.addingTimeInterval(7200)).map(\.id)
            == [BorrowPresentation.wiringUnavailableID])
    }

    // MARK: 최근 알림

    /// 게시된 사건은 최근 알림에 들어가지 않고, 게시되지 않은 사건과 배너 아닌 사건만 들어간다.
    @Test func onlyUnpostedAndNoticeOnlyEventsAreListed() {
        var presentation = BorrowPresentation()
        let rollback = RollbackReport(lane: .cc, restoredGeneration: 1, reason: .applyThrew, cause: nil)
        let ingest = presentation.ingest(
            Self.report(Self.steady, hold: .noCandidate, submitted: Self.submitted(.autoRolledBack(rollback))),
            now: Self.now)
        #expect(Set(Self.ids(ingest)) == ["borrowed.n1", "exhausted.n1", "refused.rolledBack.n1"])
        let exhaustedBanner = ingest.events.first { $0.notice.id == "exhausted.n1" }?.banner
        let listed = presentation.settle(ingest.events, unposted: [exhaustedBanner].compactMap { $0 }, now: Self.now)
        #expect(Set(listed.map(\.id)) == ["exhausted.n1", "refused.rolledBack.n1"])

        // 권한 전이면 모든 사건이 최근 알림에 간다.
        var before = BorrowPresentation()
        let all = before.ingest(Self.report(Self.steady), now: Self.now)
        #expect(before.settle(all.events, unposted: all.events.compactMap(\.banner), now: Self.now).map(\.id)
            == ["borrowed.n1"])
    }

    /// 일회성 항목은 60분 뒤 떨어지고, 조건 항목은 조건이 내려갈 때 떨어진다.
    @Test func oneShotsExpireAndConditionsFollowTheirCondition() {
        var presentation = BorrowPresentation()
        let first = presentation.ingest(Self.report(Self.steady, hold: .noCandidate), now: Self.now)
        let unposted = first.events.compactMap(\.banner)
        #expect(Set(presentation.settle(first.events, unposted: unposted, now: Self.now).map(\.id))
            == ["borrowed.n1", "exhausted.n1"])

        let later = Self.now.addingTimeInterval(BorrowPresentation.oneShotLifetime - 1)
        let held = presentation.ingest(Self.report(Self.steady, hold: .noCandidate), now: later)
        #expect(Set(presentation.settle(held.events, unposted: [], now: later).map(\.id))
            == ["borrowed.n1", "exhausted.n1"])

        let expired = Self.now.addingTimeInterval(BorrowPresentation.oneShotLifetime)
        let stillHeld = presentation.ingest(Self.report(Self.steady, hold: .noCandidate), now: expired)
        #expect(presentation.settle(stillHeld.events, unposted: [], now: expired).map(\.id) == ["exhausted.n1"])

        let released = presentation.ingest(Self.report(Self.steady), now: expired)
        #expect(presentation.settle(released.events, unposted: [], now: expired).isEmpty)
    }

    /// 목록은 다섯까지이고 조건 항목을 먼저, 그다음 최신 일회성 항목을 남긴다.
    @Test func listKeepsFiveWithConditionsFirst() {
        var presentation = BorrowPresentation()
        var listed: [MenuNotice] = []
        for index in 0..<6 {
            let at = Self.now.addingTimeInterval(TimeInterval(index * 60))
            let ingest = presentation.ingest(
                Self.report(.valid(Self.record(.borrowed(.steady), nonce: "n\(index)"))), now: at)
            listed = presentation.settle(ingest.events, unposted: ingest.events.compactMap(\.banner), now: at)
        }
        #expect(listed.map(\.id) == ["borrowed.n5", "borrowed.n4", "borrowed.n3", "borrowed.n2", "borrowed.n1"])

        let at = Self.now.addingTimeInterval(400)
        let corrupt = presentation.ingest(Self.report(.corrupt), now: at)
        listed = presentation.settle(corrupt.events, unposted: [], now: at)
        #expect(listed.count == BorrowPresentation.noticeLimit)
        #expect(listed.first?.id == BorrowPresentation.recordCorruptID)
        #expect(!listed.map(\.id).contains("borrowed.n1"))
    }

    // MARK: 표시 사상

    @Test func displayMapsPhases() {
        let cases: [(BorrowPhase, BorrowDisplay.Stage?)] = [
            (.none, nil), (.intent(.admit), .borrowing), (.intent(.empty), .borrowing),
            (.borrowed(.settle), .borrowed), (.borrowed(.steady), .borrowed),
            (.returning(.writeback), .returning), (.returning(.publish), .returning),
        ]
        for (phase, stage) in cases {
            let display = BorrowPresentation.display(Self.report(.valid(Self.record(phase))), now: Self.now)
            #expect(display?.stage == stage, "\(phase.stageName)")
        }
        #expect(BorrowPresentation.display(Self.report(.absent), now: Self.now) == nil)
        #expect(BorrowPresentation.display(Self.report(.corrupt), now: Self.now) == nil)
    }

    @Test func displayCarriesTheReportFields() {
        let report = Self.report(Self.steady, hold: .noCandidate,
                                 donorFiveHour: BorrowWindowReading(utilizationBP: 1_500, resetsAtEpoch: Self.epoch + 3600),
                                 publishOverdue: true, resetsAt: Self.epoch + 7200, resetWindow: .sevenDay)
        let display = BorrowPresentation.display(report, now: Self.now)
        #expect(display == BorrowDisplay(
            stage: .borrowed, donorID: "u3",
            donorFiveHour: .known(utilization: 0.15, resetsAtEpoch: TimeInterval(Self.epoch + 3600)),
            homeResetsAt: Self.now.addingTimeInterval(7200), homeResetWindow: .sevenDay,
            since: Self.now.addingTimeInterval(-600), exhausted: true, publishOverdue: true))

        let plain = BorrowPresentation.display(Self.report(Self.steady, resetsAt: Self.epoch + 60,
                                                           resetWindow: .fiveHour), now: Self.now)
        #expect(plain?.homeResetWindow == .fiveHour)
        #expect(plain?.exhausted == false)
        #expect(plain?.publishOverdue == false)
        #expect(BorrowPresentation.display(Self.report(Self.steady), now: Self.now)?.homeResetsAt == nil)
        #expect(BorrowPresentation.display(Self.report(Self.steady), now: Self.now)?.homeResetWindow == nil)
    }

    @Test func donorReadingIsUnknownElapsedOrKnown() {
        #expect(BorrowPresentation.donorReading(nil, now: Self.now).isUnknown)
        #expect(BorrowPresentation.donorReading(.unknown, now: Self.now).isUnknown)
        #expect(BorrowPresentation.donorReading(BorrowWindowReading(utilizationBP: 9_000, resetsAtEpoch: Self.epoch),
                                                now: Self.now) == .resetElapsed)
        #expect(BorrowPresentation.donorReading(BorrowWindowReading(utilizationBP: 9_000, resetsAtEpoch: nil),
                                                now: Self.now) == .known(utilization: 0.9, resetsAtEpoch: nil))
    }

    @Test func ingestPassesTheInteractiveID() {
        var presentation = BorrowPresentation()
        #expect(presentation.ingest(Self.report(.absent, interactive: "main"), now: Self.now).interactiveAccountID
            == "main")
        #expect(presentation.ingest(Self.report(.absent, interactive: nil), now: Self.now).interactiveAccountID == nil)
    }
}
