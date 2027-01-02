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
                            showsInMenuBar: Bool = true, role: AccountRole? = nil,
                            exhaustedUntil: Double? = nil, unlimited: Bool = false,
                            limit: FiveHourLimitReading? = nil,
                            collection: CollectionReading.State? = nil) -> AccountRow {
        AccountRow(id: id,
                   usage: AccountUsage(id: id, fiveHour: fiveHour, sevenDay: sevenDay,
                                       exhaustedUntilEpoch: exhaustedUntil, status: "allowed",
                                       fiveHourLimit: unlimited ? .unlimited : limit,
                                       collection: collection.map {
                                           CollectionReading(state: $0, reason: nil, attemptedAtEpoch: nil,
                                                             succeededAtEpoch: nil)
                                       }),
                   showsInMenuBar: showsInMenuBar, role: role)
    }

    private let trash = FixtureTrash()

    /// 인벤토리 문서 하나를 임시 홈에 쓰고 틱과 같은 판독으로 계정 목록을 돌려받는다. `accounts` 는 픽스처의 계정
    /// 디렉터리 이름을 받아 ``InventoryFixture/account(_:_:reserved:unattended:lending:publishOnly:fiveHourLimit:)``
    /// 조각을 만든다.
    private func inventory(_ accounts: (InventoryFixture) -> [String]) throws -> [InventoryAccount] {
        let fixture = try InventoryFixture(trash: trash)
        try fixture.write(InventoryFixture.document(accounts(fixture)))
        return try #require(TickWork.inventoryAccounts(fixture.environment))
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

    /// cc-cmds 가 없는 기기에서 다음 만료 리셋권의 종류를 모르면 요약 줄은 라우터 꼬리 없이 `· 모름` 으로 끝난다.
    /// 배지와 보유 목록은 판정과 무관하다.
    @Test func rowsWithoutCCCmdsDropTheRouterTail() {
        let epoch = Int64(Self.now.timeIntervalSince1970)
        let pass = ResetPass(id: "rp-00000003", account: "a", kind: .unknown, expiresAtEpoch: epoch + 72_000,
                             addedAtEpoch: epoch - 100, usedAtEpoch: nil, note: nil)
        let usage = UsageSnapshot(fileFailure: nil, accounts: [
            "a": AccountUsage(id: "a", fiveHour: .known(utilization: 0.1, resetsAtEpoch: nil),
                              sevenDay: .known(utilization: 0.1, resetsAtEpoch: nil),
                              exhaustedUntilEpoch: nil, status: nil),
        ])
        let read = ResetPassRead.present(ResetPassRecord(passes: [pass]))
        let absent = AccountPresentation.rows(usage: usage, config: .empty, resetPasses: read, now: epoch,
                                              calendar: Self.calendar, ccCmds: .absent).first { $0.id == "a" }
        let present = AccountPresentation.rows(usage: usage, config: .empty, resetPasses: read, now: epoch,
                                               calendar: Self.calendar, ccCmds: .present).first { $0.id == "a" }
        #expect(absent?.resetPassLine == "리셋권 1장 \u{00B7} 다음 만료 10/11 10:00 (D-1) \u{00B7} 모름")
        #expect(present?.resetPassLine == "리셋권 1장 \u{00B7} 다음 만료 10/11 10:00 (D-1) \u{00B7} 모름(라우터 미반영)")
        #expect(absent?.resetPassBadges == present?.resetPassBadges)
        #expect(absent?.resetPassesHeld.map(\.id) == present?.resetPassesHeld.map(\.id))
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

    /// 대화형 계정이 5시간 한도 없음이면 값·링·단계·접근성 문장이 주간 판독을 따른다.
    @Test func interactiveTitleFollowsTheWeekWhenFiveHourIsUnlimited() {
        func unlimited(_ sevenDay: WindowReading) -> MenuBarTitle {
            Self.title(rows: [Self.row("cc", fiveHour: .known(utilization: 0, resetsAtEpoch: nil), sevenDay: sevenDay,
                                       unlimited: true)])
        }
        let normal = unlimited(.known(utilization: 0.61, resetsAtEpoch: nil))
        #expect(normal.text == "61%")
        #expect(normal.ring == .utilization(0.61))
        #expect(normal.tone == .normal)
        #expect(normal.accessibilityLabel == "cc-lane, 대화형 cc 주간 사용률 61퍼센트")

        let elevated = unlimited(.known(utilization: 0.78, resetsAtEpoch: nil))
        #expect(elevated.tone == .elevated)
        #expect(elevated.accessibilityLabel == "cc-lane, 대화형 cc 주간 사용률 78퍼센트, 경고")

        let reset = unlimited(.resetElapsed)
        #expect(reset.text == "리셋")
        #expect(reset.ring == .baseline)
        #expect(reset.accessibilityLabel == "cc-lane, 대화형 cc 주간 창 리셋됨")

        let unknown = unlimited(.unknown(.windowStale))
        #expect(unknown.text == "?")
        #expect(unknown.accessibilityLabel == "cc-lane, 대화형 cc 사용률을 알 수 없음")

        // 한도가 있으면(기본값) 주간이 아무리 높아도 5시간을 그린다.
        let limited = Self.title(rows: [Self.row("cc", fiveHour: .known(utilization: 0.42, resetsAtEpoch: nil),
                                                 sevenDay: .known(utilization: 0.95, resetsAtEpoch: nil))])
        #expect(limited.text == "42%")
        #expect(limited.accessibilityLabel == "cc-lane, 대화형 cc 5시간 사용률 42퍼센트")
    }

    // MARK: 제목 — 차용

    @Test func borrowingTitleShowsEllipsisAndHomeReset() {
        let title = Self.title(borrow: Self.borrow(.borrowing))
        #expect(title.text == "cc\u{2192}u3 \u{2026}  15:30")
        #expect(title.ring == .utilization(0.15))
        #expect(title.tone == .normal)
        #expect(title.prefix == "cc\u{2192}u3")
        #expect(title.value == "\u{2026}")
        #expect(title.reset == "15:30")
        #expect(title.accessibilityLabel == "cc-lane, cc 가 u3 를 빌리는 중, 홈 리셋 오늘 15시 30분")
    }

    @Test func borrowedTitleShowsDonorUtilizationAndHomeReset() {
        let normal = Self.title(borrow: Self.borrow(.borrowed))
        #expect(normal.text == "cc\u{2192}u3 15%  15:30")
        #expect(normal.ring == .utilization(0.15))
        #expect(normal.tone == .normal)
        #expect(normal.value == "15%")
        #expect(normal.accessibilityLabel
            == "cc-lane, 차용 중, cc 가 u3 를 쓰는 중, 5시간 사용률 15퍼센트, 홈 리셋 오늘 15시 30분")

        let critical = Self.title(borrow: Self.borrow(.borrowed, donorFiveHour: .known(utilization: 0.96, resetsAtEpoch: nil)),
                                  differentiate: true)
        #expect(critical.text == "cc\u{2192}u3 96% !  15:30")
        #expect(critical.value == "96% !")
        #expect(critical.ring == .utilization(0.96))
        #expect(critical.tone == .critical)

        let unknown = Self.title(borrow: Self.borrow(.borrowed, donorFiveHour: .unknown(.accountAbsent)))
        #expect(unknown.text == "cc\u{2192}u3 ?  15:30")
        #expect(unknown.ring == .unknown)
        #expect(unknown.tone == nil)

        let elapsed = Self.title(borrow: Self.borrow(.borrowed, donorFiveHour: .resetElapsed))
        #expect(elapsed.text == "cc\u{2192}u3 리셋  15:30")
        #expect(elapsed.ring == .baseline)
        #expect(elapsed.tone == nil)
    }

    /// 기증자 행이 5시간 한도 없음이면 그 행의 주간 판독을, 한도가 있거나 행이 없으면 차용 표시의 5시간 판독을 쓴다.
    @Test func borrowTitleFollowsTheDonorRowLimit() {
        let interactive = Self.row("cc", fiveHour: .known(utilization: 0.42, resetsAtEpoch: nil))
        let unlimitedDonor = Self.row("u3", fiveHour: .known(utilization: 0, resetsAtEpoch: nil),
                                      sevenDay: .known(utilization: 0.93, resetsAtEpoch: nil), unlimited: true)
        let borrowed = Self.title(rows: [interactive, unlimitedDonor], borrow: Self.borrow(.borrowed))
        #expect(borrowed.text == "cc\u{2192}u3 93%  15:30")
        #expect(borrowed.ring == .utilization(0.93))
        #expect(borrowed.tone == .critical)
        #expect(borrowed.accessibilityLabel
            == "cc-lane, 차용 중, cc 가 u3 를 쓰는 중, 주간 사용률 93퍼센트, 홈 리셋 오늘 15시 30분")

        let borrowing = Self.title(rows: [interactive, unlimitedDonor], borrow: Self.borrow(.borrowing))
        #expect(borrowing.ring == .utilization(0.93))
        #expect(borrowing.tone == .critical)

        let resetDonor = Self.row("u3", fiveHour: .known(utilization: 0, resetsAtEpoch: nil), sevenDay: .resetElapsed,
                                  unlimited: true)
        let reset = Self.title(rows: [interactive, resetDonor], borrow: Self.borrow(.borrowed))
        #expect(reset.accessibilityLabel == "cc-lane, 차용 중, cc 가 u3 를 쓰는 중, 주간 창 리셋됨, 홈 리셋 오늘 15시 30분")

        let limitedDonor = Self.row("u3", fiveHour: .known(utilization: 0.5, resetsAtEpoch: nil),
                                    sevenDay: .known(utilization: 0.93, resetsAtEpoch: nil))
        let limited = Self.title(rows: [interactive, limitedDonor], borrow: Self.borrow(.borrowed))
        #expect(limited.value == "15%")
        #expect(limited.accessibilityLabel.contains("5시간 사용률 15퍼센트"))

        let missing = Self.title(rows: [interactive], borrow: Self.borrow(.borrowed))
        #expect(missing.value == "15%")
        #expect(missing.ring == .utilization(0.15))

        // 반환 중은 기증자 사용률을 그리지 않아 한도와 무관하다.
        let returning = Self.title(rows: [interactive, unlimitedDonor], borrow: Self.borrow(.returning))
        #expect(returning.text == "cc\u{2190}u3 \u{2026}  15:30")
        #expect(returning.ring == .baseline)
    }

    @Test func borrowedTitleHomeResetUnknownAndPast() {
        let unknown = Self.title(borrow: Self.borrow(.borrowed, homeResetsAt: nil))
        #expect(unknown.text == "cc\u{2192}u3 15%  --:--")
        #expect(unknown.accessibilityLabel.hasSuffix("홈 리셋 시각 모름"))

        let past = Self.title(borrow: Self.borrow(.borrowed, homeResetsAt: Self.at(-0.25)))
        #expect(past.text == "cc\u{2192}u3 15%  리셋됨")
        #expect(past.accessibilityLabel.hasSuffix("홈 리셋 지남"))
    }

    @Test func returningTitleAddsResetOnlyWhenInTheFuture() {
        let future = Self.title(borrow: Self.borrow(.returning))
        #expect(future.text == "cc\u{2190}u3 \u{2026}  15:30")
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
        #expect(title.text == "cc\u{2190}u3 !  15:30")
        #expect(title.ring == .baseline)
        #expect(title.tone == .elevated)
        #expect(title.value == "!")
        #expect(title.accessibilityLabel == "cc-lane, u3 반환 발행이 확인되지 않음")
    }

    @Test func titleDropsWeekdayWhenItDoesNotFit() {
        let twoDays = Self.borrow(.borrowed, homeResetsAt: Self.at(48 + 2))
        let wide = Self.title(borrow: twoDays)
        #expect(wide.text == "cc\u{2192}u3 15%  월 16:00")
        let narrow = Self.title(borrow: twoDays, fits: { !$0.contains("월 ") })
        #expect(narrow.text == "cc\u{2192}u3 15%  16:00")
        // 요일을 떼도 안 맞으면 그 이상 줄이지 않는다 — 퍼센트와 화살표는 남는다.
        let stubborn = Self.title(borrow: twoDays, fits: { _ in false })
        #expect(stubborn.text == "cc\u{2192}u3 15%  16:00")
    }

    @Test func longDonorIDIsMiddleTruncatedInTheTitleOnly() {
        #expect(AccountPresentation.abbreviatedDonorID("u3") == "u3")
        #expect(AccountPresentation.abbreviatedDonorID("abcdef") == "abcdef")
        #expect(AccountPresentation.abbreviatedDonorID("abcdefg") == "abc\u{2026}fg")
        let title = Self.title(borrow: Self.borrow(.borrowed, donor: "donor-long"))
        #expect(title.text.hasPrefix("cc\u{2192}don\u{2026}ng "))
        #expect(title.accessibilityLabel.contains("donor-long"))
    }

    // MARK: 5시간 한도 판정 전

    /// 5시간 창이 빈 행. 기본값은 판정 전(판정 `unknown`, 조회 성공)이다.
    private static func undetermined(_ id: String, sevenDay: WindowReading = .unknown(.windowAbsent),
                                     limit: FiveHourLimitReading? = .unknown,
                                     collection: CollectionReading.State? = .ok) -> AccountRow {
        row(id, fiveHour: .unknown(.windowAbsent), sevenDay: sevenDay, limit: limit, collection: collection)
    }

    /// 판정이 `unknown`, 5시간 창이 없음, 조회가 성공일 때만 판정 전이다. 하나라도 다르면 문구도 없고 제목 창도
    /// 한도만 따른다.
    @Test func undeterminedNeedsAllThreeConditions() {
        let yes = Self.undetermined("a").usage
        #expect(AccountPresentation.fiveHourUndetermined(yes))
        #expect(AccountPresentation.titleSpan(yes) == .sevenDay)
        #expect(AccountPresentation.visibleWindows(yes) == [.fiveHour, .sevenDay])

        let absent = WindowReading.unknown(.windowAbsent)
        let others: [AccountUsage] = [
            Self.undetermined("a", collection: .failed).usage,
            Self.undetermined("a", collection: .pending).usage,
            Self.undetermined("a", collection: nil).usage,
            Self.undetermined("a", limit: .limited).usage,
            Self.undetermined("a", limit: nil).usage,
            Self.row("a", fiveHour: .unknown(.windowStale), limit: .unknown, collection: .ok).usage,
            Self.row("a", fiveHour: .unknown(.windowMalformed), limit: .unknown, collection: .ok).usage,
            Self.row("a", fiveHour: .unknown(.sourceWithoutTTL), limit: .unknown, collection: .ok).usage,
            Self.row("a", fiveHour: .resetElapsed, limit: .unknown, collection: .ok).usage,
            Self.row("a", fiveHour: .known(utilization: 0.1, resetsAtEpoch: nil), limit: .unknown, collection: .ok).usage,
            .unknown(id: "a", reason: .fileStale),
        ]
        for usage in others {
            #expect(!AccountPresentation.fiveHourUndetermined(usage), "\(usage)")
            #expect(AccountPresentation.windowNote(usage, .fiveHour) == nil, "\(usage)")
            #expect(AccountPresentation.titleSpan(usage) == .fiveHour, "\(usage)")
        }
        let unlimited = Self.row("a", fiveHour: absent, unlimited: true, collection: .ok).usage
        #expect(!AccountPresentation.fiveHourUndetermined(unlimited))
        #expect(AccountPresentation.titleSpan(unlimited) == .sevenDay)
    }

    /// 문구는 판정 전 계정의 5시간 창에만 있고, 판독과 글자 서식은 그대로라 정렬도 값 없음으로 남는다.
    @Test func windowNoteCoversOnlyTheFiveHourWindow() {
        let usage = Self.undetermined("a", sevenDay: .known(utilization: 0.31, resetsAtEpoch: nil)).usage
        #expect(AccountPresentation.windowNote(usage, .fiveHour) == WindowNote(
            text: "한도 판정 전", help: "5시간 한도가 있는지 아직 판정되지 않았습니다. 사용이 쌓이면 자동으로 정해집니다.",
            accessibilityText: "5시간 한도 판정 전, 사용이 쌓이면 자동으로 정해짐"))
        #expect(AccountPresentation.windowNote(usage, .sevenDay) == nil)

        let rows = [Self.undetermined("a1"), Self.row("a2", fiveHour: .known(utilization: 0.9, resetsAtEpoch: nil))]
        let ordered = AccountPresentation.orderedAccountRows(rows: rows, interactiveID: "cc", borrow: nil,
                                                             sort: .fiveHourRoom)
        #expect(ordered.map(\.id) == ["a2", "a1"])
    }

    /// 카드 문장은 5시간 자리에 문구를 읽고, 조회가 실패하면 모름과 실패 줄을 읽는다.
    @Test func undeterminedCardSentence() {
        let label = { (row: AccountRow) in
            AccountPresentation.accountCardAccessibilityLabel(row: row, now: Self.now, calendar: Self.calendar)
        }
        let sevenDay = WindowReading.known(utilization: 0.31, resetsAtEpoch: nil)
        #expect(label(Self.undetermined("u3", sevenDay: sevenDay))
            == "u3. 5시간 한도 판정 전, 사용이 쌓이면 자동으로 정해짐. 주간 31퍼센트.")
        #expect(label(Self.undetermined("u3", sevenDay: sevenDay, collection: .failed))
            == "u3. 5시간 사용률 알 수 없음. 주간 31퍼센트. 사용량 조회 실패.")
    }

    /// 대화형 계정이 판정 전이면 제목의 값·링·단계가 주간을 따르고, 문장은 판정 전을 먼저 읽는다.
    @Test func interactiveTitleFollowsTheWeekWhenUndetermined() {
        func title(_ sevenDay: WindowReading, differentiate: Bool = false) -> MenuBarTitle {
            Self.title(rows: [Self.undetermined("cc", sevenDay: sevenDay)], differentiate: differentiate)
        }
        let normal = title(.known(utilization: 0.42, resetsAtEpoch: nil))
        #expect(normal.text == "42%")
        #expect(normal.ring == .utilization(0.42))
        #expect(normal.tone == .normal)
        #expect(normal.accessibilityLabel == "cc-lane, 대화형 cc 5시간 한도 판정 전, 주간 사용률 42퍼센트")

        let elevated = title(.known(utilization: 0.87, resetsAtEpoch: nil))
        #expect(elevated.text == "87%")
        #expect(elevated.tone == .elevated)
        #expect(elevated.accessibilityLabel == "cc-lane, 대화형 cc 5시간 한도 판정 전, 주간 사용률 87퍼센트, 경고")

        let critical = title(.known(utilization: 0.96, resetsAtEpoch: nil), differentiate: true)
        #expect(critical.text == "96% !")
        #expect(critical.accessibilityLabel == "cc-lane, 대화형 cc 5시간 한도 판정 전, 주간 사용률 96퍼센트, 위험")

        let reset = title(.resetElapsed)
        #expect(reset.text == "리셋")
        #expect(reset.ring == .baseline)
        #expect(reset.accessibilityLabel == "cc-lane, 대화형 cc 5시간 한도 판정 전, 주간 창 리셋됨")

        let unknown = title(.unknown(.windowStale))
        #expect(unknown.text == "?")
        #expect(unknown.ring == .unknown)
        #expect(unknown.accessibilityLabel == "cc-lane, 대화형 cc 5시간 한도 판정 전, 주간 사용률을 알 수 없음")
    }

    /// 판정이 나지 않은 계정의 조회가 실패하면 주간 값이 있어도 제목은 모름이고, 문장은 실패를 먼저 읽는다. 이미
    /// 판정된 계정은 조회가 실패해도 모름만 읽는다.
    @Test func interactiveTitleReadsTheFailureOnlyWithoutADecision() {
        let sevenDay = WindowReading.known(utilization: 0.87, resetsAtEpoch: nil)
        let failed = Self.title(rows: [Self.undetermined("cc", sevenDay: sevenDay, collection: .failed)])
        #expect(failed.text == "?")
        #expect(failed.ring == .unknown)
        #expect(failed.tone == nil)
        #expect(failed.accessibilityLabel == "cc-lane, 대화형 cc 사용량 조회 실패, 사용률을 알 수 없음")

        let plain = "cc-lane, 대화형 cc 사용률을 알 수 없음"
        for limit in [FiveHourLimitReading.limited, nil] {
            let decided = Self.title(rows: [Self.undetermined("cc", sevenDay: sevenDay, limit: limit,
                                                              collection: .failed)])
            #expect(decided.accessibilityLabel == plain, "\(String(describing: limit))")
        }
        let unlimited = Self.title(rows: [Self.undetermined("cc", limit: .unlimited, collection: .failed)])
        #expect(unlimited.accessibilityLabel == plain)
        let pending = Self.title(rows: [Self.undetermined("cc", sevenDay: sevenDay, collection: .pending)])
        #expect(pending.accessibilityLabel == plain)
    }

    /// 기증자가 판정 전이면 차용 제목이 그 행의 주간을 그리고 단계까지 읽는다. 시작 중은 링과 단계만 따른다.
    @Test func borrowTitleFollowsTheWeekOfAnUndeterminedDonor() {
        let interactive = Self.row("cc", fiveHour: .known(utilization: 0.42, resetsAtEpoch: nil))
        func title(_ donor: AccountRow?, stage: BorrowDisplay.Stage = .borrowed) -> MenuBarTitle {
            Self.title(rows: [interactive] + (donor.map { [$0] } ?? []),
                       borrow: Self.borrow(stage, donorFiveHour: .unknown(.windowAbsent)))
        }
        func sentence(_ usage: String) -> String {
            "cc-lane, 차용 중, cc 가 u3 를 쓰는 중, \(usage), 홈 리셋 오늘 15시 30분"
        }
        let sevenDay = WindowReading.known(utilization: 0.87, resetsAtEpoch: nil)
        let known = title(Self.undetermined("u3", sevenDay: sevenDay))
        #expect(known.text == "cc\u{2192}u3 87%  15:30")
        #expect(known.ring == .utilization(0.87))
        #expect(known.tone == .elevated)
        #expect(known.accessibilityLabel == sentence("5시간 한도 판정 전, 주간 사용률 87퍼센트, 경고"))

        let reset = title(Self.undetermined("u3", sevenDay: .resetElapsed))
        #expect(reset.value == "리셋")
        #expect(reset.accessibilityLabel == sentence("5시간 한도 판정 전, 주간 창 리셋됨"))

        let unknown = title(Self.undetermined("u3"))
        #expect(unknown.value == "?")
        #expect(unknown.accessibilityLabel == sentence("5시간 한도 판정 전, 주간 사용률을 알 수 없음"))

        let failed = title(Self.undetermined("u3", sevenDay: sevenDay, collection: .failed))
        #expect(failed.value == "?")
        #expect(failed.ring == .unknown)
        #expect(failed.accessibilityLabel == sentence("사용량 조회 실패, 사용률을 알 수 없음"))

        #expect(title(nil).accessibilityLabel == sentence("사용률을 알 수 없음"))

        let borrowing = title(Self.undetermined("u3", sevenDay: sevenDay), stage: .borrowing)
        #expect(borrowing.text == "cc\u{2192}u3 \u{2026}  15:30")
        #expect(borrowing.ring == .utilization(0.87))
        #expect(borrowing.tone == .elevated)
        #expect(borrowing.accessibilityLabel == "cc-lane, cc 가 u3 를 빌리는 중, 홈 리셋 오늘 15시 30분")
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

    // MARK: 창 행·창 경과·예상 소진

    @Test func visibleWindowsHideFiveHourOnlyWhenUnlimited() {
        let known = WindowReading.known(utilization: 0.3, resetsAtEpoch: nil)
        #expect(AccountPresentation.visibleWindows(Self.row("a", fiveHour: known, unlimited: true).usage) == [.sevenDay])
        #expect(AccountPresentation.visibleWindows(Self.row("a", fiveHour: known).usage) == [.fiveHour, .sevenDay])
        #expect(AccountPresentation.visibleWindows(.unknown(id: "a", reason: .fileMissing)) == [.fiveHour, .sevenDay])
        #expect(UsageWindowSpan.fiveHour.seconds == 18_000)
        #expect(UsageWindowSpan.sevenDay.seconds == 604_800)
        #expect(UsageWindowSpan.fiveHour.name == "5시간")
        #expect(UsageWindowSpan.sevenDay.name == "주간")
    }

    private static func pace(_ utilization: Double, resetIn hours: Double?, _ span: UsageWindowSpan) -> WindowPace {
        let reading = WindowReading.known(utilization: utilization,
                                          resetsAtEpoch: hours.map { Self.at($0).timeIntervalSince1970 })
        return AccountPresentation.windowPace(reading, span: span, now: Self.now)
    }

    @Test func elapsedFractionIsClampedAndNeedsAKnownReset() throws {
        #expect(Self.pace(0.1, resetIn: 84, .sevenDay).elapsedFraction == 0.5)
        #expect(Self.pace(0.1, resetIn: 3, .fiveHour).elapsedFraction == 0.4)
        let partial = try #require(Self.pace(0.1, resetIn: 1.2, .fiveHour).elapsedFraction)
        #expect(abs(partial - 0.76) < 1e-9)
        #expect(Self.pace(0.1, resetIn: -0.1, .fiveHour).elapsedFraction == 1)
        #expect(Self.pace(0.1, resetIn: 10, .fiveHour).elapsedFraction == 0)
        #expect(Self.pace(0.1, resetIn: nil, .sevenDay).elapsedFraction == nil)
        for reading in [WindowReading.resetElapsed, .unknown(.windowStale)] {
            let pace = AccountPresentation.windowPace(reading, span: .sevenDay, now: Self.now)
            #expect(pace == WindowPace(elapsedFraction: nil, projectedExhaustion: nil))
        }
    }

    @Test func projectedExhaustionAtTheWindowAveragePace() throws {
        // 주간: 창 절반이 지났고 60% 를 썼다 — 남은 40% 를 같은 속도로 쓰면 56시간 뒤다.
        let week = try #require(Self.pace(0.6, resetIn: 84, .sevenDay).projectedExhaustion)
        #expect(abs(week.timeIntervalSince(Self.at(56))) < 0.001)
        // 5시간: 40% 가 지났고 80% 를 썼다 — 30분 뒤다.
        let fiveHour = try #require(Self.pace(0.8, resetIn: 3, .fiveHour).projectedExhaustion)
        #expect(abs(fiveHour.timeIntervalSince(Self.at(0.5))) < 0.001)
        #expect(week < Self.at(84))
        #expect(fiveHour < Self.at(3))
    }

    @Test func projectedExhaustionIsHiddenOutsideItsConditions() {
        #expect(Self.pace(0.5, resetIn: 84, .sevenDay).projectedExhaustion == nil)
        #expect(Self.pace(0.4, resetIn: 84, .sevenDay).projectedExhaustion == nil)
        // 창 경과 5% 미만(167시간 남음 → 약 0.6%).
        #expect(Self.pace(0.5, resetIn: 167, .sevenDay).projectedExhaustion == nil)
        #expect(Self.pace(1.0, resetIn: 84, .sevenDay).projectedExhaustion == nil)
        #expect(Self.pace(1.2, resetIn: 84, .sevenDay).projectedExhaustion == nil)
        #expect(Self.pace(0, resetIn: 84, .sevenDay).projectedExhaustion == nil)
        #expect(Self.pace(0.9, resetIn: nil, .sevenDay).projectedExhaustion == nil)
    }

    @Test func paceTextForm() {
        let text = { (pace: WindowPace) in
            AccountPresentation.paceText(pace, now: Self.now, calendar: Self.calendar, locale: Self.locale24h)
        }
        #expect(text(Self.pace(0.8, resetIn: 3, .fiveHour)) == "지금 속도면 14:30경 소진")
        #expect(text(Self.pace(0.6, resetIn: 84, .sevenDay)) == "지금 속도면 10/12(월) 22:00경 소진")
        #expect(text(Self.pace(0.3, resetIn: 84, .sevenDay)) == nil)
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
        row("m1", fiveHour: .unknown(.accountAbsent), role: .monitorOnly),
        row("u1", fiveHour: .known(utilization: 1.0, resetsAtEpoch: nil), role: .unattended),
        row("u2", fiveHour: .known(utilization: 0.1, resetsAtEpoch: nil), showsInMenuBar: false, role: .unattended),
        row("u3", fiveHour: .known(utilization: 0.2, resetsAtEpoch: nil), showsInMenuBar: false, role: .unattended),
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
                           role: .unattended)
        let label = AccountPresentation.accountCardAccessibilityLabel(row: row, now: Self.now, calendar: Self.calendar,
                                                                      locale: Self.locale24h)
        #expect(label == "u1, 무인 사용. 5시간 68퍼센트, 1시간 12분 후 리셋, 15시 12분, 창 경과 76퍼센트."
            + " 주간 31퍼센트, 3일 4시간 후 리셋, 화요일 18시 00분, 창 경과 55퍼센트.")

        let monitor = Self.row("u2", fiveHour: .unknown(.windowStale), sevenDay: .resetElapsed, role: .monitorOnly)
        #expect(AccountPresentation.accountCardAccessibilityLabel(row: monitor, now: Self.now, calendar: Self.calendar)
            == "u2, 모니터 전용. 5시간 사용률 알 수 없음. 주간 창 리셋됨.")
    }

    // MARK: 카드 역할

    /// 무인 상태를 먼저 보고, 무인 꺼짐이면 대여 등록 → 대화형 예약 → 발행 전용 → 모니터 전용 순서로 가른다. 연성 결함
    /// 발행 전용 행(예약 아님 + 대여 auto)은 발행 전용이 아니라 모니터 전용이다.
    @Test func roleFollowsTheInventoryState() throws {
        let accounts = try inventory { fixture in
            let dir = fixture.accountDirectory
            return [
                InventoryFixture.account("enabled", dir("enabled"), reserved: true, unattended: "enabled",
                                         lending: "\"auto\""),
                InventoryFixture.account("draining", dir("draining"), unattended: "draining"),
                InventoryFixture.account("lending", dir("lending"), reserved: true, lending: "\"auto\""),
                InventoryFixture.account("reserved", dir("reserved"), reserved: true),
                InventoryFixture.account("publish", dir("publish"), publishOnly: "true"),
                InventoryFixture.account("softfault", dir("softfault"), lending: "\"auto\"", publishOnly: "true"),
                InventoryFixture.account("plain", dir("plain")),
            ]
        }
        let roles = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, AccountPresentation.role(of: $0)) })
        #expect(roles == [
            "enabled": .unattended,
            "draining": .draining,
            "lending": .lendingEnrolled,
            "reserved": .interactiveReserved,
            "publish": .publishOnly,
            "softfault": .monitorOnly,
            "plain": .monitorOnly,
        ])
        #expect([AccountRole.unattended, .draining, .lendingEnrolled, .interactiveReserved, .publishOnly, .monitorOnly]
            .map(\.label) == ["무인 사용", "무인 정리 중", "대여 등록", "대화형 예약", "발행 전용", "모니터 전용"])
    }

    /// 레인 pool 이 비어 있어도 인벤토리에서 무인 사용이 켜진 계정은 카드와 접근성 문장에 무인 사용이 보이고 모니터
    /// 전용으로 보이지 않는다.
    @Test func unattendedAccountOutsideTheLanePoolShowsUnattendedUse() throws {
        let accounts = try inventory { fixture in
            [InventoryFixture.account("u1", fixture.accountDirectory("u1"), unattended: "enabled")]
        }
        let usage = UsageSnapshot(fileFailure: nil, accounts: [
            "u1": AccountUsage(id: "u1", fiveHour: .unknown(.windowStale), sevenDay: .resetElapsed,
                               exhaustedUntilEpoch: nil, status: "allowed"),
        ])
        let rows = AccountPresentation.rows(usage: usage, config: .empty, inventory: accounts)
        let row = try #require(rows.first { $0.id == "u1" })
        #expect(row.role == .unattended)
        #expect(AccountPresentation.cardDescription(row: row, donorDescription: nil) == "무인 사용")
        let label = AccountPresentation.accountCardAccessibilityLabel(row: row, now: Self.now, calendar: Self.calendar)
        #expect(label.hasPrefix("u1, 무인 사용."))
        #expect(!label.contains("모니터 전용"))
    }

    /// 인벤토리를 읽지 못했거나 인벤토리에 그 id 가 없으면 역할을 보이지 않는다.
    @Test func unknownRoleShowsNothing() throws {
        let usage = UsageSnapshot(fileFailure: nil, accounts: [
            "u2": AccountUsage(id: "u2", fiveHour: .unknown(.windowStale), sevenDay: .resetElapsed,
                               exhaustedUntilEpoch: nil, status: "allowed"),
        ])
        let elsewhere = try inventory { fixture in
            [InventoryFixture.account("u1", fixture.accountDirectory("u1"), unattended: "enabled")]
        }
        for inventory in [nil, elsewhere] {
            let rows = AccountPresentation.rows(usage: usage, config: .empty, inventory: inventory)
            let row = try #require(rows.first { $0.id == "u2" })
            #expect(row.role == nil)
            #expect(AccountPresentation.cardDescription(row: row, donorDescription: nil) == nil)
            #expect(AccountPresentation.accountCardAccessibilityLabel(row: row, now: Self.now, calendar: Self.calendar)
                == "u2. 5시간 사용률 알 수 없음. 주간 창 리셋됨.")
        }
    }

    /// 기증 설명이 있으면 카드 오른쪽 위는 기증 설명이고, 접근성 문장은 기증 설명 뒤에 역할을 읽는다.
    @Test func donorDescriptionPrecedesTheRole() {
        let row = Self.row("u2", fiveHour: .unknown(.windowStale), sevenDay: .resetElapsed, role: .interactiveReserved)
        #expect(AccountPresentation.cardDescription(row: row, donorDescription: "cc 가 빌려 쓰는 중") == "cc 가 빌려 쓰는 중")
        #expect(AccountPresentation.cardDescription(row: row, donorDescription: nil) == "대화형 예약")
        let label = AccountPresentation.accountCardAccessibilityLabel(
            row: row, now: Self.now, donorDescription: "cc 가 빌려 쓰는 중", calendar: Self.calendar)
        #expect(label.hasPrefix("u2, 기증 중, cc 가 빌려 쓰는 중, 대화형 예약."))
    }

    /// 내보내는 상태 파일의 `monitorOnly` 는 역할이 모니터 전용일 때만 참이다.
    @Test func derivedMonitorOnlyFollowsTheRole() {
        let derived = { (role: AccountRole?) in
            DerivedAccount(Self.row("u1", fiveHour: .unknown(.windowStale), role: role)).monitorOnly
        }
        #expect(derived(.monitorOnly))
        #expect(!derived(.unattended))
        #expect(!derived(.interactiveReserved))
        #expect(!derived(nil))
    }

    /// 한도 없음 카드는 5시간 문장이 없고, 막대 행마다 단계·창 경과·예상 소진을 화면과 같이 읽는다.
    @Test func accountCardAccessibilityFollowsTheVisibleRows() {
        let label = { (row: AccountRow) in
            AccountPresentation.accountCardAccessibilityLabel(row: row, now: Self.now, calendar: Self.calendar,
                                                              locale: Self.locale24h)
        }
        let elevated = Self.row("u2", fiveHour: .known(utilization: 0, resetsAtEpoch: Self.at(1).timeIntervalSince1970),
                                sevenDay: .known(utilization: 0.78, resetsAtEpoch: Self.at(28).timeIntervalSince1970),
                                unlimited: true)
        #expect(label(elevated) == "u2. 주간 78퍼센트, 경고, 1일 4시간 후 리셋, 일요일 18시 00분, 창 경과 83퍼센트.")
        #expect(!label(elevated).contains("5시간"))

        let ahead = Self.row("u4", fiveHour: .known(utilization: 0, resetsAtEpoch: nil),
                             sevenDay: .known(utilization: 0.6, resetsAtEpoch: Self.at(84).timeIntervalSince1970),
                             unlimited: true)
        #expect(label(ahead) == "u4. 주간 60퍼센트, 3일 12시간 후 리셋, 수요일 2시 00분, 창 경과 50퍼센트,"
            + " 지금 속도면 10/12(월) 22:00경 소진.")

        let critical = Self.row("w1", fiveHour: .known(utilization: 0.93, resetsAtEpoch: Self.at(3).timeIntervalSince1970),
                                sevenDay: .known(utilization: 0.2, resetsAtEpoch: nil))
        #expect(label(critical) == "w1. 5시간 93퍼센트, 위험, 3시간 후 리셋, 17시 00분, 창 경과 40퍼센트,"
            + " 지금 속도면 14:09경 소진. 주간 20퍼센트.")
    }

    /// 확인 중 카드는 창 문장 대신 확인 중 문구를 읽고, 실행 수 줄은 그 뒤에 그대로 붙는다.
    @Test func pendingCardReadsTheCheckingText() {
        var row = Self.row("work2", fiveHour: .unknown(.accountAbsent), sevenDay: .unknown(.accountAbsent))
        row.usagePending = true
        #expect(AccountPresentation.accountCardAccessibilityLabel(row: row, now: Self.now, calendar: Self.calendar)
            == "work2. 사용량 확인 중.")
        row.runnerCount = 2
        #expect(AccountPresentation.accountCardAccessibilityLabel(row: row, now: Self.now, calendar: Self.calendar)
            == "work2. 사용량 확인 중. 실행 2건 사용 중.")
    }

    // MARK: 인벤토리 계정

    /// 임시 홈의 인벤토리에 계정을 적고 틱과 같은 경로로 읽는다.
    private static func inventory(_ ids: [String]) throws -> [InventoryAccount] {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let environment = try InventoryEnvironment.resolve(home: dir.path, xdgConfigHome: nil, xdgStateHome: nil)
        try FileManager.default.createDirectory(at: environment.inventoryDirectory, withIntermediateDirectories: true)
        try Data(InventoryFixture.document(ids.map { InventoryFixture.account($0, environment.configDirPrefix + $0) })
            .utf8).write(to: environment.inventoryFile)
        return try #require(TickWork.inventoryAccounts(environment))
    }

    private static let publishedA = UsageSnapshot(fileFailure: nil, accounts: [
        "a": AccountUsage(id: "a", fiveHour: .known(utilization: 0.1, resetsAtEpoch: nil),
                          sevenDay: .unknown(.windowAbsent), exhaustedUntilEpoch: nil, status: nil),
    ])

    /// 계정 집합은 사용량 파일·우선순위·인벤토리의 합집합이다. 인벤토리를 읽지 못했으면 앞의 둘만이다.
    @Test func accountIDsJoinTheInventory() throws {
        let config = PolicyConfig(priorityByLane: ["cc": ["b"]], menuBarToggles: [:])
        let inventory = try Self.inventory(["a", "c"])
        #expect(AccountPresentation.accountIDs(usage: Self.publishedA, config: config, inventory: inventory)
                    == ["a", "b", "c"])
        #expect(AccountPresentation.accountIDs(usage: Self.publishedA, config: config, inventory: nil) == ["a", "b"])
        #expect(AccountPresentation.accountIDs(usage: Self.publishedA, config: config) == ["a", "b"])
    }

    /// 확인 중은 사용량 파일이 유효하고 그 계정이 실리지 않았을 때만이다. 파일 실패와 창 없음은 확인 중이 아니다.
    @Test func usagePendingOnlyWhenTheValidFileLacksTheAccount() throws {
        let inventory = try Self.inventory(["a", "c"])
        let rows = AccountPresentation.rows(usage: Self.publishedA, config: .empty, inventory: inventory)
        #expect(rows.map(\.id) == ["a", "c"])
        #expect(rows.first { $0.id == "a" }?.usagePending == false)
        #expect(rows.first { $0.id == "c" }?.usagePending == true)
        #expect(rows.first { $0.id == "c" }?.usage.fiveHour == .unknown(.accountAbsent))

        for failure in [UsageUnknownReason.fileMissing, .fileStale] {
            let failed = AccountPresentation.rows(usage: .unusable(failure), config: .empty, inventory: inventory)
            #expect(failed.allSatisfy { !$0.usagePending }, "\(failure)")
        }
        let windowless = UsageSnapshot(fileFailure: nil, accounts: [
            "c": AccountUsage(id: "c", fiveHour: .unknown(.windowAbsent), sevenDay: .unknown(.windowAbsent),
                              exhaustedUntilEpoch: nil, status: nil),
        ])
        #expect(AccountPresentation.rows(usage: windowless, config: .empty, inventory: inventory)
                    .first { $0.id == "c" }?.usagePending == false)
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

    // MARK: 실행 수 줄

    private static func runnerRow(_ count: Int?, usage: AccountUsage? = nil) -> AccountRow {
        var row = AccountRow(id: "u1",
                             usage: usage ?? AccountUsage(id: "u1", fiveHour: .unknown(.windowStale),
                                                          sevenDay: .resetElapsed, exhaustedUntilEpoch: nil,
                                                          status: "allowed"),
                             showsInMenuBar: true)
        row.runnerCount = count
        return row
    }

    /// 수가 0 이거나 모르면 줄이 없고, 1 이상이면 `실행 n건 사용 중` 한 줄이다.
    @Test func runnerLineNeedsAPositiveCount() {
        #expect(AccountPresentation.runnerLine(row: Self.runnerRow(nil), suppressed: false) == nil)
        #expect(AccountPresentation.runnerLine(row: Self.runnerRow(0), suppressed: false) == nil)
        #expect(AccountPresentation.runnerLine(row: Self.runnerRow(2), suppressed: false) == "실행 2건 사용 중")
    }

    /// 점유 표의 수가 행 id 로 실리고, 표에 없는 행 id 는 0 이라 줄이 없으며, 표가 없으면 수를 모른다. cc-cmds 가 있는
    /// 기기와 없는 기기에서 같은 줄이다.
    @Test func rowsCarryTheRunnerCountRegardlessOfCCCmds() {
        func usage(_ id: String) -> AccountUsage {
            AccountUsage(id: id, fiveHour: .unknown(.windowStale), sevenDay: .resetElapsed, exhaustedUntilEpoch: nil,
                         status: "allowed")
        }
        let snapshot = UsageSnapshot(fileFailure: nil, accounts: ["u1": usage("u1"), "u2": usage("u2")])
        for presence in [CCCmdsPresence.present, .absent] {
            let counted = AccountPresentation.rows(usage: snapshot, config: .empty, ccCmds: presence,
                                                   occupancy: ["u1": 2, "elsewhere": 3])
            #expect(counted.map(\.runnerCount) == [2, 0])
            #expect(counted.map { AccountPresentation.runnerLine(row: $0, suppressed: false) }
                    == ["실행 2건 사용 중", nil])
            let unknown = AccountPresentation.rows(usage: snapshot, config: .empty, ccCmds: presence, occupancy: nil)
            #expect(unknown.map(\.runnerCount) == [nil, nil])
            #expect(unknown.map { AccountPresentation.runnerLine(row: $0, suppressed: false) } == [nil, nil])
        }
        #expect(AccountPresentation.rows(usage: snapshot, config: .empty).map(\.runnerCount) == [nil, nil])
    }

    /// 대화형 구역은 대여 요약 줄이 그려질 때만 카드의 줄을 끈다 — cc-cmds 가 있는 기기의 대화형 카드는 줄도 접근성
    /// 문장의 그 줄도 없고, 같은 기기의 목록 카드는 끄지 않아 줄이 보인다. 없는 기기는 대여 줄이 없어 끄지 않는다.
    @Test func runnerLineIsSuppressedOnlyUnderTheLendingSummary() {
        let row = Self.runnerRow(2, usage: Self.lendingUsage(nil))
        let label = { (suppressed: Bool) in
            AccountPresentation.accountCardAccessibilityLabel(row: row, now: Self.now, suppressesRunnerLine: suppressed,
                                                              calendar: Self.calendar, locale: Self.locale24h)
        }
        let presentSuppressed = !AccountPresentation.lendingLines(row: row, ccCmds: .present, now: Self.now).isEmpty
        #expect(presentSuppressed)
        #expect(AccountPresentation.runnerLine(row: row, suppressed: presentSuppressed) == nil)
        #expect(!label(presentSuppressed).contains("실행"))
        #expect(AccountPresentation.runnerLine(row: row, suppressed: false) == "실행 2건 사용 중")

        let absentSuppressed = !AccountPresentation.lendingLines(row: row, ccCmds: .absent, now: Self.now).isEmpty
        #expect(!absentSuppressed)
        #expect(AccountPresentation.runnerLine(row: row, suppressed: absentSuppressed) == "실행 2건 사용 중")
    }

    /// 접근성 문장은 창 문장 뒤에 실행 수 줄을 넣고, 수가 0 이거나 줄을 끈 카드에서는 넣지 않는다.
    @Test func runnerLineJoinsTheCardSentence() {
        let label = { (row: AccountRow, suppressed: Bool) in
            AccountPresentation.accountCardAccessibilityLabel(row: row, now: Self.now, suppressesRunnerLine: suppressed,
                                                              calendar: Self.calendar)
        }
        #expect(label(Self.runnerRow(2), false) == "u1. 5시간 사용률 알 수 없음. 주간 창 리셋됨. 실행 2건 사용 중.")
        #expect(label(Self.runnerRow(2), true) == "u1. 5시간 사용률 알 수 없음. 주간 창 리셋됨.")
        #expect(label(Self.runnerRow(0), false) == "u1. 5시간 사용률 알 수 없음. 주간 창 리셋됨.")
        #expect(label(Self.runnerRow(nil), false) == "u1. 5시간 사용률 알 수 없음. 주간 창 리셋됨.")
    }

    // MARK: 사용량 조회 실패 줄

    private static func collectionUsage(_ state: CollectionReading.State?, reason: String? = nil,
                                        stoppedAtEpoch: Double? = nil,
                                        fiveHour: WindowReading = .unknown(.windowStale),
                                        sevenDay: WindowReading = .resetElapsed) -> AccountUsage {
        AccountUsage(id: "u1", fiveHour: fiveHour, sevenDay: sevenDay, exhaustedUntilEpoch: nil, status: nil,
                     collection: state.map {
                         CollectionReading(state: $0, reason: reason, attemptedAtEpoch: nil, succeededAtEpoch: nil,
                                           stoppedAtEpoch: stoppedAtEpoch)
                     })
    }

    /// 실패한 계정은 왼쪽 문구와 사유 문구를 한 줄로 낸다.
    @Test(arguments: [
        ("token-expired", "토큰 만료"),
        ("refresh-failed", "토큰 갱신 실패"),
        ("refresh-write-failed", "토큰 갱신 실패"),
        ("credential-missing", "키체인 판독 실패"),
        ("credential-unreadable", "키체인 판독 실패"),
        ("rate-limited", "요청 제한"),
        ("unauthorized", "인증 거부"),
        ("http-error", "응답 오류"),
        ("parse-error", "응답 오류"),
        ("network-error", "연결 실패"),
    ])
    func collectionFailureLineNamesTheReason(reason: String, phrase: String) throws {
        let line = try #require(AccountPresentation.collectionFailureLine(Self.collectionUsage(.failed, reason: reason)))
        #expect(line.title == "사용량 조회 실패")
        #expect(line.reason == phrase)
        #expect(line.text == "사용량 조회 실패 \u{00B7} \(phrase)")
        #expect(line.accessibilityText == "사용량 조회 실패, \(phrase)")
    }

    /// 문구표는 수집기의 닫힌 사유 목록을 빠짐없이, 그것만 싣는다.
    @Test func collectionReasonTextsCoverTheClosedList() {
        #expect(Set(AccountPresentation.collectionReasonTexts.keys)
            == Set(UsageCollectionReason.allCases.map(\.rawValue)))
    }

    /// 성공·대기·칸 없음은 줄이 없다. 사유 칸이 차 있어도 같다.
    @Test func collectionFailureLineNeedsTheFailedState() {
        #expect(AccountPresentation.collectionFailureLine(Self.collectionUsage(nil)) == nil)
        for state in [CollectionReading.State.ok, .pending] {
            for reason in [nil, "token-expired"] {
                #expect(AccountPresentation.collectionFailureLine(Self.collectionUsage(state, reason: reason)) == nil)
            }
        }
    }

    /// 사유가 없거나 모르는 토큰이면 왼쪽 문구만이고 토큰은 나가지 않는다.
    @Test func collectionFailureLineHidesUnknownReasons() {
        for reason in [nil, "brand-new-reason"] {
            let line = AccountPresentation.collectionFailureLine(Self.collectionUsage(.failed, reason: reason))
            #expect(line == CollectionFailureLine(title: "사용량 조회 실패", reason: nil))
            #expect(line?.text == "사용량 조회 실패")
            #expect(line?.accessibilityText == "사용량 조회 실패")
        }
    }

    /// 접근성 문장은 창 문장, 실패 줄, 실행 수 줄 순서다. 성공·대기는 칸이 없는 계정의 문장과 같다.
    @Test func collectionFailureLineJoinsTheCardSentence() {
        let label = { (usage: AccountUsage) in
            AccountPresentation.accountCardAccessibilityLabel(row: Self.runnerRow(2, usage: usage), now: Self.now,
                                                              calendar: Self.calendar)
        }
        #expect(label(Self.collectionUsage(.failed, reason: "token-expired"))
            == "u1. 5시간 사용률 알 수 없음. 주간 창 리셋됨. 사용량 조회 실패, 토큰 만료. 실행 2건 사용 중.")
        let known = WindowReading.known(utilization: 0.2, resetsAtEpoch: nil)
        #expect(label(Self.collectionUsage(.failed, reason: "rate-limited", fiveHour: known, sevenDay: known))
            == "u1. 5시간 20퍼센트. 주간 20퍼센트. 사용량 조회 실패, 요청 제한. 실행 2건 사용 중.")
        #expect(label(Self.collectionUsage(.failed, reason: "brand-new-reason"))
            == "u1. 5시간 사용률 알 수 없음. 주간 창 리셋됨. 사용량 조회 실패. 실행 2건 사용 중.")
        for state in [CollectionReading.State.ok, .pending] {
            #expect(label(Self.collectionUsage(state)) == label(Self.collectionUsage(nil)))
        }
    }

    /// 멈춘 계정은 멈춤 제목, 마지막 거부 사유, 재개 안내를 낸다.
    @Test(arguments: [("unauthorized", "인증 거부"), ("refresh-failed", "토큰 갱신 실패")])
    func stoppedCollectionNamesTheReasonAndTheWayBack(reason: String, phrase: String) throws {
        let line = try #require(AccountPresentation.collectionFailureLine(
            Self.collectionUsage(.failed, reason: reason, stoppedAtEpoch: 1_800_000_000)))
        #expect(line.title == "사용량 조회 멈춤")
        #expect(line.reason == phrase)
        #expect(line.hint == "다시 로그인하면 재개합니다")
        #expect(line.text == "사용량 조회 멈춤 \u{00B7} \(phrase)")
        #expect(line.accessibilityText == "사용량 조회 멈춤, \(phrase). 다시 로그인하면 재개합니다")
    }

    /// 멈춘 시각이 없으면 안내 없는 실패 줄이고, 성공·대기는 멈춘 시각이 있어도 줄이 없다.
    @Test func stoppedCollectionNeedsTheFailedStateAndTheTime() {
        #expect(AccountPresentation.collectionFailureLine(Self.collectionUsage(.failed, reason: "unauthorized"))
            == CollectionFailureLine(title: "사용량 조회 실패", reason: "인증 거부", hint: nil))
        for state in [CollectionReading.State.ok, .pending] {
            let usage = Self.collectionUsage(state, reason: "unauthorized", stoppedAtEpoch: 1_800_000_000)
            #expect(AccountPresentation.collectionFailureLine(usage) == nil)
        }
    }

    /// 사유가 없거나 모르는 토큰인 멈춤은 제목과 안내만이고 토큰은 나가지 않는다.
    @Test func stoppedCollectionHidesUnknownReasons() {
        for reason in [nil, "brand-new-reason"] {
            let line = AccountPresentation.collectionFailureLine(
                Self.collectionUsage(.failed, reason: reason, stoppedAtEpoch: 1_800_000_000))
            #expect(line == CollectionFailureLine(title: "사용량 조회 멈춤", reason: nil,
                                                  hint: "다시 로그인하면 재개합니다"))
            #expect(line?.accessibilityText == "사용량 조회 멈춤. 다시 로그인하면 재개합니다")
        }
    }

    /// 접근성 문장은 창 문장, 멈춤과 사유, 재개 안내, 실행 수 줄 순서다.
    @Test func stoppedCollectionJoinsTheCardSentence() {
        let usage = Self.collectionUsage(.failed, reason: "unauthorized", stoppedAtEpoch: 1_800_000_000)
        let label = AccountPresentation.accountCardAccessibilityLabel(row: Self.runnerRow(2, usage: usage),
                                                                      now: Self.now, calendar: Self.calendar)
        #expect(label == "u1. 5시간 사용률 알 수 없음. 주간 창 리셋됨. 사용량 조회 멈춤, 인증 거부. "
            + "다시 로그인하면 재개합니다. 실행 2건 사용 중.")
    }

    // MARK: 읽기 보류 줄

    private static func unreadableUsage(_ kind: String?, reason: String = "credential-unreadable",
                                        state: CollectionReading.State = .failed, stoppedAtEpoch: Double? = nil,
                                        nextIn: TimeInterval? = 1800) -> AccountUsage {
        AccountUsage(id: "u1", fiveHour: .unknown(.windowStale), sevenDay: .resetElapsed, exhaustedUntilEpoch: nil,
                     status: nil,
                     collection: CollectionReading(state: state, reason: reason, attemptedAtEpoch: nil,
                                                   succeededAtEpoch: nil, stoppedAtEpoch: stoppedAtEpoch,
                                                   failureKind: kind,
                                                   nextAttemptAtEpoch: nextIn.map { now.timeIntervalSince1970 + $0 }))
    }

    private static func suspensionLine(_ usage: AccountUsage, retrying: Bool = false,
                                       now: Date = Self.now) -> ReadSuspensionLine? {
        var row = Self.runnerRow(nil, usage: usage)
        row.readRetrying = retrying
        return AccountPresentation.readSuspensionLine(row, now: now, calendar: Self.calendar)
    }

    /// 보류가 끝나는 시각의 기대 문구. 시각 서식은 절대 시각 함수가 따로 시험된다.
    private static func untilText(_ seconds: TimeInterval) -> String {
        AccountPresentation.absoluteResetText(now.addingTimeInterval(seconds), now: now, calendar: calendar)
    }

    /// 자격을 읽지 못한 실패는 종류로 사유 문구를 가르고, 문구가 없는 종류는 판독 실패다.
    @Test func credentialFailureKindNamesTheReason() {
        let phrases: [String?: String] = [
            "untrusted-access": "키체인 접근 거부", "interaction-not-allowed": "키체인 상호작용 불허",
            "timed-out": "키체인 시간 초과", "keychain-locked": "키체인 잠김",
        ]
        let kinds: [String?] = CredentialReadFailureKind.allCases.map(\.rawValue) + [nil, "brand-new-kind"]
        for kind in kinds {
            #expect(AccountPresentation.collectionFailureLine(Self.unreadableUsage(kind))?.reason
                == phrases[kind] ?? "키체인 판독 실패", "\(kind ?? "없음")")
        }
        #expect(AccountPresentation.collectionFailureLine(Self.unreadableUsage("untrusted-access", reason: "rate-limited"))?
            .reason == "요청 제한")
    }

    /// 문구표와 거부 종류의 원시 값은 모두 수집기의 종류에 있다.
    @Test func credentialFailureKindTokensAreKnown() {
        let known = Set(CredentialReadFailureKind.allCases.map(\.rawValue))
        #expect(known.isSuperset(of: AccountPresentation.credentialFailureKindTexts.keys))
        #expect(AccountPresentation.readDenialKinds == [CredentialReadFailureKind.untrustedAccess.rawValue,
                                                        CredentialReadFailureKind.interactionNotAllowed.rawValue])
    }

    /// 키체인 거부로 다음 시도가 미뤄진 계정만 보류가 끝나는 시각과 버튼을 보인다.
    @Test func readSuspensionLineNeedsADenialAndAFutureAttempt() {
        for kind in ["untrusted-access", "interaction-not-allowed"] {
            #expect(Self.suspensionLine(Self.unreadableUsage(kind))
                == ReadSuspensionLine(text: "\(Self.untilText(1800))까지 읽기 보류", offersRetry: true))
        }
        let without = [
            Self.unreadableUsage("timed-out"), Self.unreadableUsage("keychain-locked"), Self.unreadableUsage(nil),
            Self.unreadableUsage("untrusted-access", reason: "rate-limited"),
            Self.unreadableUsage("untrusted-access", nextIn: nil),
            Self.unreadableUsage("untrusted-access", nextIn: 0), Self.unreadableUsage("untrusted-access", nextIn: -1),
            Self.unreadableUsage("untrusted-access", state: .ok),
            Self.unreadableUsage("untrusted-access", stoppedAtEpoch: 1_800_000_000),
            Self.collectionUsage(nil),
        ]
        for usage in without {
            #expect(Self.suspensionLine(usage) == nil, "\(String(describing: usage.collection))")
        }
    }

    /// 보류가 다음 날 끝나면 시각 앞에 「내일」이 붙는다.
    @Test func readSuspensionPastMidnightSaysTomorrow() throws {
        let midnight = try #require(Self.calendar.dateInterval(of: .day, for: Self.now)?.end)
        let late = midnight.addingTimeInterval(-40 * 60)
        let next = midnight.addingTimeInterval(20 * 60)
        let line = try #require(Self.suspensionLine(
            Self.unreadableUsage("interaction-not-allowed", nextIn: next.timeIntervalSince(Self.now)), now: late))
        #expect(line.text.hasPrefix("내일 "))
        #expect(line.text.hasSuffix("까지 읽기 보류"))
    }

    /// 다시 읽는 중에는 진행 문구만이고 버튼이 없다. 실패 줄이 없거나 조회가 멈춘 계정은 줄도 없다.
    @Test func readRetryingReplacesTheSuspension() {
        let retrying = ReadSuspensionLine(text: "다시 읽는 중", offersRetry: false)
        #expect(Self.suspensionLine(Self.unreadableUsage("untrusted-access"), retrying: true) == retrying)
        #expect(Self.suspensionLine(Self.unreadableUsage("untrusted-access", nextIn: -1), retrying: true) == retrying)
        #expect(Self.suspensionLine(Self.unreadableUsage(nil, state: .ok), retrying: true) == nil)
        #expect(Self.suspensionLine(Self.collectionUsage(nil), retrying: true) == nil)
        #expect(Self.suspensionLine(Self.unreadableUsage("untrusted-access", stoppedAtEpoch: 1_800_000_000),
                                    retrying: true) == nil)
    }

    /// 접근성 문장은 창 문장, 실패 줄, 보류 줄, 실행 수 줄 순서다.
    @Test func readSuspensionJoinsTheCardSentence() {
        func label(_ kind: String, retrying: Bool = false) -> String {
            var row = Self.runnerRow(2, usage: Self.unreadableUsage(kind))
            row.readRetrying = retrying
            return AccountPresentation.accountCardAccessibilityLabel(row: row, now: Self.now, calendar: Self.calendar)
        }
        let head = "u1. 5시간 사용률 알 수 없음. 주간 창 리셋됨. 사용량 조회 실패, "
        #expect(label("untrusted-access")
            == head + "키체인 접근 거부. \(Self.untilText(1800))까지 읽기 보류. 실행 2건 사용 중.")
        #expect(label("untrusted-access", retrying: true) == head + "키체인 접근 거부. 다시 읽는 중. 실행 2건 사용 중.")
        #expect(label("timed-out") == head + "키체인 시간 초과. 실행 2건 사용 중.")
    }

    // MARK: 대여 상태

    private static func lendingUsage(_ lending: LendingReading?) -> AccountUsage {
        AccountUsage(id: "cc", fiveHour: .known(utilization: 0.1234, resetsAtEpoch: nil), sevenDay: .unknown(.windowAbsent),
                     exhaustedUntilEpoch: nil, status: "allowed", lending: lending)
    }

    private static func lending(state: LendingReading.State = .closed, reason: String? = "history-short",
                                mode: String? = "auto", untilEpoch: Double? = nil, pWaived: Bool? = false,
                                resetsAtEpoch: Double? = at(24 * 3 + 4).timeIntervalSince1970,
                                lendableBp: Double? = 1200, lentLive: Double? = 1,
                                tripUntilEpoch: Double? = nil) -> LendingReading {
        let nowEpoch = now.timeIntervalSince1970
        return LendingReading(state: state, reason: reason, mode: mode, untilEpoch: untilEpoch, pWaived: pWaived,
                              evaluatedAtEpoch: nowEpoch - 30, resetsAtEpoch: resetsAtEpoch, keepBp: -2300,
                              ceilingBp: 7700, lendableBp: lendableBp, rateBpPerHour: 40, rateSource: "short",
                              pBp: 800, mBp: 1500, netArmed: true, donorReady: true, lentLive: lentLive,
                              tripUntilEpoch: tripUntilEpoch)
    }

    private static func summary(_ lending: LendingReading?) -> LendingLine {
        AccountPresentation.lendingSummary(usage: lendingUsage(lending), now: now, calendar: calendar, locale: locale24h)
    }

    /// 결정이 없으면 닫힘 문장 하나다.
    @Test func lendingWithoutDecisionIsClosed() {
        #expect(Self.summary(nil) == LendingLine(text: "대여 닫힘 \u{2014} 대여 결정이 아직 발행되지 않음"))
    }

    /// 대화형 카드의 대여 줄은 cc-cmds 가 없는 기기에서 결정이 없든 열렸든 닫혔든 비어 있고, 있는 기기에서는 대여 요약
    /// 한 줄이다. 행이 없으면 판정과 무관하게 비어 있다.
    @Test func lendingLinesFollowTheCCCmdsPresence() {
        let lendings: [LendingReading?] = [nil, Self.lending(state: .open, reason: nil), Self.lending()]
        for lending in lendings {
            let row = AccountRow(id: "cc", usage: Self.lendingUsage(lending), showsInMenuBar: true,
                                 role: .lendingEnrolled)
            #expect(AccountPresentation.lendingLines(row: row, ccCmds: .absent, now: Self.now) == [])
            #expect(AccountPresentation.lendingLines(row: row, ccCmds: .present, now: Self.now)
                    == [AccountPresentation.lendingSummary(usage: row.usage, now: Self.now)])
        }
        for presence in [CCCmdsPresence.present, .absent] {
            #expect(AccountPresentation.lendingLines(row: nil, ccCmds: presence, now: Self.now) == [])
        }
    }

    /// 대여 정책의 사유마다 「이유를 알 수 없음」이 아닌 고유 문구가 있다 — 정책에 사유가 늘면 여기서 먼저 걸린다.
    @Test func everyPolicyReasonHasItsOwnSentence() {
        let tokens = LendingReason.allCases.map(\.rawValue)
        #expect(Set(AccountPresentation.lendingReasonTexts.keys) == Set(tokens))
        var texts: Set<String> = []
        for token in tokens {
            let line = Self.summary(Self.lending(reason: token, tripUntilEpoch: Self.at(2).timeIntervalSince1970))
            #expect(line.text.hasPrefix("대여 닫힘 \u{2014} "), "\(token)")
            #expect(!line.text.contains(AccountPresentation.lendingUnknownReasonText), "\(token)")
            #expect(!line.text.contains(token), "\(token)")
            texts.insert(line.text)
        }
        #expect(texts.count == tokens.count)
        for reason in ["mystery", nil] {
            #expect(Self.summary(Self.lending(reason: reason)).text == "대여 닫힘 \u{2014} 이유를 알 수 없음")
        }
    }

    @Test func autoLendingOffHasItsLabel() {
        #expect(AccountPresentation.lendingReasonTexts["auto-lending-off"] == "자동 대여 꺼짐")
        #expect(Self.summary(Self.lending(reason: LendingReason.autoLendingOff.rawValue)).text
                    == "대여 닫힘 \u{2014} 자동 대여 꺼짐")
    }

    @Test func closedSentencesFollowThePhraseTable() {
        let text = { (reason: String, resetsAt: Double?, tripUntil: Double?) in
            Self.summary(Self.lending(reason: reason, resetsAtEpoch: resetsAt, tripUntilEpoch: tripUntil))
        }
        let week = Self.at(24 * 3 + 4).timeIntervalSince1970
        #expect(text("horizon", week, nil).text == "대여 닫힘 \u{2014} 주간 리셋(10/13(화) 18:00) 36시간 전부터 열 수 있음")
        #expect(text("horizon", nil, nil).text == "대여 닫힘 \u{2014} 주간 리셋 36시간 전부터 열 수 있음")
        #expect(text("history-short", week, nil).text == "대여 닫힘 \u{2014} 사용 기록이 12시간 쌓이면 열 수 있음")
        #expect(text("five-hour-cap", week, nil) == LendingLine(text: "대여 닫힘 \u{2014} 5시간 사용률이 50% 이상이라 멈춤"))
        let trip = text("trip-wire", week, Self.at(26).timeIntervalSince1970)
        #expect(trip == LendingLine(text: "대여 닫힘 \u{2014} 5시간 사용이 차서 내일 16:00까지 멈춤", isWarning: true))
        #expect(text("trip-wire", week, nil) == LendingLine(text: "대여 닫힘 \u{2014} 5시간 사용이 차서 멈춤", isWarning: true))
        #expect(text("no-donor", week, nil).text == "대여 닫힘 \u{2014} 지금 빌려 올 기증 계정이 없음")
        #expect(text("no-donor", week, nil).isWarning == false)
    }

    @Test func openSentenceShowsLendableAmountAndLeases() {
        let open = { (lendable: Double?, lent: Double?) in
            Self.summary(Self.lending(state: .open, reason: nil, lendableBp: lendable, lentLive: lent)).text
        }
        #expect(open(1200, 1) == "대여 열림 \u{2014} 빌려 줄 수 있는 양 주간 12% \u{00B7} 임대 1건")
        #expect(open(1299.9, 2) == "대여 열림 \u{2014} 빌려 줄 수 있는 양 주간 12% \u{00B7} 임대 2건")
        #expect(open(1200, 0) == "대여 열림 \u{2014} 빌려 줄 수 있는 양 주간 12%")
        #expect(open(1200, nil) == "대여 열림 \u{2014} 빌려 줄 수 있는 양 주간 12%")
        #expect(open(100, 0) == "대여 열림 \u{2014} 빌려 줄 수 있는 양 주간 1%")
        #expect(open(50, 0) == "대여 열림 \u{2014} 빌려 줄 수 있는 양 주간 1% 미만")
        #expect(open(0, 0) == "대여 열림 \u{2014} 빌려 줄 수 있는 양 주간 없음")
        #expect(open(-350, 0) == "대여 열림 \u{2014} 빌려 줄 수 있는 양 주간 없음")
        #expect(open(nil, 0) == "대여 열림 \u{2014} 빌려 줄 수 있는 양 주간 모름")
        #expect(Self.summary(Self.lending(state: .open, reason: nil)).isWarning == false)
    }

    /// 강제 열기는 기한을, 사람 몫 예약이 꺼졌으면 경고 토막을 덧붙이고 줄 전체가 경고다.
    @Test func forcedOpenAndWaiverWarning() {
        let forced = Self.summary(Self.lending(state: .open, reason: nil, mode: "open",
                                               untilEpoch: Self.at(1).timeIntervalSince1970, pWaived: true))
        #expect(forced == LendingLine(text: "대여 열림 \u{2014} 빌려 줄 수 있는 양 주간 12% \u{00B7} 임대 1건"
                                          + " \u{00B7} 강제 열기 15:00까지 \u{00B7} 사람 몫 예약 없음", isWarning: true))
        let noDeadline = Self.summary(Self.lending(state: .open, reason: nil, mode: "open", lentLive: 0))
        #expect(noDeadline.text == "대여 열림 \u{2014} 빌려 줄 수 있는 양 주간 12% \u{00B7} 강제 열기")
        let closed = Self.summary(Self.lending(reason: "headroom", pWaived: true))
        #expect(closed == LendingLine(text: "대여 닫힘 \u{2014} 무인 계정들에 여유가 있어 빌려 줄 필요 없음"
                                          + " \u{00B7} 사람 몫 예약 없음", isWarning: true))
        #expect(Self.summary(Self.lending(reason: "override-close", mode: "close")).text
            == "대여 닫힘 \u{2014} 강제로 닫아 둠")
    }

    /// 어느 사유·상태 조합의 문장에도 정책 내부 이름, `bp`, 음수가 나오지 않는다.
    @Test func lendingSentencesCarryNoInternalNames() {
        let reasons: [String?] = LendingReason.allCases.map(\.rawValue) + ["mystery", nil]
        let forbidden = ["horizon", "keep", "r_12h", "net_armed", "donor_ready", "bp"]
        var lendings: [LendingReading?] = [nil]
        for state in [LendingReading.State.open, .closed] {
            for reason in reasons {
                for mode in ["auto", "open", "close", nil] {
                    for pWaived in [true, false, nil] {
                        for lendable in [-500, 0, 50, 3200, nil] as [Double?] {
                            lendings.append(Self.lending(
                                state: state, reason: reason, mode: mode,
                                untilEpoch: Self.at(3).timeIntervalSince1970, pWaived: pWaived,
                                lendableBp: lendable, lentLive: -1, tripUntilEpoch: Self.at(2).timeIntervalSince1970))
                        }
                    }
                }
            }
        }
        for lending in lendings {
            let text = Self.summary(lending).text
            for word in forbidden { #expect(!text.contains(word), "\(text)") }
            #expect(text.range(of: "-[0-9]", options: .regularExpression) == nil, "\(text)")
        }
    }

    @Test func lendingConstantsMatchPolicy() {
        #expect(Int64(AccountPresentation.lendingFiveHourCapBp) == LendingPolicyConfig.fiveHourCapBp)
        #expect(Double(AccountPresentation.lendingHorizonHours) == LendingPolicyConfig.horizonHours)
        #expect(Int64(AccountPresentation.lendingHistoryHours * 3600) == LendingPolicyConfig.historySeconds)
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

    /// 한도 없음 장면은 지금 발행본과 같은 모양이다 — 계정 아홉이 모두 주간 행 하나, 제목은 cc 주간 61%, 대여는
    /// 닫힘 한 줄, 예상 소진이 보이는 계정이 하나 있다. 차용 장면의 제목은 기증자 주간을 따른다.
    @Test func unlimitedFixtureScenesFollowTheWeek() {
        let scene = MenuFixture.unlimited.scene(now: Self.now)
        let rows = AccountPresentation.rows(usage: scene.usage, config: scene.config)
        #expect(rows.count == 9)
        #expect(rows.allSatisfy { AccountPresentation.visibleWindows($0.usage) == [.sevenDay] })
        let title = AccountPresentation.menuBarTitle(rows: rows, interactiveID: scene.interactiveAccountID,
                                                     borrow: scene.borrow, now: Self.now,
                                                     differentiateWithoutColor: false, fits: { _ in true },
                                                     calendar: Self.calendar)
        #expect(title.value == "61%")
        #expect(title.accessibilityLabel == "cc-lane, 대화형 cc 주간 사용률 61퍼센트")
        let interactive = AccountPresentation.interactiveRow(rows: rows, interactiveID: scene.interactiveAccountID)
        let lending = interactive.map {
            AccountPresentation.lendingSummary(usage: $0.usage, now: Self.now, calendar: Self.calendar,
                                               locale: Self.locale24h)
        }
        #expect(lending?.text.hasPrefix("대여 닫힘 \u{2014} 주간 리셋(") == true)
        let ahead = rows.filter {
            AccountPresentation.windowPace($0.usage.sevenDay, span: .sevenDay, now: Self.now).projectedExhaustion != nil
        }
        #expect(ahead.count == 1)

        let borrowed = MenuFixture.unlimitedBorrowed.scene(now: Self.now)
        let borrowedRows = AccountPresentation.rows(usage: borrowed.usage, config: borrowed.config)
        let borrowedTitle = AccountPresentation.menuBarTitle(rows: borrowedRows,
                                                             interactiveID: borrowed.interactiveAccountID,
                                                             borrow: borrowed.borrow, now: Self.now,
                                                             differentiateWithoutColor: false, fits: { _ in true },
                                                             calendar: Self.calendar)
        #expect(borrowedTitle.value == "31%")
        #expect(borrowedTitle.accessibilityLabel.contains("주간 사용률 31퍼센트"))
    }

    /// 판정 전 장면 셋의 제목은 cc 주간, 모름, 기증자 주간이다. 목록에는 판정 전(조회 정상·실패)과 판정된 계정이 함께
    /// 있다.
    @Test func undeterminedFixtureScenes() {
        for (fixture, value) in [(MenuFixture.undetermined, "87%"), (.undeterminedFailed, "?"),
                                 (.undeterminedBorrowed, "31%")] {
            let scene = fixture.scene(now: Self.now)
            let rows = AccountPresentation.rows(usage: scene.usage, config: scene.config)
            let title = AccountPresentation.menuBarTitle(rows: rows, interactiveID: scene.interactiveAccountID,
                                                         borrow: scene.borrow, now: Self.now,
                                                         differentiateWithoutColor: false, fits: { _ in true },
                                                         calendar: Self.calendar)
            #expect(title.value == value, "\(fixture)")

            let listed = AccountPresentation.orderedAccountRows(rows: rows, interactiveID: scene.interactiveAccountID,
                                                                borrow: scene.borrow).map(\.usage)
            #expect(listed.contains { AccountPresentation.fiveHourUndetermined($0) }, "\(fixture)")
            #expect(listed.contains { $0.fiveHourLimit == .unknown && $0.collection?.state == .failed }, "\(fixture)")
            #expect(listed.contains { $0.fiveHourLimit == .limited }, "\(fixture)")
            #expect(listed.contains { $0.fiveHourLimit == .unlimited }, "\(fixture)")
        }
    }
#endif
}
