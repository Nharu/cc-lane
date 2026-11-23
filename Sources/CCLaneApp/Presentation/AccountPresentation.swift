import Foundation
import CCLaneKit

/// 드롭다운의 계정 행 하나.
struct AccountRow: Identifiable, Equatable, Sendable {
    /// 계정 slug. 사용량 파일의 `id` 와 config 의 slug 는 같은 이름공간이다.
    let id: String
    let usage: AccountUsage
    /// 어느 레인 우선순위에도 없는 계정. 스왑 대상이 아니고 사용량만 본다.
    let isMonitorOnly: Bool
    /// 「메뉴에 표시」 토글 — 드롭다운에 이 계정 카드를 보인다.
    let showsInMenuBar: Bool
    /// 이 계정을 우선순위에 올린 레인.
    let lanes: [String]
    /// 리셋권 요약 줄. 보유가 없거나 기록이 없으면 `nil`, 기록을 읽지 못했으면 그 사실이다.
    var resetPassLine: String? = nil
    var resetPassBadges: [ResetPassBadge] = []
    /// 보유 리셋권, 만료가 이른 순. 카드의 리셋권 메뉴가 쓴다.
    var resetPassesHeld: [ResetPass] = []
}

/// 드롭다운 계정 목록의 정렬 기준. 사례 순서가 메뉴 항목 순서이고, 원값이 설정 파일에 적히는 문자열이다.
enum AccountSortOrder: String, CaseIterable, Equatable, Sendable {
    case id
    case fiveHourRoom
    case weeklyResetSoon
    case weeklyRoom

    /// 정렬 메뉴의 항목 문구.
    var menuTitle: String {
        switch self {
        case .id: return "id 순"
        case .fiveHourRoom: return "5시간 여유 큰 순"
        case .weeklyResetSoon: return "주간 리셋 임박 순"
        case .weeklyRoom: return "주간 여유 큰 순"
        }
    }

    /// 계정 절 제목에 붙는 기준 이름. id 순은 붙지 않는다.
    var titleSuffix: String? {
        switch self {
        case .id: return nil
        case .fiveHourRoom: return "5시간 여유순"
        case .weeklyResetSoon: return "주간 리셋 임박순"
        case .weeklyRoom: return "주간 여유순"
        }
    }
}

/// 사용률 단계. 제목과 드롭다운의 게이지가 같은 문턱을 쓴다.
enum UsageTier: Equatable, Sendable {
    case normal
    /// 경고 — 주황.
    case elevated
    /// 위험 — 빨강. 알림 권한 경로의 경고 문턱과 같은 값이다.
    case critical

    static let elevatedUtilization = 0.70
    static var criticalUtilization: Double { EngineState.warningUtilization }

    init(utilization: Double) {
        if utilization >= Self.criticalUtilization {
            self = .critical
        } else if utilization >= Self.elevatedUtilization {
            self = .elevated
        } else {
            self = .normal
        }
    }
}

/// 상단바 제목. 그리는 쪽은 이 값만 보고 링과 세 토막의 글자를 한 이미지로 그린다 — 표지는 기본 글자색,
/// 값 토막은 단계 색, 리셋 토막은 보조 글자색이다.
struct MenuBarTitle: Equatable, Sendable {
    /// 링의 모양.
    enum Ring: Equatable, Sendable {
        /// 바탕 고리 위에 사용률 호.
        case utilization(Double)
        /// 점선 고리 — 판독을 모른다.
        case unknown
        /// 바탕 고리만 — 리셋이 지났거나 반환 중이다.
        case baseline
    }

    /// 차용·반환 표지 `cc→u3` / `cc←u3`. 차용이 없으면 `nil`.
    let prefix: String?
    /// 값 토막 — `42%`, `?`, `리셋`, `…`, `!`, 「색 없이 구분」이 켜진 위험은 `93% !`.
    let value: String
    /// 홈 리셋 토막 — `14:30`, `일 14:30`, `10/17`, `--:--`, `리셋됨`. 없으면 `nil`.
    let reset: String?
    let ring: Ring
    /// 링의 호와 값 토막의 색. `nil` 이면 둘 다 기본 글자색이다.
    let tone: UsageTier?
    /// 상태 버튼의 접근성 제목으로 닿는 문장.
    let accessibilityLabel: String

    /// 세 토막을 이은 글자. 표지와 값은 공백, 리셋은 ` · ` 로 잇는다.
    var text: String {
        var text = prefix.map { "\($0) \(value)" } ?? value
        if let reset { text += " \u{00B7} \(reset)" }
        return text
    }
}

/// 차용 중 대화형 카드가 취하는 모양.
enum InteractiveCardMode: Equatable, Sendable {
    /// 차용이 없다 — 대화형 계정의 창 게이지를 보인다.
    case gauges
    /// 차용 시작 중·차용 중 — 막대 없이 기증자로 동작한다는 사실만 보인다.
    case borrowed(donorID: String)
    /// 반환 중 — 막대 없이 되돌리는 중이라는 사실만 보인다.
    case returning(donorID: String)
}

/// 대화형 카드 아래 대여 상태의 한 줄. 읽기 전용이다.
struct LendingLine: Equatable, Sendable {
    let text: String
    /// 경고 — 주황으로 보인다.
    var isWarning = false
}

/// 머리말 오른쪽의 갱신 표지.
struct UpdateMark: Equatable, Sendable {
    let text: String
    /// 마지막 틱이 오래됐다 — 주황으로 보인다.
    let isStale: Bool
}

/// 판독 결과와 정책에서 행을 파생하는 순수 함수들과 글자 서식.
enum AccountPresentation {
    /// 인벤토리의 대화형 예약 행 id 를 코어가 넘기기 전과, 넘긴 값이 비었을 때의 대화형 계정.
    static let defaultInteractiveAccountID = "cc"
    /// 제목과 차용 카드에 쓰는 레인 글자. 대화형 계정 id 와 무관하게 레인 이름 그대로다.
    static let laneLabel = "cc"
    /// 기증자 id 가 이 길이를 넘으면 가운데를 줄인다.
    static let donorIDDisplayLimit = 6
    /// 머리말이 `갱신 HH:mm` 대신 `n분 전 갱신` 으로 바꾸는 경과 시간.
    static let updateStaleAfter: TimeInterval = 120

    private static let weekdayLetters = ["일", "월", "화", "수", "목", "금", "토"]

    /// 계정 집합 = 사용량 파일의 계정 ∪ config 우선순위의 slug. 이름순.
    ///
    /// 한쪽만 쓰면 사라지는 계정이 생긴다 — 우선순위에만 있고 아직 사용량이 발행되지 않은 계정,
    /// 사용량은 발행되지만 어느 레인에도 오르지 않은(monitor-only) 계정.
    static func accountIDs(usage: UsageSnapshot, config: PolicyConfig) -> [String] {
        usage.accountIDs.union(config.pooledSlugs).sorted()
    }

    /// `resetPasses` 가 `nil` 이면 기록을 읽지 않은 것이고 리셋권 칸은 비어 있다. `now` 는 epoch 초다.
    static func rows(usage: UsageSnapshot, config: PolicyConfig, resetPasses: ResetPassRead? = nil, now: Int64 = 0,
                     calendar: Calendar = .autoupdatingCurrent) -> [AccountRow] {
        var record: ResetPassRecord?
        var alerts: [ResetPassAlert] = []
        if case .present(let present)? = resetPasses {
            record = present
            alerts = ResetPassPresentation.alerts(record: present, usage: usage, now: now, calendar: calendar)
        }
        return accountIDs(usage: usage, config: config).map { id in
            var row = AccountRow(id: id,
                                 usage: usage.usage(for: id),
                                 isMonitorOnly: config.isMonitorOnly(id),
                                 showsInMenuBar: config.showsInMenuBar(id),
                                 lanes: config.lanes(containing: id))
            if case .unreadable? = resetPasses {
                row.resetPassLine = ResetPassPresentation.unreadableLine
            } else if let record {
                let held = record.held(account: id, now: now)
                row.resetPassesHeld = held
                row.resetPassLine = ResetPassPresentation.summaryLine(held: held, now: now, calendar: calendar)
                row.resetPassBadges = ResetPassPresentation.badges(account: id, alerts: alerts)
            }
            return row
        }
    }

    /// 창 하나의 표시 문자열. unknown 은 `?` 이며 결코 `0%` 로 보이지 않는다.
    /// 사용률은 클램프하지 않는다 — 100 을 넘는 값이 그대로 보인다.
    static func percentText(_ reading: WindowReading) -> String {
        switch reading {
        case .known(let utilization, _):
            return "\(percentValue(utilization))%"
        case .resetElapsed:
            return "리셋"
        case .unknown:
            return "?"
        }
    }

    static func percentValue(_ utilization: Double) -> Int {
        Int((utilization * 100).rounded())
    }

    /// 창 판독의 단계. 모름과 리셋 경과는 단계가 없다.
    static func tier(_ reading: WindowReading) -> UsageTier? {
        reading.knownUtilization.map(UsageTier.init(utilization:))
    }

    // MARK: - 제목

    /// 상단바 제목. 차용이 없으면 대화형 계정의 5시간 사용률 하나, 차용 중에는 기증자의 사용률과
    /// 표지 `cc→u3`, 반환 중에는 `cc←u3 …` 와 홈 리셋 시각이다.
    ///
    /// `fits` 는 그리는 쪽이 재는 폭 판정이다 — 거짓이면 리셋 시각의 요일을 떼고 다시 만든다.
    /// 퍼센트와 화살표는 떼지 않는다. `calendar` 는 시험이 시간대를 고정하기 위한 것이고 앱은
    /// 기본값을 쓴다.
    static func menuBarTitle(rows: [AccountRow], interactiveID: String, borrow: BorrowDisplay?, now: Date,
                             differentiateWithoutColor: Bool, fits: (String) -> Bool,
                             calendar: Calendar = .autoupdatingCurrent) -> MenuBarTitle {
        guard let borrow else {
            return interactiveTitle(rows: rows, interactiveID: interactiveID,
                                    differentiateWithoutColor: differentiateWithoutColor)
        }
        return borrowTitle(borrow, now: now, differentiateWithoutColor: differentiateWithoutColor,
                           fits: fits, calendar: calendar)
    }

    private static func interactiveTitle(rows: [AccountRow], interactiveID: String,
                                         differentiateWithoutColor: Bool) -> MenuBarTitle {
        guard let row = rows.first(where: { $0.id == interactiveID }) else {
            return MenuBarTitle(prefix: nil, value: "?", reset: nil, ring: .unknown, tone: nil,
                                accessibilityLabel: "cc-lane, 대화형 계정 사용량 없음")
        }
        switch row.usage.fiveHour {
        case .known(let utilization, _):
            let tier = UsageTier(utilization: utilization)
            var value = percentText(row.usage.fiveHour)
            if tier == .critical, differentiateWithoutColor { value += " !" }
            var label = "cc-lane, 대화형 \(interactiveID) 5시간 사용률 \(percentValue(utilization))퍼센트"
            if let suffix = tierAccessibilitySuffix(tier) { label += suffix }
            return MenuBarTitle(prefix: nil, value: value, reset: nil, ring: .utilization(utilization), tone: tier,
                                accessibilityLabel: label)
        case .unknown:
            return MenuBarTitle(prefix: nil, value: "?", reset: nil, ring: .unknown, tone: nil,
                                accessibilityLabel: "cc-lane, 대화형 \(interactiveID) 사용률을 알 수 없음")
        case .resetElapsed:
            return MenuBarTitle(prefix: nil, value: "리셋", reset: nil, ring: .baseline, tone: nil,
                                accessibilityLabel: "cc-lane, 대화형 \(interactiveID) 5시간 창 리셋됨")
        }
    }

    private static func borrowTitle(_ borrow: BorrowDisplay, now: Date, differentiateWithoutColor: Bool,
                                    fits: (String) -> Bool, calendar: Calendar) -> MenuBarTitle {
        let donor = abbreviatedDonorID(borrow.donorID)
        let resetSpoken = accessibilityResetText(borrow.homeResetsAt, now: now, calendar: calendar)

        /// 제목 끝의 리셋 구간. 차용 시작 중·차용 중은 모름과 지남도 적고, 반환 중은 미래일 때만 붙인다.
        func resetSuffix(dropWeekday: Bool) -> String? {
            switch borrow.stage {
            case .borrowing, .borrowed:
                guard let at = borrow.homeResetsAt else { return "--:--" }
                if at <= now { return "리셋됨" }
                return resetText(resetsAt: at, now: now, calendar: calendar, dropWeekday: dropWeekday)
            case .returning:
                guard let at = borrow.homeResetsAt, at > now else { return nil }
                return resetText(resetsAt: at, now: now, calendar: calendar, dropWeekday: dropWeekday)
            }
        }

        let prefix: String
        let value: String
        let ring: MenuBarTitle.Ring
        let tone: UsageTier?
        let label: String
        switch borrow.stage {
        case .borrowing:
            prefix = "\(laneLabel)\u{2192}\(donor)"
            value = "\u{2026}"
            ring = self.ring(for: borrow.donorFiveHour)
            tone = tier(borrow.donorFiveHour)
            label = "cc-lane, \(laneLabel) 가 \(borrow.donorID) 를 빌리는 중, 홈 리셋 \(resetSpoken)"
        case .borrowed:
            prefix = "\(laneLabel)\u{2192}\(donor)"
            let spoken = "cc-lane, 차용 중, \(laneLabel) 가 \(borrow.donorID) 를 쓰는 중"
            switch borrow.donorFiveHour {
            case .known(let utilization, _):
                let tier = UsageTier(utilization: utilization)
                var text = percentText(borrow.donorFiveHour)
                if tier == .critical, differentiateWithoutColor { text += " !" }
                value = text
                ring = .utilization(utilization)
                tone = tier
                label = "\(spoken), 5시간 사용률 \(percentValue(utilization))퍼센트, 홈 리셋 \(resetSpoken)"
            case .unknown:
                value = "?"
                ring = .unknown
                tone = nil
                label = "\(spoken), 사용률을 알 수 없음, 홈 리셋 \(resetSpoken)"
            case .resetElapsed:
                value = "리셋"
                ring = .baseline
                tone = nil
                label = "\(spoken), 5시간 창 리셋됨, 홈 리셋 \(resetSpoken)"
            }
        case .returning:
            prefix = "\(laneLabel)\u{2190}\(donor)"
            ring = .baseline
            if borrow.publishOverdue {
                value = "!"
                tone = .elevated
                label = "cc-lane, \(borrow.donorID) 반환 발행이 확인되지 않음"
            } else {
                value = "\u{2026}"
                tone = nil
                var spoken = "cc-lane, \(borrow.donorID) 를 \(laneLabel) 로 반환 중"
                if let at = borrow.homeResetsAt, at > now { spoken += ", 홈 리셋 \(resetSpoken)" }
                label = spoken
            }
        }

        func compose(dropWeekday: Bool) -> MenuBarTitle {
            MenuBarTitle(prefix: prefix, value: value, reset: resetSuffix(dropWeekday: dropWeekday), ring: ring,
                         tone: tone, accessibilityLabel: label)
        }
        var title = compose(dropWeekday: false)
        if !fits(title.text) { title = compose(dropWeekday: true) }
        return title
    }

    private static func ring(for reading: WindowReading) -> MenuBarTitle.Ring {
        switch reading {
        case .known(let utilization, _): return .utilization(utilization)
        case .unknown: return .unknown
        case .resetElapsed: return .baseline
        }
    }

    private static func tierAccessibilitySuffix(_ tier: UsageTier) -> String? {
        switch tier {
        case .normal: return nil
        case .elevated: return ", 경고"
        case .critical: return ", 위험"
        }
    }

    /// 여섯 글자를 넘는 기증자 id 는 가운데를 줄여 여섯 글자로 만든다.
    static func abbreviatedDonorID(_ id: String) -> String {
        guard id.count > donorIDDisplayLimit else { return id }
        let head = id.prefix(3)
        let tail = id.suffix(2)
        return "\(head)\u{2026}\(tail)"
    }

    /// 제목의 홈 리셋 시각 — 시스템 설정과 무관하게 항상 24시간이다. 같은 날이면 `HH:mm`,
    /// 1–6일 뒤면 `<요일 한 글자> HH:mm`, 7일 이상이면 `M/d`. `dropWeekday` 는 폭이 모자랄 때
    /// 요일만 뗀다.
    static func resetText(resetsAt: Date, now: Date, calendar: Calendar = .autoupdatingCurrent,
                          dropWeekday: Bool = false) -> String {
        let days = dayDistance(from: now, to: resetsAt, calendar: calendar)
        let parts = calendar.dateComponents([.hour, .minute, .weekday, .month, .day], from: resetsAt)
        let clock = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        if days <= 0 { return clock }
        if days < 7 {
            if dropWeekday { return clock }
            return "\(weekdayLetter(parts.weekday)) \(clock)"
        }
        return "\(parts.month ?? 0)/\(parts.day ?? 0)"
    }

    /// 접근성 문장의 홈 리셋 `<R>`: `오늘 14시 30분`, `<요일>요일 9시 00분`, `10월 13일`, `시각 모름`, `지남`.
    static func accessibilityResetText(_ resetsAt: Date?, now: Date,
                                       calendar: Calendar = .autoupdatingCurrent) -> String {
        guard let resetsAt else { return "시각 모름" }
        if resetsAt <= now { return "지남" }
        let days = dayDistance(from: now, to: resetsAt, calendar: calendar)
        let parts = calendar.dateComponents([.hour, .minute, .weekday, .month, .day], from: resetsAt)
        let clock = spokenClock(parts)
        if days <= 0 { return "오늘 \(clock)" }
        if days < 7 { return "\(weekdayLetter(parts.weekday))요일 \(clock)" }
        return "\(parts.month ?? 0)월 \(parts.day ?? 0)일"
    }

    /// 드롭다운 접근성 문장의 시각. 같은 날은 `14시 30분` 이고 그 밖은 리셋 `<R>` 과 같다.
    static func accessibilityTimeText(_ date: Date, now: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        if dayDistance(from: now, to: date, calendar: calendar) == 0 {
            return spokenClock(calendar.dateComponents([.hour, .minute], from: date))
        }
        return accessibilityResetText(date, now: now, calendar: calendar)
    }

    private static func spokenClock(_ parts: DateComponents) -> String {
        String(format: "%d시 %02d분", parts.hour ?? 0, parts.minute ?? 0)
    }

    private static func weekdayLetter(_ weekday: Int?) -> String {
        guard let weekday, (1...7).contains(weekday) else { return "" }
        return weekdayLetters[weekday - 1]
    }

    /// 두 시각이 속한 날의 거리(일). 자정 경계에서 바뀐다.
    static func dayDistance(from now: Date, to date: Date, calendar: Calendar) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    }

    // MARK: - 드롭다운 서식

    /// 리셋까지 남은 시간. `nil` 은 `—`, 지났으면 `리셋됨`, 1분 안이면 `1분 미만`, 그 밖은 분을 올림해
    /// `m분 후` / `h시간 r분 후` / `d일 hh시간 후` 다. 초는 보이지 않는다.
    static func countdownText(resetsAt: Date?, now: Date) -> String {
        guard let resetsAt else { return "\u{2014}" }
        let seconds = resetsAt.timeIntervalSince(now)
        if seconds <= 0 { return "리셋됨" }
        if seconds < 60 { return "1분 미만" }
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes < 60 { return "\(minutes)분 후" }
        let hours = minutes / 60
        let rest = minutes % 60
        if hours < 24 { return rest == 0 ? "\(hours)시간 후" : "\(hours)시간 \(rest)분 후" }
        let days = hours / 24
        let restHours = hours % 24
        return restHours == 0 ? "\(days)일 후" : "\(days)일 \(restHours)시간 후"
    }

    /// 창 판독의 남은 시간 칸. 모름은 빈 글자, 리셋 경과는 `리셋됨` 이고 그 밖은 `countdownText` 다.
    static func countdownText(_ reading: WindowReading, now: Date) -> String {
        switch reading {
        case .known(_, let resetsAtEpoch):
            return countdownText(resetsAt: resetsAtEpoch.map(Date.init(timeIntervalSince1970:)), now: now)
        case .resetElapsed:
            return "리셋됨"
        case .unknown:
            return ""
        }
    }

    /// 드롭다운의 절대 시각. 같은 날 `HH:mm`, 다음 날 `내일 HH:mm`, 그 밖 `M/d(E) HH:mm`. 시각은
    /// 시스템 로캘과 12·24시간 설정을 따른다.
    static func absoluteResetText(_ date: Date, now: Date, calendar: Calendar = .autoupdatingCurrent,
                                  locale: Locale = .autoupdatingCurrent) -> String {
        let clock = date.formatted(
            Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute())
        let days = dayDistance(from: now, to: date, calendar: calendar)
        if days == 0 { return clock }
        if days == 1 { return "내일 \(clock)" }
        let parts = calendar.dateComponents([.month, .day, .weekday], from: date)
        return "\(parts.month ?? 0)/\(parts.day ?? 0)(\(weekdayLetter(parts.weekday))) \(clock)"
    }

    /// 머리말의 갱신 표지. 120초 안이면 `갱신 HH:mm`, 그보다 오래면 `n분 전 갱신`, 틱이 없었으면 `nil`.
    static func updateMark(lastTickAt: Date?, now: Date, calendar: Calendar = .autoupdatingCurrent,
                           locale: Locale = .autoupdatingCurrent) -> UpdateMark? {
        guard let lastTickAt else { return nil }
        let age = now.timeIntervalSince(lastTickAt)
        if age <= updateStaleAfter {
            let clock = lastTickAt.formatted(
                Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute())
            return UpdateMark(text: "갱신 \(clock)", isStale: false)
        }
        return UpdateMark(text: "\(Int(age / 60))분 전 갱신", isStale: true)
    }

    /// 차용 카드의 홈 리셋 줄. 창 이름은 `homeResetWindow` 가 있을 때만 붙는다.
    static func homeResetLine(_ borrow: BorrowDisplay, now: Date, calendar: Calendar = .autoupdatingCurrent,
                              locale: Locale = .autoupdatingCurrent) -> String {
        guard let at = borrow.homeResetsAt else { return "홈 리셋 시각 모름" }
        if at <= now { return "홈 리셋됨 \u{00B7} 반환 조건을 기다립니다" }
        let window: String
        switch borrow.homeResetWindow {
        case .fiveHour: window = "5시간 "
        case .sevenDay: window = "주간 "
        case nil: window = ""
        }
        let absolute = absoluteResetText(at, now: now, calendar: calendar, locale: locale)
        return "홈 \(window)리셋 \(absolute) \u{00B7} \(countdownText(resetsAt: at, now: now))"
    }

    // MARK: - 드롭다운 구조

    /// 대화형 카드의 모양. 차용 시작 중과 차용 중은 같다.
    static func interactiveCardMode(borrow: BorrowDisplay?) -> InteractiveCardMode {
        guard let borrow else { return .gauges }
        switch borrow.stage {
        case .borrowing, .borrowed: return .borrowed(donorID: borrow.donorID)
        case .returning: return .returning(donorID: borrow.donorID)
        }
    }

    /// 대화형 계정의 행. 토글과 무관하게 늘 카드로 보인다.
    static func interactiveRow(rows: [AccountRow], interactiveID: String) -> AccountRow? {
        rows.first { $0.id == interactiveID }
    }

    /// 차용 중 기증자의 행. 서드파티 트래커가 그 행을 내지 않으면 `nil` 이다.
    static func donorRow(rows: [AccountRow], borrow: BorrowDisplay?) -> AccountRow? {
        guard let borrow else { return nil }
        return rows.first { $0.id == borrow.donorID }
    }

    /// 계정 목록의 카드 순서. 차용 중이면 기증자가 맨 앞에 고정되고 토글이 꺼져 있어도 보인다.
    /// 대화형 계정은 자기 카드가 따로 있어 빠지고, 나머지는 토글이 켜진 것만 `sort` 기준으로 늘어선다.
    ///
    /// `.id` 는 입력 순서 그대로다 — 입력 행은 이름순으로 만들어진다. 다른 기준은 정렬 값을 아는 행이
    /// 모르는 행보다 앞이고, 둘 다 알면 값이 작은 쪽이 앞이며, 값이 같거나 둘 다 모르면 id 의 문자열
    /// 비교로 정한다. 정렬의 안정성에 기대지 않는다.
    static func orderedAccountRows(rows: [AccountRow], interactiveID: String, borrow: BorrowDisplay?,
                                   sort: AccountSortOrder = .id) -> [AccountRow] {
        var ordered: [AccountRow] = []
        if let donor = donorRow(rows: rows, borrow: borrow) { ordered.append(donor) }
        let listed = rows.filter { row in
            row.id != interactiveID && row.id != borrow?.donorID && row.showsInMenuBar
        }
        guard sort != .id else { return ordered + listed }
        let keyed = listed.map { (row: $0, value: sortValue($0, sort)) }
        ordered += keyed.sorted { lhs, rhs in
            switch (lhs.value, rhs.value) {
            case let (left?, right?) where left != right: return left < right
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.row.id < rhs.row.id
            }
        }.map(\.row)
        return ordered
    }

    /// 행의 정렬 값. `nil` 은 값을 모르는 행이고 목록 맨 뒤로 간다.
    ///
    /// 여유 기준은 창의 사용률(클램프하지 않은 원값)이고, 리셋이 지난 창은 0 이다. 리셋 임박 기준은
    /// 주간 창의 리셋 시각이고, 시각이 없는 판독과 리셋이 지난 창은 모르는 값이다. 판독 불명은 어느
    /// 기준에서도 모르는 값이다.
    static func sortValue(_ row: AccountRow, _ order: AccountSortOrder) -> Double? {
        switch order {
        case .id:
            return nil
        case .fiveHourRoom:
            return roomValue(row.usage.fiveHour)
        case .weeklyRoom:
            return roomValue(row.usage.sevenDay)
        case .weeklyResetSoon:
            if case .known(_, let resetsAtEpoch?) = row.usage.sevenDay { return resetsAtEpoch }
            return nil
        }
    }

    private static func roomValue(_ reading: WindowReading) -> Double? {
        switch reading {
        case .known(let utilization, _): return utilization
        case .resetElapsed: return 0
        case .unknown: return nil
        }
    }

    /// 계정 절의 제목. id 순이면 「계정」, 다른 기준이면 그 이름이 가운뎃점 뒤에 붙는다.
    static func accountSectionTitle(_ order: AccountSortOrder) -> String {
        guard let suffix = order.titleSuffix else { return "계정" }
        return "계정 \u{00B7} \(suffix)"
    }

    /// 꼬리말의 `숨긴 계정 n개`. 대화형 계정과 기증자는 토글이 꺼져 있어도 보이므로 세지 않는다.
    static func hiddenCount(rows: [AccountRow], interactiveID: String, borrow: BorrowDisplay?) -> Int {
        rows.filter { row in
            row.id != interactiveID && row.id != borrow?.donorID && !row.showsInMenuBar
        }.count
    }

    // MARK: - 드롭다운 접근성

    /// 계정 카드 한 요소의 문장. 기증자는 id 뒤에 역할이 들어간다.
    static func accountCardAccessibilityLabel(row: AccountRow, now: Date, donorDescription: String? = nil,
                                              calendar: Calendar = .autoupdatingCurrent) -> String {
        var head = row.id
        if let donorDescription { head += ", 기증 중, \(donorDescription)" }
        if row.isMonitorOnly {
            head += ", 모니터 전용"
        } else if !row.lanes.isEmpty {
            head += ", 레인 \(row.lanes.joined(separator: ", "))"
        }
        let fiveHour = windowAccessibilityText("5시간", row.usage.fiveHour, now: now, calendar: calendar)
        let sevenDay = windowAccessibilityText("주간", row.usage.sevenDay, now: now, calendar: calendar)
        return "\(head). \(fiveHour). \(sevenDay)."
    }

    private static func windowAccessibilityText(_ name: String, _ reading: WindowReading, now: Date,
                                                calendar: Calendar) -> String {
        switch reading {
        case .known(let utilization, let resetsAtEpoch):
            var text = "\(name) \(percentValue(utilization))퍼센트"
            if let resetsAtEpoch {
                let resetsAt = Date(timeIntervalSince1970: resetsAtEpoch)
                text += ", \(countdownText(resetsAt: resetsAt, now: now)) 리셋"
                if resetsAt > now { text += ", \(accessibilityTimeText(resetsAt, now: now, calendar: calendar))" }
            }
            return text
        case .resetElapsed:
            return "\(name) 창 리셋됨"
        case .unknown:
            return "\(name) 사용률 알 수 없음"
        }
    }

    /// 차용 중 대화형 카드의 문장.
    static func interactiveCardAccessibilityLabel(interactiveID: String, mode: InteractiveCardMode) -> String? {
        switch mode {
        case .gauges:
            return nil
        case .borrowed(let donorID):
            return "대화형 \(interactiveID), 차용 중, \(donorID) 계정으로 동작, 사용량은 \(donorID) 카드"
        case .returning:
            return "대화형 \(interactiveID), 반환 중"
        }
    }

    /// 기증자 카드의 설명 — 반환 중이면 돌려주는 중이다.
    static func donorDescription(_ borrow: BorrowDisplay) -> String {
        switch borrow.stage {
        case .borrowing, .borrowed: return "\(laneLabel) 가 빌려 쓰는 중"
        case .returning: return "\(laneLabel) 가 돌려주는 중"
        }
    }

    // MARK: - 대여 상태

    /// 5시간 창 상한(bp). 발행기 정책의 상수와 같은 값이고 시험이 둘을 맞춘다.
    static let lendingFiveHourCapBp = 5000
    static let lendingNoDecisionText = "대여 닫힘(결정 없음)"
    static let lendingPWaivedWarning = "남은 주간 사람 사용분이 예약되어 있지 않다"

    /// 대화형 행의 대여 상태 줄. `cc-lane lending status` 와 같은 값을 보인다 — 상태와 첫 실패 조건, keep 과
    /// 그 구성, 5시간 사용 대 상한, 살아 있는 대여 임대 수, 덮어쓰기와 기한, 차용 안전망, 트립와이어, 강제 열기의
    /// P 면제 경고. 결정이 없으면 닫힘 한 줄이다. 칸이 없으면 그 값 자리는 `-` 다.
    static func lendingLines(usage: AccountUsage, now: Date, calendar: Calendar = .autoupdatingCurrent,
                             locale: Locale = .autoupdatingCurrent) -> [LendingLine] {
        guard let lending = usage.lending else { return [LendingLine(text: lendingNoDecisionText)] }
        func time(_ epoch: Double?) -> String {
            guard let epoch else { return "-" }
            return absoluteResetText(Date(timeIntervalSince1970: epoch), now: now, calendar: calendar, locale: locale)
        }
        let mode = lendingToken(lending.mode)
        var lines: [LendingLine] = []
        switch lending.state {
        case .open:
            lines.append(LendingLine(text: "대여 열림 \u{00B7} \(mode)"))
        case .closed:
            lines.append(LendingLine(text: "대여 닫힘 \u{00B7} \(lendingToken(lending.reason)) \u{00B7} \(mode)"))
        }
        lines.append(LendingLine(text: "keep \(lendingToken(lending.keepBp)) bp = P \(lendingToken(lending.pBp))"
            + " + M \(lendingToken(lending.mBp)) (r \(lendingToken(lending.rateBpPerHour)) bp/h"
            + " \u{00B7} \(lendingToken(lending.rateSource))) \u{00B7} 상한 \(lendingToken(lending.ceilingBp))"
            + " \u{00B7} 빌려 줄 양 \(lendingToken(lending.lendableBp))"))
        let u5 = usage.fiveHour.knownUtilization.map { String(lendingBasisPoints($0)) } ?? "-"
        lines.append(LendingLine(text: "5시간 \(u5) bp / 상한 \(lendingFiveHourCapBp)"))
        lines.append(LendingLine(text: "대여 임대 \(lendingToken(lending.lentLive))"))
        switch lending.mode {
        case "open": lines.append(LendingLine(text: "덮어쓰기 open \u{00B7} \(time(lending.untilEpoch)) 까지"))
        case "close": lines.append(LendingLine(text: "덮어쓰기 close"))
        default: lines.append(LendingLine(text: "덮어쓰기 없음(auto)"))
        }
        lines.append(LendingLine(text: "net_armed \(lendingToken(lending.netArmed))"
            + " \u{00B7} donor_ready \(lendingToken(lending.donorReady))"))
        if let trip = lending.tripUntilEpoch {
            lines.append(LendingLine(text: "트립와이어 \(time(trip)) 까지 닫힘"))
        }
        if lending.pWaived == true {
            lines.append(LendingLine(text: lendingPWaivedWarning, isWarning: true))
        }
        return lines
    }

    /// 사용률 분율을 bp 정수로. 발행기와 같이 사람 몫이 커지는 쪽(올림)이고 곱셈의 부동소수 잡음은 올리지 않는다.
    static func lendingBasisPoints(_ utilization: Double) -> Int64 {
        let scaled = utilization * 10_000
        guard scaled.isFinite else { return 10_000 }
        return Int64((scaled - 1e-6).rounded(.up))
    }

    /// 결정 칸 하나의 표시 토큰. 없으면 `-`, 정수인 숫자는 정수로 보인다.
    static func lendingToken(_ value: Double?) -> String {
        guard let value else { return "-" }
        if value == value.rounded(), abs(value) < 9e15 { return String(Int64(value)) }
        return String(value)
    }

    static func lendingToken(_ value: String?) -> String { value ?? "-" }

    static func lendingToken(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? "-" }
}
