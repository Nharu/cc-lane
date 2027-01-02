import Foundation
import CCLaneKit

/// 드롭다운의 계정 행 하나.
struct AccountRow: Identifiable, Equatable, Sendable {
    /// 계정 slug. 사용량 파일의 `id` 와 config 의 slug 는 같은 이름공간이다.
    let id: String
    let usage: AccountUsage
    /// 「메뉴에 표시」 토글 — 드롭다운에 이 계정 카드를 보인다.
    let showsInMenuBar: Bool
    /// 인벤토리 상태에서 정한 역할. 인벤토리를 읽지 못했거나 인벤토리에 이 id 가 없으면 `nil` 이고, 카드와 접근성
    /// 문장에 역할이 보이지 않는다.
    var role: AccountRole? = nil
    /// 리셋권 요약 줄. 보유가 없거나 기록이 없으면 `nil`, 기록을 읽지 못했으면 그 사실이다.
    var resetPassLine: String? = nil
    var resetPassBadges: [ResetPassBadge] = []
    /// 보유 리셋권, 만료가 이른 순. 카드의 리셋권 메뉴가 쓴다.
    var resetPassesHeld: [ResetPass] = []
    /// 이 계정을 쓰고 있는 산 임대(라우터 `grant` 와 실행 임대)의 수. 점유를 판정할 수 없었으면 `nil`, 점유 표에 이 id 가
    /// 없으면 0 이다.
    var runnerCount: Int? = nil
    /// 사용량 파일은 유효한데 이 계정이 아직 실리지 않았다 — 등록 직후 첫 발행 전이다. 카드는 창 막대 대신 확인 중
    /// 문구를 보인다.
    var usagePending = false
    /// 「지금 다시 읽기」를 누른 뒤 결과를 기다리는 중이다.
    var readRetrying = false
}

/// 계정 카드의 역할. 인벤토리 항목의 무인 상태와 대화형 예약·대여 등록·발행 전용에서 정한다.
enum AccountRole: Equatable, Sendable {
    /// 무인 사용이 켜져 있다(`unattended=enabled`).
    case unattended
    /// 새 무인 임대를 받지 않고 살아 있는 임대만 끝까지 간다(`unattended=draining`).
    case draining
    /// 무인 꺼짐이고 대여에 등록돼 있다.
    case lendingEnrolled
    /// 무인 꺼짐이고 대화형 예약이다.
    case interactiveReserved
    /// 무인 꺼짐이고 발행 전용이다.
    case publishOnly
    /// 그 밖의 무인 꺼짐 — 사용량만 본다.
    case monitorOnly

    /// 카드 오른쪽 위와 접근성 문장의 역할 문구.
    var label: String {
        switch self {
        case .unattended: return "무인 사용"
        case .draining: return "무인 정리 중"
        case .lendingEnrolled: return "대여 등록"
        case .interactiveReserved: return "대화형 예약"
        case .publishOnly: return "발행 전용"
        case .monitorOnly: return "모니터 전용"
        }
    }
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

/// 사용량 창의 종류. 막대 행·제목·접근성 문장이 창 길이와 화면 이름을 여기서 얻는다.
enum UsageWindowSpan: Equatable, Sendable {
    case fiveHour
    case sevenDay

    /// 창 길이(초).
    var seconds: TimeInterval {
        switch self {
        case .fiveHour: return 18_000
        case .sevenDay: return 604_800
        }
    }

    /// 화면과 접근성 문장의 창 이름.
    var name: String {
        switch self {
        case .fiveHour: return "5시간"
        case .sevenDay: return "주간"
        }
    }
}

/// 창 하나의 경과와 예상 소진. 막대의 표지와 그 아래 예상 소진 줄이 이 값만 본다.
struct WindowPace: Equatable, Sendable {
    /// 창이 지난 비율(0–1). 판독이 알려져 있고 리셋 시각이 있을 때만 값이고, `nil` 이면 표지를 그리지 않는다.
    let elapsedFraction: Double?
    /// 창 평균 속도가 이어질 때 100% 에 닿는 시각. 리셋보다 이를 때만 값이다.
    let projectedExhaustion: Date?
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

    /// 세 토막을 이은 글자. 표지와 값은 공백 하나, 리셋은 공백 두 칸으로 잇는다.
    var text: String {
        var text = prefix.map { "\($0) \(value)" } ?? value
        if let reset { text += "  \(reset)" }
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

/// 창 줄이 퍼센트·단계 기호·남은 시간 대신 보이는 문구.
struct WindowNote: Equatable {
    let text: String
    /// 문구에 마우스를 올리면 나오는 도움말.
    let help: String
    /// 카드 접근성 문장에서 그 창의 문장을 대신하는 글자. 카드가 한 접근성 요소라 도움말이 읽히지 않으므로 설명을
    /// 여기에 담는다.
    let accessibilityText: String
}

/// 사용량 조회가 실패했거나 멈춘 계정 카드의 줄. 카드는 두 토막을 왼쪽과 오른쪽 끝에 나눠 그리고, 안내가 있으면 그
/// 아래에 한 줄로 그린다.
struct CollectionFailureLine: Equatable, Sendable {
    let title: String
    /// 사유 문구. 사유가 없거나 문구표에 없으면 `nil` 이고, 왼쪽 문구만 보인다.
    let reason: String?
    /// 멈춘 조회를 다시 시작하는 방법. 멈추지 않은 실패는 `nil` 이다.
    var hint: String? = nil

    /// 두 토막을 ` · ` 로 이은 글자.
    var text: String { joined(" \u{00B7} ") }

    /// 접근성 문장에 들어가는 글자. 안내가 있으면 마침표 뒤에 붙는다.
    var accessibilityText: String {
        let line = joined(", ")
        return hint.map { "\(line). \($0)" } ?? line
    }

    private func joined(_ separator: String) -> String {
        reason.map { "\(title)\(separator)\($0)" } ?? title
    }
}

/// 실패 줄 바로 아래의 읽기 보류 줄. 보류가 끝나는 시각이나 다시 읽는 중임을 보인다.
struct ReadSuspensionLine: Equatable, Sendable {
    let text: String
    /// 오른쪽 끝에 「지금 다시 읽기」 버튼을 보인다. 다시 읽는 중에는 거짓이다.
    let offersRetry: Bool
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

    /// 확인 중 카드가 창 막대 대신 보이는 문구.
    static let usagePendingText = "사용량 확인 중"

    /// 계정 집합 = 사용량 파일의 계정 ∪ config 우선순위의 slug ∪ 인벤토리 계정. 이름순. `inventory` 가 `nil` 이면
    /// 인벤토리를 읽지 못한 것이고 앞의 둘만 쓴다.
    ///
    /// 한쪽만 쓰면 사라지는 계정이 생긴다 — 우선순위에만 있고 아직 사용량이 발행되지 않은 계정,
    /// 사용량은 발행되지만 어느 레인에도 오르지 않은 계정, 방금 등록해 아직 어느 쪽에도 없는 계정.
    static func accountIDs(usage: UsageSnapshot, config: PolicyConfig,
                           inventory: [InventoryAccount]? = nil) -> [String] {
        usage.accountIDs.union(config.pooledSlugs).union((inventory ?? []).map(\.id)).sorted()
    }

    /// 인벤토리 항목의 역할. 무인 상태(사용·정리 중)를 먼저 보고, 무인 꺼짐이면 대여 등록 → 대화형 예약 → 발행 전용
    /// 순서로 처음 맞는 것이며, 어느 것도 아니면 모니터 전용이다. 대여 등록은 대화형 예약을 전제로 하므로 먼저 본다.
    static func role(of account: InventoryAccount) -> AccountRole {
        switch account.unattended {
        case .enabled: return .unattended
        case .draining: return .draining
        case .disabled:
            if account.isLendingEnrolled { return .lendingEnrolled }
            if account.interactiveReserved { return .interactiveReserved }
            if account.isPublishOnly { return .publishOnly }
            return .monitorOnly
        }
    }

    /// `resetPasses` 가 `nil` 이면 기록을 읽지 않은 것이고 리셋권 칸은 비어 있다. `now` 는 epoch 초다. `ccCmds` 는
    /// 리셋권 요약 줄의 종류 이름에 넘기는 판정이다. `occupancy` 는 인벤토리 id 로 키를 잡은 산 임대 수이고, `nil` 이면
    /// 모든 행의 실행 수가 `nil` 이다. `inventory` 는 인벤토리 계정 목록이고, 계정 집합에 더하며 행의 역할을 같은 id 의
    /// 항목에서 정한다 — `nil` 이거나 그 id 가 없으면 역할이 `nil` 이다. `readRetrying` 은 다시 읽기의 결과를 기다리는
    /// 계정이다.
    static func rows(usage: UsageSnapshot, config: PolicyConfig, resetPasses: ResetPassRead? = nil, now: Int64 = 0,
                     calendar: Calendar = .autoupdatingCurrent, ccCmds: CCCmdsPresence = .present,
                     occupancy: [String: Int]? = nil, inventory: [InventoryAccount]? = nil,
                     readRetrying: Set<String> = []) -> [AccountRow] {
        var roles: [String: AccountRole] = [:]
        for account in inventory ?? [] where roles[account.id] == nil {
            roles[account.id] = role(of: account)
        }
        var record: ResetPassRecord?
        var alerts: [ResetPassAlert] = []
        if case .present(let present)? = resetPasses {
            record = present
            alerts = ResetPassPresentation.alerts(record: present, usage: usage, now: now, calendar: calendar,
                                                  ccCmds: ccCmds)
        }
        return accountIDs(usage: usage, config: config, inventory: inventory).map { id in
            var row = AccountRow(id: id,
                                 usage: usage.usage(for: id),
                                 showsInMenuBar: config.showsInMenuBar(id),
                                 role: roles[id])
            if case .unreadable? = resetPasses {
                row.resetPassLine = ResetPassPresentation.unreadableLine
            } else if let record {
                let held = record.held(account: id, now: now)
                row.resetPassesHeld = held
                row.resetPassLine = ResetPassPresentation.summaryLine(held: held, now: now, calendar: calendar,
                                                                      ccCmds: ccCmds)
                row.resetPassBadges = ResetPassPresentation.badges(account: id, alerts: alerts)
            }
            row.runnerCount = occupancy.map { $0[id] ?? 0 }
            row.usagePending = usage.fileFailure == nil && usage.accounts[id] == nil
            row.readRetrying = readRetrying.contains(id)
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

    // MARK: - 창 행

    /// 카드가 그리는 막대 행. 5시간 한도가 없는 계정은 주간 하나, 그 밖은 5시간과 주간이다.
    static func visibleWindows(_ usage: AccountUsage) -> [UsageWindowSpan] {
        usage.fiveHourUnlimited ? [.sevenDay] : [.fiveHour, .sevenDay]
    }

    /// 5시간 한도가 있는지 아직 판정되지 않은 계정이다. 판정이 정확히 `unknown` 이고, 5시간 창이 비어 있고, 마지막
    /// 조회가 성공했을 때만 참이다 — 조회 실패나 읽지 못한 값이 섞이면 모름으로 남는다.
    static func fiveHourUndetermined(_ usage: AccountUsage) -> Bool {
        usage.fiveHourLimit == .unknown && usage.fiveHour == .unknown(.windowAbsent) && usage.collection?.state == .ok
    }

    /// 창 줄이 값 대신 보이는 문구. 한도 판정 전인 계정의 5시간 창만 값이다.
    static func windowNote(_ usage: AccountUsage, _ span: UsageWindowSpan) -> WindowNote? {
        guard span == .fiveHour, fiveHourUndetermined(usage) else { return nil }
        return WindowNote(text: "한도 판정 전",
                          help: "5시간 한도가 있는지 아직 판정되지 않았습니다. 사용이 쌓이면 자동으로 정해집니다.",
                          accessibilityText: "\(fiveHourUndeterminedSpoken), 사용이 쌓이면 자동으로 정해짐")
    }

    /// 카드와 제목의 접근성 문장이 한도 판정 전을 읽는 말.
    private static let fiveHourUndeterminedSpoken = "5시간 한도 판정 전"

    /// 계정 사용량에서 창 하나의 판독.
    static func reading(_ usage: AccountUsage, _ span: UsageWindowSpan) -> WindowReading {
        switch span {
        case .fiveHour: return usage.fiveHour
        case .sevenDay: return usage.sevenDay
        }
    }

    /// 예상 소진을 보이기 시작하는 창 경과 비율. 창 초반은 표본이 짧아 예상이 크게 흔들린다.
    static let paceMinimumElapsed = 0.05

    /// 창 경과 비율과 창 평균 속도의 예상 소진.
    ///
    /// 경과 비율은 `1 − (리셋 − now) / 창 길이` 를 0–1 로 자른 값이다. 예상 소진은 사용률 u 와 경과 비율 e 가
    /// `e ≥ 0.05`, `0 < u < 1`, `u > e` 일 때만 `now + (1 − u) × (e × 창 길이) / u` 이다 — `u > e` 이면 이 시각은
    /// 늘 리셋보다 이르므로 「막대 끝이 표지를 넘었다」와 「리셋 전에 소진된다」가 같은 조건이다.
    static func windowPace(_ reading: WindowReading, span: UsageWindowSpan, now: Date) -> WindowPace {
        guard case .known(let utilization, let resetsAtEpoch) = reading, let resetsAtEpoch else {
            return WindowPace(elapsedFraction: nil, projectedExhaustion: nil)
        }
        let length = span.seconds
        let remaining = resetsAtEpoch - now.timeIntervalSince1970
        let elapsed = min(max(1 - remaining / length, 0), 1)
        guard elapsed >= paceMinimumElapsed, utilization > 0, utilization < 1, utilization > elapsed else {
            return WindowPace(elapsedFraction: elapsed, projectedExhaustion: nil)
        }
        let seconds = (1 - utilization) * (elapsed * length) / utilization
        return WindowPace(elapsedFraction: elapsed, projectedExhaustion: now.addingTimeInterval(seconds))
    }

    /// 막대 행 아래의 예상 소진 줄 `지금 속도면 <시각>경 소진`. 예상 소진이 없으면 `nil`.
    static func paceText(_ pace: WindowPace, now: Date, calendar: Calendar = .autoupdatingCurrent,
                         locale: Locale = .autoupdatingCurrent) -> String? {
        guard let at = pace.projectedExhaustion else { return nil }
        return "지금 속도면 \(absoluteResetText(at, now: now, calendar: calendar, locale: locale))경 소진"
    }

    // MARK: - 제목

    /// 상단바 제목. 차용이 없으면 대화형 계정의 사용률 하나, 차용 중에는 기증자의 사용률과
    /// 표지 `cc→u3`, 반환 중에는 `cc←u3 …` 와 홈 리셋 시각이다. 사용률은 그 계정이 5시간 한도가
    /// 없거나 한도 판정 전이면 주간 창, 그 밖은 5시간 창의 것이다.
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
        return borrowTitle(borrow, rows: rows, now: now, differentiateWithoutColor: differentiateWithoutColor,
                           fits: fits, calendar: calendar)
    }

    /// 제목이 그리는 창. 5시간 한도가 없거나 한도 판정 전인 계정은 주간, 그 밖은 5시간이다.
    static func titleSpan(_ usage: AccountUsage) -> UsageWindowSpan {
        usage.fiveHourUnlimited || fiveHourUndetermined(usage) ? .sevenDay : .fiveHour
    }

    /// 제목 접근성 문장의 사용률 토막. 대화형 제목과 차용 중 제목이 함께 쓴다.
    ///
    /// `usage` 는 제목이 그리는 계정의 행이고, 행이 없으면 판독만 읽는다. 한도 판정 전이면 그 사실을 앞에 붙이고 늘
    /// 단계까지 읽는다. 판정이 나지 않은 계정의 값을 조회 실패로 모르면 실패를 먼저 읽는다. `readsTier` 는 그 밖의
    /// 계정에서 단계를 읽는지다.
    private static func titleUsageText(_ usage: AccountUsage?, span: UsageWindowSpan, reading: WindowReading,
                                       readsTier: Bool) -> String {
        let undetermined = usage.map(fiveHourUndetermined) ?? false
        let text: String
        switch reading {
        case .known(let utilization, _):
            let suffix = readsTier || undetermined ? tierAccessibilitySuffix(UsageTier(utilization: utilization)) : nil
            text = "\(span.name) 사용률 \(percentValue(utilization))퍼센트\(suffix ?? "")"
        case .unknown where undetermined:
            text = "\(span.name) 사용률을 알 수 없음"
        case .unknown:
            let failed = usage?.fiveHourLimit == .unknown && usage?.collection?.state == .failed
            text = failed ? "\(collectionFailureTitle), 사용률을 알 수 없음" : "사용률을 알 수 없음"
        case .resetElapsed:
            text = "\(span.name) 창 리셋됨"
        }
        return undetermined ? "\(fiveHourUndeterminedSpoken), \(text)" : text
    }

    private static func interactiveTitle(rows: [AccountRow], interactiveID: String,
                                         differentiateWithoutColor: Bool) -> MenuBarTitle {
        guard let row = rows.first(where: { $0.id == interactiveID }) else {
            return MenuBarTitle(prefix: nil, value: "?", reset: nil, ring: .unknown, tone: nil,
                                accessibilityLabel: "cc-lane, 대화형 계정 사용량 없음")
        }
        let span = titleSpan(row.usage)
        let titleReading = reading(row.usage, span)
        let usageText = titleUsageText(row.usage, span: span, reading: titleReading, readsTier: true)
        let label = "cc-lane, 대화형 \(interactiveID) \(usageText)"
        switch titleReading {
        case .known(let utilization, _):
            let tier = UsageTier(utilization: utilization)
            var value = percentText(titleReading)
            if tier == .critical, differentiateWithoutColor { value += " !" }
            return MenuBarTitle(prefix: nil, value: value, reset: nil, ring: .utilization(utilization), tone: tier,
                                accessibilityLabel: label)
        case .unknown:
            return MenuBarTitle(prefix: nil, value: "?", reset: nil, ring: .unknown, tone: nil,
                                accessibilityLabel: label)
        case .resetElapsed:
            return MenuBarTitle(prefix: nil, value: "리셋", reset: nil, ring: .baseline, tone: nil,
                                accessibilityLabel: label)
        }
    }

    /// 차용 제목이 그리는 기증자의 창과 판독. 기증자 행의 제목 창(``titleSpan(_:)``)이 주간이면 그 행의 주간
    /// 판독이고, 그 밖은 (행이 없을 때 포함) 차용 표시가 든 기증자 5시간 판독이다.
    static func donorTitleReading(_ borrow: BorrowDisplay, rows: [AccountRow]) -> (span: UsageWindowSpan,
                                                                                  reading: WindowReading) {
        if let row = donorRow(rows: rows, borrow: borrow), titleSpan(row.usage) == .sevenDay {
            return (.sevenDay, row.usage.sevenDay)
        }
        return (.fiveHour, borrow.donorFiveHour)
    }

    private static func borrowTitle(_ borrow: BorrowDisplay, rows: [AccountRow], now: Date,
                                    differentiateWithoutColor: Bool, fits: (String) -> Bool,
                                    calendar: Calendar) -> MenuBarTitle {
        let donor = abbreviatedDonorID(borrow.donorID)
        let (donorSpan, donorReading) = donorTitleReading(borrow, rows: rows)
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
            ring = self.ring(for: donorReading)
            tone = tier(donorReading)
            label = "cc-lane, \(laneLabel) 가 \(borrow.donorID) 를 빌리는 중, 홈 리셋 \(resetSpoken)"
        case .borrowed:
            prefix = "\(laneLabel)\u{2192}\(donor)"
            let usageText = titleUsageText(donorRow(rows: rows, borrow: borrow)?.usage, span: donorSpan,
                                           reading: donorReading, readsTier: false)
            label = "cc-lane, 차용 중, \(laneLabel) 가 \(borrow.donorID) 를 쓰는 중, \(usageText), 홈 리셋 \(resetSpoken)"
            switch donorReading {
            case .known(let utilization, _):
                let tier = UsageTier(utilization: utilization)
                var text = percentText(donorReading)
                if tier == .critical, differentiateWithoutColor { text += " !" }
                value = text
                ring = .utilization(utilization)
                tone = tier
            case .unknown:
                value = "?"
                ring = .unknown
                tone = nil
            case .resetElapsed:
                value = "리셋"
                ring = .baseline
                tone = nil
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

    /// 차용 중 기증자의 행. 행 목록에 그 계정이 없으면 `nil` 이다.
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

    // MARK: - 사용량 조회 실패

    static let collectionFailureTitle = "사용량 조회 실패"
    static let collectionStoppedTitle = "사용량 조회 멈춤"
    static let collectionStoppedHint = "다시 로그인하면 재개합니다"

    /// 수집 실패 사유 토큰(발행본 `collection.reason` 의 원시 값) → 문구. 토큰은 이 표로만 바뀌어 화면에 나가지 않는다.
    static let collectionReasonTexts: [String: String] = [
        "token-expired": "토큰 만료",
        "refresh-failed": "토큰 갱신 실패",
        "refresh-write-failed": "토큰 갱신 실패",
        "credential-missing": "키체인 판독 실패",
        "credential-unreadable": "키체인 판독 실패",
        "rate-limited": "요청 제한",
        "unauthorized": "인증 거부",
        "http-error": "응답 오류",
        "parse-error": "응답 오류",
        "network-error": "연결 실패",
    ]

    /// 자격을 읽지 못한 사유의 토큰. 이 사유만 실패 종류로 문구를 가른다.
    private static let credentialUnreadableReason = "credential-unreadable"

    /// 자격 읽기 실패 종류(발행본 `collection.failure_kind` 의 원시 값) → 문구. 없는 종류는 사유 문구를 쓴다.
    static let credentialFailureKindTexts: [String: String] = [
        "untrusted-access": "키체인 접근 거부",
        "interaction-not-allowed": "키체인 상호작용 불허",
        "timed-out": "키체인 시간 초과",
        "keychain-locked": "키체인 잠김",
    ]

    /// 읽기를 보류하게 하는 거부 종류.
    static let readDenialKinds: Set<String> = ["untrusted-access", "interaction-not-allowed"]

    static let readRetryTitle = "지금 다시 읽기"
    static let readRetryingText = "다시 읽는 중"

    /// 수집 실패의 사유 문구.
    private static func collectionReasonText(_ collection: CollectionReading) -> String? {
        guard let reason = collection.reason else { return nil }
        if reason == credentialUnreadableReason, let kind = collection.failureKind,
           let text = credentialFailureKindTexts[kind] { return text }
        return collectionReasonTexts[reason]
    }

    /// 계정 카드의 읽기 보류 줄. 다시 읽는 중이면 그 문구이고, 아니면 키체인 거부로 다음 시도가 미뤄진 동안만 보류가
    /// 끝나는 시각이다. 실패 줄이 없거나 조회가 멈춘 계정은 `nil` 이다.
    static func readSuspensionLine(_ row: AccountRow, now: Date, calendar: Calendar = .autoupdatingCurrent,
                                   locale: Locale = .autoupdatingCurrent) -> ReadSuspensionLine? {
        guard let collection = row.usage.collection, collection.state == .failed,
              collection.stoppedAtEpoch == nil else { return nil }
        if row.readRetrying { return ReadSuspensionLine(text: readRetryingText, offersRetry: false) }
        guard collection.reason == credentialUnreadableReason,
              let kind = collection.failureKind, readDenialKinds.contains(kind),
              let next = collection.nextAttemptAtEpoch, next > now.timeIntervalSince1970 else { return nil }
        let until = absoluteResetText(Date(timeIntervalSince1970: next), now: now, calendar: calendar, locale: locale)
        return ReadSuspensionLine(text: "\(until)까지 읽기 보류", offersRetry: true)
    }

    /// 계정 카드의 사용량 조회 실패 줄. 수집 상태가 `failed` 일 때만 값이고, `ok`·`pending`·칸 없음은 `nil` 이다. 멈춘
    /// 시각이 있으면 멈춤 제목과 재개 안내를 낸다.
    static func collectionFailureLine(_ usage: AccountUsage) -> CollectionFailureLine? {
        guard let collection = usage.collection, collection.state == .failed else { return nil }
        let isStopped = collection.stoppedAtEpoch != nil
        return CollectionFailureLine(title: isStopped ? collectionStoppedTitle : collectionFailureTitle,
                                     reason: collectionReasonText(collection),
                                     hint: isStopped ? collectionStoppedHint : nil)
    }

    // MARK: - 드롭다운 접근성

    /// 계정 카드의 실행 수 줄 `실행 n건 사용 중`. 줄을 끈 카드이거나 수를 모르거나 0 이하이면 `nil` 이다. cc-cmds 유무와
    /// 무관하게 같은 문장이다.
    static func runnerLine(row: AccountRow, suppressed: Bool) -> String? {
        guard !suppressed, let count = row.runnerCount, count > 0 else { return nil }
        return "실행 \(count)건 사용 중"
    }

    /// 계정 카드 오른쪽 위의 문구. 기증 설명이 있으면 그것, 없으면 행 역할의 문구이고, 역할도 없으면 `nil` 이라 그리지
    /// 않는다.
    static func cardDescription(row: AccountRow, donorDescription: String?) -> String? {
        donorDescription ?? row.role?.label
    }

    /// 계정 카드 한 요소의 문장. 머리는 id, 기증 설명이 있으면 `, 기증 중, <설명>`, 역할이 있으면 `, <역할 문구>`
    /// 순서다 — 역할 문구는 카드 오른쪽 위와 같은 ``AccountRole/label`` 이다. 창 문장은 카드가 그리는 막대 행
    /// (`visibleWindows`)만 읽고, 행마다 단계·창 경과·예상 소진을 화면과 같이 더한다. 문구(`windowNote`)를 보이는 행은
    /// 그 접근성 글자를 읽는다. 확인 중 카드는 창 문장 대신 확인 중 문구를 읽는다. 창 문장 뒤에는 사용량 조회 실패
    /// 줄(멈췄으면 재개 안내까지), 읽기 보류 줄, 실행 수 줄 순서로 있는 것만 온다. 실행 수 줄은 `suppressesRunnerLine` 이
    /// 참이면 카드와 같이 넣지 않는다.
    static func accountCardAccessibilityLabel(row: AccountRow, now: Date, donorDescription: String? = nil,
                                              suppressesRunnerLine: Bool = false,
                                              calendar: Calendar = .autoupdatingCurrent,
                                              locale: Locale = .autoupdatingCurrent) -> String {
        var head = row.id
        if let donorDescription { head += ", 기증 중, \(donorDescription)" }
        if let role = row.role { head += ", \(role.label)" }
        let windows = row.usagePending ? [usagePendingText] : visibleWindows(row.usage).map { span in
            windowNote(row.usage, span)?.accessibilityText
                ?? windowAccessibilityText(span, reading(row.usage, span), now: now, calendar: calendar, locale: locale)
        }
        var text = "\(head). " + windows.map { "\($0)." }.joined(separator: " ")
        if let line = collectionFailureLine(row.usage) { text += " \(line.accessibilityText)." }
        if let line = readSuspensionLine(row, now: now, calendar: calendar, locale: locale) { text += " \(line.text)." }
        if let line = runnerLine(row: row, suppressed: suppressesRunnerLine) { text += " \(line)." }
        return text
    }

    private static func windowAccessibilityText(_ span: UsageWindowSpan, _ reading: WindowReading, now: Date,
                                                calendar: Calendar, locale: Locale) -> String {
        switch reading {
        case .known(let utilization, let resetsAtEpoch):
            var text = "\(span.name) \(percentValue(utilization))퍼센트"
            if let suffix = tierAccessibilitySuffix(UsageTier(utilization: utilization)) { text += suffix }
            if let resetsAtEpoch {
                let resetsAt = Date(timeIntervalSince1970: resetsAtEpoch)
                text += ", \(countdownText(resetsAt: resetsAt, now: now)) 리셋"
                if resetsAt > now { text += ", \(accessibilityTimeText(resetsAt, now: now, calendar: calendar))" }
            }
            let pace = windowPace(reading, span: span, now: now)
            if let elapsed = pace.elapsedFraction { text += ", 창 경과 \(percentValue(elapsed))퍼센트" }
            if let paceText = paceText(pace, now: now, calendar: calendar, locale: locale) { text += ", \(paceText)" }
            return text
        case .resetElapsed:
            return "\(span.name) 창 리셋됨"
        case .unknown:
            return "\(span.name) 사용률 알 수 없음"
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
    /// 대여가 열릴 수 있는 주간 리셋 전 시간. 발행기 정책의 상수와 같은 값이고 시험이 둘을 맞춘다.
    static let lendingHorizonHours = 36
    /// 대여 판단에 필요한 사용 기록의 길이(시간). 발행기 정책의 상수와 같은 값이고 시험이 둘을 맞춘다.
    static let lendingHistoryHours = 12
    static let lendingNoDecisionText = "대여 닫힘 \u{2014} 대여 결정이 아직 발행되지 않음"
    static let lendingPWaivedWarning = "사람 몫 예약 없음"
    /// 사유 토큰이 없거나 문구표에 없을 때의 본문.
    static let lendingUnknownReasonText = "이유를 알 수 없음"

    /// 문구표의 시각 자리. 시각을 셈할 수 없으면 이 자리를 감싼 괄호나 `<시각>까지 ` 토막째 뺀다.
    private static let lendingTimeMark = "<시각>"

    /// 닫힌 대여의 사유 토큰(대여 정책 사유의 원시 값) → 본문. 토큰은 이 표로만 바뀌어 화면에 나가지 않는다.
    static let lendingReasonTexts: [String: String] = [
        "horizon": "주간 리셋(\(lendingTimeMark)) \(lendingHorizonHours)시간 전부터 열 수 있음",
        "history-short": "사용 기록이 \(lendingHistoryHours)시간 쌓이면 열 수 있음",
        "headroom": "무인 계정들에 여유가 있어 빌려 줄 필요 없음",
        "nothing-to-lend": "사람 몫을 남기면 빌려 줄 양이 없음",
        "five-hour-cap": "5시간 사용률이 \(lendingFiveHourCapBp / 100)% 이상이라 멈춤",
        "trip-wire": "5시간 사용이 차서 \(lendingTimeMark)까지 멈춤",
        "override-close": "강제로 닫아 둠",
        "override-unreadable": "강제 설정을 읽지 못해 닫아 둠",
        "auto-lending-off": "자동 대여 꺼짐",
        "net-disarmed": "차용 안전망이 꺼져 있음",
        "no-donor": "지금 빌려 올 기증 계정이 없음",
        "window-unknown": "cc 사용량을 몰라 판단 보류",
        "window-stale": "cc 사용량 관측이 오래돼 판단 보류",
        "org-mismatch": "cc 와 홈 계정의 조직이 달라 닫아 둠",
    ]

    /// 대화형 카드가 그리는 대여 줄. 행이 없거나 cc-cmds 가 없는 기기이면 그리지 않는다 — 대여는 남는 한도를
    /// cc-cmds 런에 빌려 주는 기능이라 빌려 갈 쪽이 없다. 그 밖에는 대여 요약 한 줄이다.
    static func lendingLines(row: AccountRow?, ccCmds: CCCmdsPresence, now: Date) -> [LendingLine] {
        guard let row, ccCmds == .present else { return [] }
        return [lendingSummary(usage: row.usage, now: now)]
    }

    /// 대화형 행의 대여 요약 한 줄 — `대여 열림 — <본문>` 또는 `대여 닫힘 — <본문>`, 덧붙는 토막은 ` · ` 로 잇는다.
    ///
    /// 열림은 빌려 줄 수 있는 양(주간 %)과, 1건 이상일 때 임대 수, 강제 열기면 그 기한이다. 닫힘은 사유 문구표의
    /// 문장 하나다. 사람 몫 예약이 꺼져 있으면 끝에 그 경고 토막이 붙는다. 사람 몫 예약이 꺼졌거나 사유가
    /// `trip-wire` 면 줄 전체가 경고다. 결정이 없으면 닫힘 문장 하나다.
    static func lendingSummary(usage: AccountUsage, now: Date, calendar: Calendar = .autoupdatingCurrent,
                               locale: Locale = .autoupdatingCurrent) -> LendingLine {
        guard let lending = usage.lending else { return LendingLine(text: lendingNoDecisionText) }
        func time(_ epoch: Double?) -> String? {
            guard let epoch else { return nil }
            return absoluteResetText(Date(timeIntervalSince1970: epoch), now: now, calendar: calendar, locale: locale)
        }
        let head: String
        var parts: [String] = []
        switch lending.state {
        case .open:
            head = "대여 열림"
            parts.append("빌려 줄 수 있는 양 주간 \(lendableText(lending.lendableBp))")
            if let lent = lending.lentLive, lent >= 1 { parts.append("임대 \(Int(lent))건") }
            if lending.mode == "open" {
                parts.append(time(lending.untilEpoch).map { "강제 열기 \($0)까지" } ?? "강제 열기")
            }
        case .closed:
            head = "대여 닫힘"
            parts.append(closedReasonText(lending, time: time))
        }
        if lending.pWaived == true { parts.append(lendingPWaivedWarning) }
        let isWarning = lending.pWaived == true || lending.reason == "trip-wire"
        return LendingLine(text: "\(head) \u{2014} \(parts.joined(separator: " \u{00B7} "))", isWarning: isWarning)
    }

    /// 열림의 빌려 줄 수 있는 양. 백분율로 내린 정수이고, 0 이하는 `없음`, 1 미만 양수는 `1% 미만`, 칸이 없으면 `모름`.
    static func lendableText(_ lendableBp: Double?) -> String {
        guard let lendableBp else { return "모름" }
        let percent = lendableBp / 100
        if percent <= 0 { return "없음" }
        if percent < 1 { return "1% 미만" }
        return "\(Int(percent.rounded(.down)))%"
    }

    /// 닫힘 사유의 문장. 시각 자리는 사유에 맞는 시각(주간 리셋, 트립와이어 기한)으로 채운다.
    private static func closedReasonText(_ lending: LendingReading, time: (Double?) -> String?) -> String {
        guard let reason = lending.reason, let template = lendingReasonTexts[reason] else {
            return lendingUnknownReasonText
        }
        guard template.contains(lendingTimeMark) else { return template }
        let epoch = reason == "trip-wire" ? lending.tripUntilEpoch : lending.resetsAtEpoch
        if let text = time(epoch) { return template.replacingOccurrences(of: lendingTimeMark, with: text) }
        return template
            .replacingOccurrences(of: "(\(lendingTimeMark))", with: "")
            .replacingOccurrences(of: "\(lendingTimeMark)까지 ", with: "")
    }
}
