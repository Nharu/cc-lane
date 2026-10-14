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
