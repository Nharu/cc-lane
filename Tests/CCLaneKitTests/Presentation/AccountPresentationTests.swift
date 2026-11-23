import Testing
import Foundation
@testable import CCLaneKit

// 상단바 제목의 토막·링·색조와 글자, 드롭다운 서식(남은 시간·절대 시각·갱신 표지), 카드 순서,
// 접근성 문장. 전부 순수 함수라 시계와 달력을 고정해 잰다.
@Suite struct AccountPresentationTests {
    /// 2026-10-10(토) 14:00:00 KST.
    private static let now = Date(timeIntervalSince1970: 1_791_608_400)
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
        calendar.locale = Locale(identifier: "ko_KR")
        return calendar
    }()
    private static let locale24h = Locale(identifier: "en_GB")

    private static func at(_ hours: Double) -> Date { now.addingTimeInterval(hours * 3600) }

    private static func row(_ id: String, fiveHour: WindowReading, sevenDay: WindowReading = .unknown(.windowAbsent),
                            lanes: [String] = ["cc"], showsInMenuBar: Bool = true, monitorOnly: Bool = false,
                            exhaustedUntil: Double? = nil) -> AccountRow {
        AccountRow(id: id,
                   usage: AccountUsage(id: id, fiveHour: fiveHour, sevenDay: sevenDay,
                                       exhaustedUntilEpoch: exhaustedUntil, status: "allowed"),
                   isMonitorOnly: monitorOnly, showsInMenuBar: showsInMenuBar, lanes: lanes)
    }

    private static func borrow(_ stage: BorrowDisplay.Stage, donor: String = "u3",
                               donorFiveHour: WindowReading = .known(utilization: 0.15, resetsAtEpoch: nil),
                               homeResetsAt: Date? = at(1.5), window: BorrowDisplay.ResetWindow? = .fiveHour,
                               since: Date? = at(-0.5), exhausted: Bool = false, publishOverdue: Bool = false)
        -> BorrowDisplay
    {
        BorrowDisplay(stage: stage, donorID: donor, donorFiveHour: donorFiveHour, homeResetsAt: homeResetsAt,
                      homeResetWindow: window, since: since, exhausted: exhausted, publishOverdue: publishOverdue)
    }

    private static func title(rows: [AccountRow] = [row("cc", fiveHour: .known(utilization: 0.42, resetsAtEpoch: nil))],
                              borrow: BorrowDisplay? = nil, differentiate: Bool = false,
                              fits: @escaping (String) -> Bool = { _ in true }) -> MenuBarTitle {
        AccountPresentation.menuBarTitle(rows: rows, interactiveID: "cc", borrow: borrow, now: now,
                                         differentiateWithoutColor: differentiate, fits: fits, calendar: calendar)
    }

    // MARK: 단계

    @Test func tierBoundariesFollowTheTwoThresholds() {
        #expect(UsageTier(utilization: 0.6999) == .normal)
        #expect(UsageTier(utilization: 0.70) == .elevated)
        #expect(UsageTier(utilization: 0.8999) == .elevated)
        #expect(UsageTier(utilization: 0.90) == .critical)
        #expect(UsageTier(utilization: 1.04) == .critical)
        #expect(UsageTier.criticalUtilization == EngineState.warningUtilization)
    }

    // MARK: 리셋권 칸

    /// 보유가 있는 계정은 요약 줄과 배지를, 없는 계정은 빈 칸을. 기록을 읽지 못하면 모든 계정이 그 사실을.
    @Test func rowsCarryResetPassLineAndBadges() {
        let epoch = Int64(Self.now.timeIntervalSince1970)
        let soon = ResetPass(id: "rp-00000001", account: "a", kind: .fiveHour, expiresAtEpoch: epoch + 72_000,
                             addedAtEpoch: epoch - 100, usedAtEpoch: nil, note: nil)
        let later = ResetPass(id: "rp-00000002", account: "a", kind: .unknown, expiresAtEpoch: epoch + 864_000,
                              addedAtEpoch: epoch - 100, usedAtEpoch: nil, note: nil)
        let usage = UsageSnapshot(fileFailure: nil, accounts: [
            "a": AccountUsage(id: "a", fiveHour: .known(utilization: 0.85, resetsAtEpoch: Double(epoch + 10_800)),
                              sevenDay: .known(utilization: 0.5, resetsAtEpoch: Double(epoch + 432_000)),
                              exhaustedUntilEpoch: nil, status: nil),
            "b": AccountUsage(id: "b", fiveHour: .known(utilization: 0.1, resetsAtEpoch: nil),
                              sevenDay: .known(utilization: 0.1, resetsAtEpoch: nil),
                              exhaustedUntilEpoch: nil, status: nil),
        ])
        let rows = AccountPresentation.rows(usage: usage, config: .empty,
                                            resetPasses: .present(ResetPassRecord(passes: [later, soon])),
                                            now: epoch, calendar: Self.calendar)
        let a = rows.first { $0.id == "a" }
        #expect(a?.resetPassLine == "리셋권 2장 \u{00B7} 다음 만료 10/11 10:00 (D-1) \u{00B7} 5시간 초기화")
        #expect(a?.resetPassBadges == [.pressNow, .expiringSoon])
        #expect(a?.resetPassesHeld.map(\.id) == ["rp-00000001", "rp-00000002"])
        let b = rows.first { $0.id == "b" }
        #expect(b?.resetPassLine == nil)
        #expect(b?.resetPassBadges == [])

        let unreadable = AccountPresentation.rows(usage: usage, config: .empty,
                                                  resetPasses: .unreadable(reason: "x"), now: epoch)
        #expect(unreadable.allSatisfy { $0.resetPassLine == ResetPassPresentation.unreadableLine })
        #expect(unreadable.allSatisfy { $0.resetPassBadges.isEmpty && $0.resetPassesHeld.isEmpty })
        for read in [ResetPassRead.absent, nil] {
            let rows = AccountPresentation.rows(usage: usage, config: .empty, resetPasses: read, now: epoch)
            #expect(rows.allSatisfy { $0.resetPassLine == nil && $0.resetPassBadges.isEmpty })
        }
    }

    // MARK: 제목 — 차용 없음

    @Test func interactiveTitleShowsOnlyTheInteractiveFiveHourWindow() {
        let rows = [
            Self.row("cc", fiveHour: .known(utilization: 0.42, resetsAtEpoch: nil)),
            Self.row("u1", fiveHour: .known(utilization: 0.99, resetsAtEpoch: nil)),
        ]
        let title = Self.title(rows: rows)
        #expect(title.text == "42%")
        #expect(title.ring == .utilization(0.42))
        #expect(title.tone == .normal)
        #expect(title.prefix == nil)
        #expect(title.reset == nil)
        #expect(title.accessibilityLabel == "cc-lane, 대화형 cc 5시간 사용률 42퍼센트")
    }

    @Test func interactiveTitleUsesCapsuleForElevatedAndCritical() {
        let elevated = Self.title(rows: [Self.row("cc", fiveHour: .known(utilization: 0.71, resetsAtEpoch: nil))])
        #expect(elevated.text == "71%")
        #expect(elevated.ring == .utilization(0.71))
        #expect(elevated.tone == .elevated)
        #expect(elevated.accessibilityLabel.hasSuffix(", 경고"))

        let critical = Self.title(rows: [Self.row("cc", fiveHour: .known(utilization: 0.93, resetsAtEpoch: nil))])
        #expect(critical.text == "93%")
        #expect(critical.ring == .utilization(0.93))
        #expect(critical.tone == .critical)
        #expect(critical.accessibilityLabel.hasSuffix(", 위험"))
    }

    @Test func differentiateWithoutColorAppendsBangOnlyForCritical() {
        let critical = Self.title(rows: [Self.row("cc", fiveHour: .known(utilization: 0.93, resetsAtEpoch: nil))],
                                  differentiate: true)
        #expect(critical.text == "93% !")
        let elevated = Self.title(rows: [Self.row("cc", fiveHour: .known(utilization: 0.71, resetsAtEpoch: nil))],
                                  differentiate: true)
        #expect(elevated.text == "71%")
    }

    @Test func interactiveTitleUnknownResetElapsedAndMissingRow() {
        let unknown = Self.title(rows: [Self.row("cc", fiveHour: .unknown(.fileStale))])
        #expect(unknown.text == "?")
        #expect(unknown.ring == .unknown)
        #expect(unknown.tone == nil)
        #expect(unknown.accessibilityLabel == "cc-lane, 대화형 cc 사용률을 알 수 없음")

        let reset = Self.title(rows: [Self.row("cc", fiveHour: .resetElapsed)])
        #expect(reset.text == "리셋")
        #expect(reset.ring == .baseline)
        #expect(reset.tone == nil)

        let missing = Self.title(rows: [Self.row("u1", fiveHour: .known(utilization: 0.5, resetsAtEpoch: nil))])
        #expect(missing.text == "?")
        #expect(missing.ring == .unknown)
    }

    // MARK: 제목 — 차용

    @Test func borrowingTitleShowsEllipsisAndHomeReset() {
        let title = Self.title(borrow: Self.borrow(.borrowing))
        #expect(title.text == "cc\u{2192}u3 \u{2026} \u{00B7} 15:30")
        #expect(title.ring == .utilization(0.15))
        #expect(title.tone == .normal)
        #expect(title.prefix == "cc\u{2192}u3")
        #expect(title.value == "\u{2026}")
        #expect(title.reset == "15:30")
        #expect(title.accessibilityLabel == "cc-lane, cc 가 u3 를 빌리는 중, 홈 리셋 오늘 15시 30분")
    }

    @Test func borrowedTitleShowsDonorUtilizationAndHomeReset() {
        let normal = Self.title(borrow: Self.borrow(.borrowed))
        #expect(normal.text == "cc\u{2192}u3 15% \u{00B7} 15:30")
        #expect(normal.ring == .utilization(0.15))
        #expect(normal.tone == .normal)
        #expect(normal.value == "15%")
        #expect(normal.accessibilityLabel
            == "cc-lane, 차용 중, cc 가 u3 를 쓰는 중, 5시간 사용률 15퍼센트, 홈 리셋 오늘 15시 30분")

        let critical = Self.title(borrow: Self.borrow(.borrowed, donorFiveHour: .known(utilization: 0.96, resetsAtEpoch: nil)),
                                  differentiate: true)
        #expect(critical.text == "cc\u{2192}u3 96% ! \u{00B7} 15:30")
        #expect(critical.value == "96% !")
        #expect(critical.ring == .utilization(0.96))
        #expect(critical.tone == .critical)

        let unknown = Self.title(borrow: Self.borrow(.borrowed, donorFiveHour: .unknown(.accountAbsent)))
        #expect(unknown.text == "cc\u{2192}u3 ? \u{00B7} 15:30")
        #expect(unknown.ring == .unknown)
        #expect(unknown.tone == nil)

        let elapsed = Self.title(borrow: Self.borrow(.borrowed, donorFiveHour: .resetElapsed))
        #expect(elapsed.text == "cc\u{2192}u3 리셋 \u{00B7} 15:30")
        #expect(elapsed.ring == .baseline)
        #expect(elapsed.tone == nil)
    }

    @Test func borrowedTitleHomeResetUnknownAndPast() {
        let unknown = Self.title(borrow: Self.borrow(.borrowed, homeResetsAt: nil))
        #expect(unknown.text == "cc\u{2192}u3 15% \u{00B7} --:--")
        #expect(unknown.accessibilityLabel.hasSuffix("홈 리셋 시각 모름"))

        let past = Self.title(borrow: Self.borrow(.borrowed, homeResetsAt: Self.at(-0.25)))
        #expect(past.text == "cc\u{2192}u3 15% \u{00B7} 리셋됨")
        #expect(past.accessibilityLabel.hasSuffix("홈 리셋 지남"))
    }

    @Test func returningTitleAddsResetOnlyWhenInTheFuture() {
        let future = Self.title(borrow: Self.borrow(.returning))
        #expect(future.text == "cc\u{2190}u3 \u{2026} \u{00B7} 15:30")
        #expect(future.ring == .baseline)
        #expect(future.tone == nil)
        #expect(future.accessibilityLabel == "cc-lane, u3 를 cc 로 반환 중, 홈 리셋 오늘 15시 30분")

        let past = Self.title(borrow: Self.borrow(.returning, homeResetsAt: Self.at(-1)))
        #expect(past.text == "cc\u{2190}u3 \u{2026}")
        #expect(past.accessibilityLabel == "cc-lane, u3 를 cc 로 반환 중")

        let none = Self.title(borrow: Self.borrow(.returning, homeResetsAt: nil))
        #expect(none.text == "cc\u{2190}u3 \u{2026}")
    }

    @Test func returningOverdueIsAWarningCapsuleWithoutReset() {
        let title = Self.title(borrow: Self.borrow(.returning, publishOverdue: true))
        #expect(title.text == "cc\u{2190}u3 ! \u{00B7} 15:30")
        #expect(title.ring == .baseline)
        #expect(title.tone == .elevated)
        #expect(title.value == "!")
        #expect(title.accessibilityLabel == "cc-lane, u3 반환 발행이 확인되지 않음")
    }

    @Test func titleDropsWeekdayWhenItDoesNotFit() {
        let twoDays = Self.borrow(.borrowed, homeResetsAt: Self.at(48 + 2))
        let wide = Self.title(borrow: twoDays)
        #expect(wide.text == "cc\u{2192}u3 15% \u{00B7} 월 16:00")
        let narrow = Self.title(borrow: twoDays, fits: { !$0.contains("월 ") })
        #expect(narrow.text == "cc\u{2192}u3 15% \u{00B7} 16:00")
        // 요일을 떼도 안 맞으면 그 이상 줄이지 않는다 — 퍼센트와 화살표는 남는다.
        let stubborn = Self.title(borrow: twoDays, fits: { _ in false })
        #expect(stubborn.text == "cc\u{2192}u3 15% \u{00B7} 16:00")
    }

    @Test func longDonorIDIsMiddleTruncatedInTheTitleOnly() {
        #expect(AccountPresentation.abbreviatedDonorID("u3") == "u3")
        #expect(AccountPresentation.abbreviatedDonorID("abcdef") == "abcdef")
        #expect(AccountPresentation.abbreviatedDonorID("abcdefg") == "abc\u{2026}fg")
        let title = Self.title(borrow: Self.borrow(.borrowed, donor: "donor-long"))
        #expect(title.text.hasPrefix("cc\u{2192}don\u{2026}ng "))
        #expect(title.accessibilityLabel.contains("donor-long"))
    }

    // MARK: 리셋 시각 글자

    @Test func resetTextHasThreeFormsAndIsAlways24Hour() {
        let text = { (date: Date) in AccountPresentation.resetText(resetsAt: date, now: Self.now, calendar: Self.calendar) }
        #expect(text(Self.at(1.5)) == "15:30")
        #expect(text(Self.at(9.5)) == "23:30")
        #expect(text(Self.at(10.5)) == "일 00:30")
        #expect(text(Self.at(24 * 6 + 1)) == "금 15:00")
        #expect(text(Self.at(24 * 7 + 1)) == "10/17")
        #expect(AccountPresentation.resetText(resetsAt: Self.at(30), now: Self.now, calendar: Self.calendar,
                                              dropWeekday: true) == "20:00")
    }

    @Test func accessibilityResetTextForms() {
        let text = { (date: Date?) in AccountPresentation.accessibilityResetText(date, now: Self.now, calendar: Self.calendar) }
        #expect(text(Self.at(1.5)) == "오늘 15시 30분")
        #expect(text(Self.at(19)) == "일요일 9시 00분")
        #expect(text(Self.at(24 * 8)) == "10월 18일")
        #expect(text(nil) == "시각 모름")
        #expect(text(Self.at(-0.1)) == "지남")
    }

    // MARK: 드롭다운 서식

    @Test func countdownTextBoundaries() {
        let text = { (seconds: Double?) in
            AccountPresentation.countdownText(resetsAt: seconds.map(Self.now.addingTimeInterval), now: Self.now)
        }
        #expect(text(nil) == "\u{2014}")
        #expect(text(0) == "리셋됨")
        #expect(text(-5) == "리셋됨")
        #expect(text(59) == "1분 미만")
        #expect(text(60) == "1분 후")
        #expect(text(61) == "2분 후")
        #expect(text(3599) == "1시간 후")
        #expect(text(3600) == "1시간 후")
        #expect(text(4320) == "1시간 12분 후")
        #expect(text(86_399) == "1일 후")
        #expect(text(86_400) == "1일 후")
        #expect(text(3 * 86_400 + 4 * 3600) == "3일 4시간 후")
    }

    @Test func countdownTextForReadings() {
        #expect(AccountPresentation.countdownText(.resetElapsed, now: Self.now) == "리셋됨")
        #expect(AccountPresentation.countdownText(.unknown(.windowStale), now: Self.now) == "")
        #expect(AccountPresentation.countdownText(.known(utilization: 0.1, resetsAtEpoch: nil), now: Self.now) == "\u{2014}")
        let known = WindowReading.known(utilization: 0.1, resetsAtEpoch: Self.at(2).timeIntervalSince1970)
        #expect(AccountPresentation.countdownText(known, now: Self.now) == "2시간 후")
    }

    @Test func absoluteResetTextThreeForms() {
        let text = { (date: Date) in
            AccountPresentation.absoluteResetText(date, now: Self.now, calendar: Self.calendar, locale: Self.locale24h)
        }
        #expect(text(Self.at(1.5)) == "15:30")
        #expect(text(Self.at(10.5)) == "내일 00:30")
        #expect(text(Self.at(24 * 3 + 4)) == "10/13(화) 18:00")
    }

    @Test func updateMarkSwitchesToMinutesAgoAfterTwoMinutes() {
        let mark = { (age: Double?) in
            AccountPresentation.updateMark(lastTickAt: age.map { Self.now.addingTimeInterval(-$0) }, now: Self.now,
                                           calendar: Self.calendar, locale: Self.locale24h)
        }
        #expect(mark(nil) == nil)
        #expect(mark(30) == UpdateMark(text: "갱신 13:59", isStale: false))
        #expect(mark(120) == UpdateMark(text: "갱신 13:58", isStale: false))
        #expect(mark(121) == UpdateMark(text: "2분 전 갱신", isStale: true))
        #expect(mark(11 * 60) == UpdateMark(text: "11분 전 갱신", isStale: true))
    }

    @Test func homeResetLineForms() {
        let line = { (borrow: BorrowDisplay) in
            AccountPresentation.homeResetLine(borrow, now: Self.now, calendar: Self.calendar, locale: Self.locale24h)
        }
        #expect(line(Self.borrow(.borrowed)) == "홈 5시간 리셋 15:30 \u{00B7} 1시간 30분 후")
        #expect(line(Self.borrow(.borrowed, homeResetsAt: Self.at(24 * 3 + 4), window: .sevenDay))
            == "홈 주간 리셋 10/13(화) 18:00 \u{00B7} 3일 4시간 후")
        #expect(line(Self.borrow(.borrowed, window: nil)) == "홈 리셋 15:30 \u{00B7} 1시간 30분 후")
        #expect(line(Self.borrow(.borrowed, homeResetsAt: nil)) == "홈 리셋 시각 모름")
        #expect(line(Self.borrow(.borrowed, homeResetsAt: Self.at(-1))) == "홈 리셋됨 \u{00B7} 반환 조건을 기다립니다")
    }

    // MARK: 드롭다운 구조

    @Test func interactiveCardModeFollowsStage() {
        #expect(AccountPresentation.interactiveCardMode(borrow: nil) == .gauges)
        #expect(AccountPresentation.interactiveCardMode(borrow: Self.borrow(.borrowing)) == .borrowed(donorID: "u3"))
        #expect(AccountPresentation.interactiveCardMode(borrow: Self.borrow(.borrowed)) == .borrowed(donorID: "u3"))
        #expect(AccountPresentation.interactiveCardMode(borrow: Self.borrow(.returning)) == .returning(donorID: "u3"))
    }

    private static let roster = [
        row("cc", fiveHour: .known(utilization: 0.4, resetsAtEpoch: nil)),
        row("m1", fiveHour: .unknown(.accountAbsent), lanes: [], monitorOnly: true),
        row("u1", fiveHour: .known(utilization: 1.0, resetsAtEpoch: nil), lanes: ["cci"]),
        row("u2", fiveHour: .known(utilization: 0.1, resetsAtEpoch: nil), lanes: ["cci"], showsInMenuBar: false),
        row("u3", fiveHour: .known(utilization: 0.2, resetsAtEpoch: nil), lanes: ["cci"], showsInMenuBar: false),
    ]

    @Test func orderedRowsExcludeInteractiveAndHiddenAndPinTheDonor() {
        let plain = AccountPresentation.orderedAccountRows(rows: Self.roster, interactiveID: "cc", borrow: nil)
        #expect(plain.map(\.id) == ["m1", "u1"])
        #expect(AccountPresentation.hiddenCount(rows: Self.roster, interactiveID: "cc", borrow: nil) == 2)

        let borrowed = AccountPresentation.orderedAccountRows(rows: Self.roster, interactiveID: "cc",
                                                              borrow: Self.borrow(.borrowed))
        #expect(borrowed.map(\.id) == ["u3", "m1", "u1"])
        #expect(AccountPresentation.hiddenCount(rows: Self.roster, interactiveID: "cc", borrow: Self.borrow(.borrowed)) == 1)

        let donorMissing = AccountPresentation.orderedAccountRows(rows: Self.roster, interactiveID: "cc",
                                                                  borrow: Self.borrow(.borrowed, donor: "ghost"))
        #expect(donorMissing.map(\.id) == ["m1", "u1"])
        #expect(AccountPresentation.donorRow(rows: Self.roster, borrow: Self.borrow(.borrowed, donor: "ghost")) == nil)
    }

    /// 정렬 기준마다 값이 갈리는 명단. a2·a5 는 5시간 사용률이, a1·a2 는 주간 사용률이, a2·a7 은 주간 리셋
    /// 시각이 같다. a3 는 두 창 모두 리셋이 지났고, a4 는 5시간 창이 없고 주간 리셋 시각을 모르며, a5 는 주간
    /// 판독 불명, a6 는 5시간 사용률이 1 을 넘는다. 대화형 cc 와 토글이 꺼진 hid 는 빠진다.
    private static let sortRoster: [AccountRow] = {
        func known(_ utilization: Double, resetIn hours: Double? = nil) -> WindowReading {
            .known(utilization: utilization, resetsAtEpoch: hours.map { at($0).timeIntervalSince1970 })
        }
        return [
            row("a1", fiveHour: known(0.5), sevenDay: known(0.3, resetIn: 30)),
            row("a2", fiveHour: known(0.2), sevenDay: known(0.3, resetIn: 10)),
            row("a3", fiveHour: .resetElapsed, sevenDay: .resetElapsed),
            row("a4", fiveHour: .unknown(.windowAbsent), sevenDay: known(0.9)),
            row("a5", fiveHour: known(0.2), sevenDay: .unknown(.windowStale)),
            row("a6", fiveHour: known(1.2), sevenDay: known(0.1, resetIn: 50)),
            row("a7", fiveHour: .unknown(.windowStale), sevenDay: known(0.5, resetIn: 10)),
            row("cc", fiveHour: known(0.0), sevenDay: known(0.0, resetIn: 1)),
            row("hid", fiveHour: known(0.0), sevenDay: known(0.0, resetIn: 1), showsInMenuBar: false),
        ]
    }()

    @Test(arguments: [
        (AccountSortOrder.id, ["a1", "a2", "a3", "a4", "a5", "a6", "a7"]),
        (.fiveHourRoom, ["a3", "a2", "a5", "a1", "a6", "a4", "a7"]),
        (.weeklyResetSoon, ["a2", "a7", "a1", "a6", "a3", "a4", "a5"]),
        (.weeklyRoom, ["a3", "a6", "a1", "a2", "a7", "a4", "a5"]),
    ])
    func orderedRowsFollowTheSortOrder(order: AccountSortOrder, expected: [String]) {
        let ordered = AccountPresentation.orderedAccountRows(rows: Self.sortRoster, interactiveID: "cc", borrow: nil,
                                                             sort: order)
        #expect(ordered.map(\.id) == expected)
        #expect(AccountPresentation.hiddenCount(rows: Self.sortRoster, interactiveID: "cc", borrow: nil) == 1)
    }

    /// 기증자는 기준상 맨 뒤에 올 값이어도 맨 앞이고, 나머지는 그 기준대로다.
    @Test(arguments: AccountSortOrder.allCases)
    func donorStaysFirstUnderEverySortOrder(order: AccountSortOrder) {
        let borrow = Self.borrow(.borrowed, donor: "a7")
        let ordered = AccountPresentation.orderedAccountRows(rows: Self.sortRoster, interactiveID: "cc", borrow: borrow,
                                                             sort: order)
        let plain = AccountPresentation.orderedAccountRows(rows: Self.sortRoster, interactiveID: "cc", borrow: nil,
                                                           sort: order)
        #expect(ordered.map(\.id) == ["a7"] + plain.map(\.id).filter { $0 != "a7" })
        #expect(!ordered.contains { $0.id == "cc" || $0.id == "hid" })

        let hiddenDonor = Self.borrow(.borrowed, donor: "hid")
        let withHidden = AccountPresentation.orderedAccountRows(rows: Self.sortRoster, interactiveID: "cc",
                                                                borrow: hiddenDonor, sort: order)
        #expect(withHidden.map(\.id) == ["hid"] + plain.map(\.id))
    }

    /// `.id` 는 기준을 넘기지 않은 순서와 같다.
    @Test func idSortMatchesTheDefaultOrder() {
        let plain = AccountPresentation.orderedAccountRows(rows: Self.roster, interactiveID: "cc", borrow: nil, sort: .id)
        #expect(plain.map(\.id) == ["m1", "u1"])
        let borrowed = AccountPresentation.orderedAccountRows(rows: Self.roster, interactiveID: "cc",
                                                              borrow: Self.borrow(.borrowed), sort: .id)
        #expect(borrowed.map(\.id) == ["u3", "m1", "u1"])
    }

    @Test func accountSectionTitleNamesTheSortOrder() {
        #expect(AccountSortOrder.allCases.map(AccountPresentation.accountSectionTitle) == [
            "계정", "계정 \u{00B7} 5시간 여유순", "계정 \u{00B7} 주간 리셋 임박순", "계정 \u{00B7} 주간 여유순",
        ])
        #expect(AccountSortOrder.allCases.map(\.menuTitle) == ["id 순", "5시간 여유 큰 순", "주간 리셋 임박 순", "주간 여유 큰 순"])
        #expect(AccountSortOrder.allCases.map(\.rawValue) == ["id", "fiveHourRoom", "weeklyResetSoon", "weeklyRoom"])
    }

    @Test func interactiveRowAndDefaultID() {
        #expect(AccountPresentation.defaultInteractiveAccountID == "cc")
        #expect(AccountPresentation.interactiveRow(rows: Self.roster, interactiveID: "cc")?.id == "cc")
        #expect(AccountPresentation.interactiveRow(rows: Self.roster, interactiveID: "zz") == nil)
    }

    // MARK: 드롭다운 접근성

    @Test func accountCardAccessibilitySentence() {
        let row = Self.row("u1",
                           fiveHour: .known(utilization: 0.68, resetsAtEpoch: Self.at(1.2).timeIntervalSince1970),
                           sevenDay: .known(utilization: 0.31, resetsAtEpoch: Self.at(24 * 3 + 4).timeIntervalSince1970),
                           lanes: ["lane-a", "lane-b"])
        let label = AccountPresentation.accountCardAccessibilityLabel(row: row, now: Self.now, calendar: Self.calendar)
        #expect(label == "u1, 레인 lane-a, lane-b. 5시간 68퍼센트, 1시간 12분 후 리셋, 15시 12분. 주간 31퍼센트, 3일 4시간 후 리셋, 화요일 18시 00분.")

        let unknown = Self.row("u2", fiveHour: .unknown(.windowStale), sevenDay: .resetElapsed, lanes: [], monitorOnly: true)
        #expect(AccountPresentation.accountCardAccessibilityLabel(row: unknown, now: Self.now, calendar: Self.calendar)
            == "u2, 모니터 전용. 5시간 사용률 알 수 없음. 주간 창 리셋됨.")

        let donor = AccountPresentation.accountCardAccessibilityLabel(
            row: unknown, now: Self.now, donorDescription: "cc 가 빌려 쓰는 중", calendar: Self.calendar)
        #expect(donor.hasPrefix("u2, 기증 중, cc 가 빌려 쓰는 중, 모니터 전용."))
    }

    @Test func interactiveCardAccessibilitySentence() {
        #expect(AccountPresentation.interactiveCardAccessibilityLabel(interactiveID: "cc", mode: .gauges) == nil)
        #expect(AccountPresentation.interactiveCardAccessibilityLabel(interactiveID: "cc", mode: .borrowed(donorID: "u3"))
            == "대화형 cc, 차용 중, u3 계정으로 동작, 사용량은 u3 카드")
        #expect(AccountPresentation.interactiveCardAccessibilityLabel(interactiveID: "cc", mode: .returning(donorID: "u3"))
            == "대화형 cc, 반환 중")
    }

    @Test func donorDescriptionFollowsStage() {
        #expect(AccountPresentation.donorDescription(Self.borrow(.borrowing)) == "cc 가 빌려 쓰는 중")
        #expect(AccountPresentation.donorDescription(Self.borrow(.borrowed)) == "cc 가 빌려 쓰는 중")
        #expect(AccountPresentation.donorDescription(Self.borrow(.returning)) == "cc 가 돌려주는 중")
    }

    // MARK: 대여 상태

    private static func lendingUsage(_ lending: LendingReading?,
                                     fiveHour: WindowReading = .known(utilization: 0.1234, resetsAtEpoch: nil))
        -> AccountUsage
    {
        AccountUsage(id: "cc", fiveHour: fiveHour, sevenDay: .unknown(.windowAbsent), exhaustedUntilEpoch: nil,
                     status: "allowed", lending: lending)
    }

    private static func lending(state: LendingReading.State = .closed, reason: String? = "history-short",
                                mode: String? = "auto", untilEpoch: Double? = nil, pWaived: Bool? = false,
                                keepBp: Double? = 2300, rateSource: String? = "short",
                                tripUntilEpoch: Double? = nil) -> LendingReading {
        let nowEpoch = now.timeIntervalSince1970
        return LendingReading(state: state, reason: reason, mode: mode, untilEpoch: untilEpoch, pWaived: pWaived,
                              evaluatedAtEpoch: nowEpoch - 30, resetsAtEpoch: nowEpoch + 86_400, keepBp: keepBp,
                              ceilingBp: 7700, lendableBp: 3200, rateBpPerHour: 40, rateSource: rateSource,
                              pBp: 800, mBp: 1500, netArmed: true, donorReady: true, lentLive: 1,
                              tripUntilEpoch: tripUntilEpoch)
    }

    private static func lendingTexts(_ usage: AccountUsage) -> [String] {
        AccountPresentation.lendingLines(usage: usage, now: now, calendar: calendar, locale: locale24h).map(\.text)
    }

    /// 결정이 없으면 닫힘 한 줄이다.
    @Test func lendingWithoutDecisionIsClosed() {
        let lines = AccountPresentation.lendingLines(usage: Self.lendingUsage(nil), now: Self.now,
                                                     calendar: Self.calendar, locale: Self.locale24h)
        #expect(lines == [LendingLine(text: "대여 닫힘(결정 없음)")])
    }

    @Test func closedLendingShowsFirstFailingConditionAndParts() {
        #expect(Self.lendingTexts(Self.lendingUsage(Self.lending())) == [
            "대여 닫힘 · history-short · auto",
            "keep 2300 bp = P 800 + M 1500 (r 40 bp/h · short) · 상한 7700 · 빌려 줄 양 3200",
            "5시간 1234 bp / 상한 5000",
            "대여 임대 1",
            "덮어쓰기 없음(auto)",
            "net_armed true · donor_ready true",
        ])
    }

    /// 강제 열기는 기한을 보이고, P 가 면제됐으면 경고 줄이 붙는다.
    @Test func forcedOpenShowsDeadlineAndWaiverWarning() {
        let usage = Self.lendingUsage(Self.lending(state: .open, reason: nil, mode: "open",
                                                   untilEpoch: Self.at(1).timeIntervalSince1970, pWaived: true))
        let lines = AccountPresentation.lendingLines(usage: usage, now: Self.now, calendar: Self.calendar,
                                                     locale: Self.locale24h)
        #expect(lines.first == LendingLine(text: "대여 열림 · open"))
        #expect(lines.contains(LendingLine(text: "덮어쓰기 open · 15:00 까지")))
        #expect(lines.last == LendingLine(text: "남은 주간 사람 사용분이 예약되어 있지 않다", isWarning: true))
        #expect(lines.filter(\.isWarning).count == 1)
    }

    @Test func closeOverrideAndTripWireLines() {
        let texts = Self.lendingTexts(Self.lendingUsage(Self.lending(
            reason: "override-close", mode: "close", tripUntilEpoch: Self.at(26).timeIntervalSince1970)))
        #expect(texts.first == "대여 닫힘 · override-close · close")
        #expect(texts.contains("덮어쓰기 close"))
        #expect(texts.last == "트립와이어 내일 16:00 까지 닫힘")
    }

    /// 빠진 칸은 `-` 이고, 5시간 판독을 모르면 u5 도 `-` 다.
    @Test func missingLendingFieldsShowDash() {
        let usage = Self.lendingUsage(Self.lending(state: .open, reason: nil, mode: nil, pWaived: nil, keepBp: nil,
                                                   rateSource: nil),
                                      fiveHour: .unknown(.windowStale))
        #expect(Self.lendingTexts(usage) == [
            "대여 열림 · -",
            "keep - bp = P 800 + M 1500 (r 40 bp/h · -) · 상한 7700 · 빌려 줄 양 3200",
            "5시간 - bp / 상한 5000",
            "대여 임대 1",
            "덮어쓰기 없음(auto)",
            "net_armed true · donor_ready true",
        ])
    }

    @Test func lendingCapMatchesPolicy() {
        #expect(Int64(AccountPresentation.lendingFiveHourCapBp) == LendingPolicyConfig.fiveHourCapBp)
        for utilization in [0.0, 0.1234, 0.29, 0.5, 0.57, 1.37] {
            #expect(AccountPresentation.lendingBasisPoints(utilization) == LendingPolicy.basisPoints(utilization),
                    "\(utilization)")
        }
    }

    /// 같은 `lending` 바이트를 앱 판독기와 `cc-lane lending status` 의 줄 생성에 함께 넣으면 같은 값을 보인다.
    @Test func lendingLinesMatchTheCLIStatus() throws {
        let nowEpoch = Int64(Self.now.timeIntervalSince1970)
        let objects = [
            "{\"state\": \"closed\", \"reason\": \"five-hour-cap\", \"mode\": \"open\", \"until_epoch\": \(nowEpoch + 3600), "
                + "\"p_waived\": true, \"evaluated_at_epoch\": \(nowEpoch - 30), \"resets_at_epoch\": \(nowEpoch + 36_000), "
                + "\"keep_bp\": 1500, \"ceiling_bp\": 8500, \"lendable_bp\": 4000, \"rate_bp_per_h\": 50, "
                + "\"rate_source\": \"floor\", \"p_bp\": 0, \"m_bp\": 1500, \"net_armed\": false, \"donor_ready\": true, "
                + "\"lent_live\": 2, \"trip_until_epoch\": \(nowEpoch + 7200)}",
            "{\"state\": \"open\", \"reason\": null, \"mode\": \"auto\", \"until_epoch\": null, \"p_waived\": false, "
                + "\"evaluated_at_epoch\": \(nowEpoch - 30), \"resets_at_epoch\": null, \"keep_bp\": 2300, "
                + "\"ceiling_bp\": 7700, \"lendable_bp\": 3200, \"rate_bp_per_h\": 40, \"rate_source\": null, "
                + "\"p_bp\": 800, \"m_bp\": 1500, \"net_armed\": true, \"donor_ready\": true, \"lent_live\": 0, "
                + "\"trip_until_epoch\": null}",
        ]
        for object in objects {
            let text = "{\"schema\": \"cc-lane-usage v1\", \"written_at_epoch\": \(nowEpoch - 10), "
                + "\"publish_interval_s\": 60, \"accounts\": [{\"id\": \"cc\", \"windows\": {\"five_hour\": "
                + "{\"utilization\": 0.4321, \"resets_at_epoch\": \(nowEpoch + 3600), "
                + "\"observed_at_epoch\": \(nowEpoch - 60), \"source\": \"tracker\"}, \"seven_day\": null}, "
                + "\"lending\": \(object)}]}"
            let data = Data(text.utf8)

            let usage = UsageSnapshotReader.decode(data, now: Self.now).usage(for: "cc")
            let reading = try #require(usage.lending)
            let app = AccountPresentation.lendingLines(usage: usage, now: Self.now, calendar: Self.calendar,
                                                       locale: Self.locale24h)

            guard case .object(let root) = try CanonJSON.parse(data),
                  case .present(.array(let accounts)) = root.get("accounts"),
                  case .object(let row)? = accounts.first,
                  case .present(.object(let lending)) = row.get("lending")
            else { Issue.record("CLI 쪽 판독 실패"); continue }
            let utilization = try #require(usage.fiveHour.knownUtilization)
            let cli = LendingCommandCore.statusLines(lending, fiveHourUtilization: utilization, account: "cc")

            let pairs: [(String, String)] = [
                ("keep_bp", AccountPresentation.lendingToken(reading.keepBp)),
                ("p_bp", AccountPresentation.lendingToken(reading.pBp)),
                ("m_bp", AccountPresentation.lendingToken(reading.mBp)),
                ("rate_bp_per_h", AccountPresentation.lendingToken(reading.rateBpPerHour)),
                ("rate_source", AccountPresentation.lendingToken(reading.rateSource)),
                ("ceiling_bp", AccountPresentation.lendingToken(reading.ceilingBp)),
                ("lendable_bp", AccountPresentation.lendingToken(reading.lendableBp)),
                ("lent_live", AccountPresentation.lendingToken(reading.lentLive)),
                ("net_armed", AccountPresentation.lendingToken(reading.netArmed)),
                ("donor_ready", AccountPresentation.lendingToken(reading.donorReady)),
                ("reason", AccountPresentation.lendingToken(reading.reason)),
                ("mode", AccountPresentation.lendingToken(reading.mode)),
            ]
            for (key, appValue) in pairs {
                #expect(LendingCommandCore.token(lending.get(key)) == appValue, "\(key)")
            }

            let keep = "keep \(pairs[0].1) bp = P \(pairs[1].1) + M \(pairs[2].1) (r \(pairs[3].1) bp/h · \(pairs[4].1))"
                + " · 상한 \(pairs[5].1) · 빌려 줄 양 \(pairs[6].1)"
            #expect(app.map(\.text).contains(keep))
            #expect(cli.contains("keep: \(pairs[0].1) bp = P \(pairs[1].1) + M \(pairs[2].1) (r=\(pairs[3].1) bp/h"
                + " source=\(pairs[4].1)) ceiling=\(pairs[5].1) lendable=\(pairs[6].1)"))
            let u5 = String(LendingPolicy.basisPoints(utilization))
            #expect(app.map(\.text).contains("5시간 \(u5) bp / 상한 5000"))
            #expect(cli.contains("5시간: u5=\(u5) bp / 상한 \(LendingPolicyConfig.fiveHourCapBp)"))
            #expect(app.map(\.text).contains("대여 임대 \(pairs[7].1)"))
            #expect(cli.contains("대여 임대: lent_live=\(pairs[7].1)"))
            #expect(app.map(\.text).contains("net_armed \(pairs[8].1) · donor_ready \(pairs[9].1)"))
            #expect(cli.contains("net_armed=\(pairs[8].1) donor_ready=\(pairs[9].1)"))
            #expect(app.contains(where: \.isWarning) == cli.contains(LendingCommandCore.pWaivedWarning))
            #expect(app.contains { $0.text.hasPrefix("트립와이어 ") }
                    == !cli.contains("트립와이어: trip_until_epoch=-"))
        }
    }

    // MARK: 디버그 픽스처

#if DEBUG
    @Test func fixtureParsingAcceptsOnlyKnownScenes() {
        #expect(MenuFixture.parse(["app", "-ccLaneMenuFixture", "borrowed"]) == .borrowed)
        #expect(MenuFixture.parse(["app", "-ccLaneMenuFixture", "nope"]) == nil)
        #expect(MenuFixture.parse(["app", "-ccLaneMenuFixture"]) == nil)
        #expect(MenuFixture.parse(["app"]) == nil)
        #expect(MenuFixture.parse([]) == nil)
    }

    @Test func everyFixtureSceneProducesATitle() {
        for fixture in MenuFixture.allCases {
            let scene = fixture.scene(now: Self.now)
            let rows = AccountPresentation.rows(usage: scene.usage, config: scene.config)
            let title = AccountPresentation.menuBarTitle(rows: rows, interactiveID: scene.interactiveAccountID,
                                                         borrow: scene.borrow, now: Self.now,
                                                         differentiateWithoutColor: false, fits: { _ in true },
                                                         calendar: Self.calendar)
            #expect(!title.text.isEmpty, "\(fixture)")
            #expect(!title.accessibilityLabel.isEmpty, "\(fixture)")
        }
    }
#endif
}
