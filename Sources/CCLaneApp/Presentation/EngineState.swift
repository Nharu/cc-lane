import Foundation
import Observation
import CCLaneKit

/// 앱의 단일 in-process 진리 원천. **앱 델리게이트가 소유하고** 뷰는 관찰만 한다.
///
/// UI 는 상태 파일을 파싱하지 않고 폴링하지 않는다. 상태 파일은 이 값에서 내보내는 export 이자
/// durable 척추이며, UI 로 들어오는 채널이 아니다.
@Observable
@MainActor
final class EngineState {
    enum Health: String, Equatable, Sendable {
        case ok
        /// 어느 계정의 사용량도 알려지지 않았다.
        case usageUnknown = "usage_unknown"
        /// 설정·상태 파일·keychain 중 하나가 정상 경로를 막고 있다.
        case degraded
    }

    /// 첫 의미 있는 순간으로 보는 사용률 — 서버 경고 단과 같은 값이다. 제목과 게이지의 위험 문턱이
    /// 같은 값을 참조하므로 격리 밖에서도 읽힌다.
    nonisolated static let warningUtilization = 0.9

    /// 사용량 파일 전체가 쓸 수 없는 이유 가운데 「발행기를 확인하라」는 안내를 세우는 것.
    /// 첫 틱 전(`notYetRead`)과 잠자기 복귀 직후(`invalidatedOnWake`)는 발행기의 문제가 아니라 뺀다.
    static let staleUsageReasons: Set<UsageUnknownReason> = [
        .pathUnresolved, .fileStale, .fileMissing, .readFailed, .parseFailed, .schemaMismatch, .envelopeMalformed,
    ]
    static let staleUsageNoticeText = "사용량 판독이 낡았습니다 \u{2014} 발행기를 확인하세요"
    /// 드롭다운의 최근 알림은 받은 목록 가운데 최신 이만큼만 보인다.
    static let visibleNoticeLimit = 3

    private(set) var usage: UsageSnapshot = .unusable(.notYetRead)
    private(set) var config: PolicyConfig = .empty
    /// config 를 읽거나 쓰지 못한 이유. 있으면 드롭다운이 보여 준다.
    private(set) var configProblem: String?
    /// 상태 파일을 되읽거나 내보내지 못한 이유.
    private(set) var stateProblem: String?
    private(set) var keychain: KeychainLockDisplay = .unknown
    private(set) var lastTickAt: Date?
    /// 차용의 표시 상태. 코어가 틱 보고를 사상해 넘기고, 기본값은 차용 없음이다.
    private(set) var borrow: BorrowDisplay?
    /// 코어가 이미 한도·만료를 걸러 넘긴 최근 알림. 최신이 앞이 아니어도 된다 — 보일 때 정렬한다.
    private(set) var menuNotices: [MenuNotice] = []
    /// 인벤토리의 대화형 예약 행 id. 코어가 넘기기 전에는 기본값이다.
    private(set) var interactiveAccountID = AccountPresentation.defaultInteractiveAccountID
    /// 디버그 픽스처가 걸려 있다. 걸린 동안 틱과 설정자는 보이는 것을 바꾸지 않는다. 릴리스에서는 늘 거짓이다.
    private var displayPinned = false
    /// 틱 보고의 사상과 배너 원장. 앱 메모리에만 있다.
    private var borrowPresentation = BorrowPresentation()
    let notifications: NotificationGate

    init(notifications: NotificationGate) {
        self.notifications = notifications
    }

    var rows: [AccountRow] { AccountPresentation.rows(usage: usage, config: config) }

    /// 폭 판정과 접근성 설정 없이 만든 제목. 상태 내보내기와 시험이 쓴다 — 그리는 쪽은 아래 메서드로
    /// 자기가 잰 값을 넘긴다.
    var menuBarTitle: MenuBarTitle {
        menuBarTitle(now: Date(), differentiateWithoutColor: false, fits: { _ in true })
    }

    func menuBarTitle(now: Date, differentiateWithoutColor: Bool, fits: (String) -> Bool,
                      calendar: Calendar = .autoupdatingCurrent) -> MenuBarTitle {
        AccountPresentation.menuBarTitle(rows: rows, interactiveID: interactiveAccountID, borrow: borrow, now: now,
                                         differentiateWithoutColor: differentiateWithoutColor, fits: fits,
                                         calendar: calendar)
    }

    /// 사용량 파일 전체가 쓸 수 없는 이유. 낡음 안내가 유일한 독자다.
    var usageFileFailure: UsageUnknownReason? { usage.fileFailure }

    var showsStaleUsageNotice: Bool {
        guard let usageFileFailure else { return false }
        return Self.staleUsageReasons.contains(usageFileFailure)
    }

    /// 드롭다운에 보이는 최근 알림 — 최신순으로 셋까지.
    var visibleMenuNotices: [MenuNotice] {
        Array(menuNotices.sorted { $0.postedAt > $1.postedAt }.prefix(Self.visibleNoticeLimit))
    }

    /// `외 n건` 의 n.
    var hiddenMenuNoticeCount: Int { max(menuNotices.count - Self.visibleNoticeLimit, 0) }

    var interactiveCardMode: InteractiveCardMode { AccountPresentation.interactiveCardMode(borrow: borrow) }

    var interactiveRow: AccountRow? {
        AccountPresentation.interactiveRow(rows: rows, interactiveID: interactiveAccountID)
    }

    var donorRow: AccountRow? { AccountPresentation.donorRow(rows: rows, borrow: borrow) }

    var orderedAccountRows: [AccountRow] {
        AccountPresentation.orderedAccountRows(rows: rows, interactiveID: interactiveAccountID, borrow: borrow)
    }

    var hiddenAccountCount: Int {
        AccountPresentation.hiddenCount(rows: rows, interactiveID: interactiveAccountID, borrow: borrow)
    }

    var health: Health {
        if configProblem != nil || stateProblem != nil || keychain == .locked { return .degraded }
        let rows = rows
        let anyKnown = rows.contains { !$0.usage.fiveHour.isUnknown || !$0.usage.sevenDay.isUnknown }
        return anyKnown ? .ok : .usageUnknown
    }

    /// 탐침 대상에 더할, 사용량 파일 밖에서 알려진 계정.
    var knownSlugs: Set<String> { config.pooledSlugs }

    func applyTick(_ result: TickResult, at now: Date) {
        guard !displayPinned else { return }
        usage = result.usage
        keychain = result.keychain
        lastTickAt = now
        let reachedWarning = result.usage.accounts.values.contains { account in
            [account.fiveHour, account.sevenDay].contains {
                ($0.knownUtilization ?? 0) >= Self.warningUtilization
            }
        }
        if reachedWarning { notifications.meaningfulMomentReached() }
    }

    func applyConfig(_ config: PolicyConfig) {
        guard !displayPinned else { return }
        self.config = config
        configProblem = nil
    }

    /// 코어가 틱 보고를 사상한 차용 표시. `nil` 은 차용 없음이다.
    func applyBorrowDisplay(_ display: BorrowDisplay?) {
        guard !displayPinned else { return }
        borrow = display
    }

    /// 코어가 걸러 낸 최근 알림 목록 전체. 더하는 것이 아니라 바꿔 끼운다.
    func applyMenuNotices(_ notices: [MenuNotice]) {
        guard !displayPinned else { return }
        menuNotices = notices
    }

    /// 인벤토리의 대화형 예약 행 id. `nil` 이나 빈 문자열이면 기본값으로 돌아간다.
    func applyInteractiveAccountID(_ id: String?) {
        guard !displayPinned else { return }
        if let id, !id.isEmpty {
            interactiveAccountID = id
        } else {
            interactiveAccountID = AccountPresentation.defaultInteractiveAccountID
        }
    }

    /// 차용 틱 보고 하나를 표시·최근 알림·배너로 옮긴다. 보고가 `nil` 이면 메뉴 상태를 그대로 둔다.
    ///
    /// 설정자 셋으로 표시를 바꾸고, 배너 묶음을 게이트에 넘긴 뒤 게시되지 않은 사건과 배너 아닌 사건을 최근
    /// 알림으로 넘긴다.
    func applyBorrow(_ report: BorrowTickReport?, now: Date) async {
        guard !displayPinned, let report else { return }
        let ingest = borrowPresentation.ingest(report, now: now)
        applyBorrowDisplay(ingest.display)
        applyInteractiveAccountID(ingest.interactiveAccountID)
        let unposted = await notifications.deliver(ingest.events.compactMap(\.banner))
        applyMenuNotices(borrowPresentation.settle(ingest.events, unposted: unposted, now: now))
    }

    /// 차용 컨트롤러가 배선 없이 강등됐다. 배너 없이 최근 알림 하나만 세운다.
    func applyBorrowWiringUnavailable(now: Date) {
        guard !displayPinned else { return }
        let events = borrowPresentation.wiringUnavailable(now: now)
        applyMenuNotices(borrowPresentation.settle(events, unposted: [], now: now))
    }

#if DEBUG
    /// 디버그 픽스처의 장면을 걸고, 이후의 틱과 설정자가 보이는 것을 바꾸지 못하게 고정한다.
    func applyFixture(_ fixture: MenuFixture, now: Date) {
        let scene = fixture.scene(now: now)
        usage = scene.usage
        config = scene.config
        borrow = scene.borrow
        menuNotices = scene.notices
        interactiveAccountID = scene.interactiveAccountID
        lastTickAt = scene.lastTickAt
        configProblem = nil
        displayPinned = true
    }
#endif

    func applyConfigProblem(_ problem: String) {
        configProblem = problem
    }

    func applyStateProblem(_ problem: String?) {
        stateProblem = problem
    }

    /// 잠자기에서 깨어났다. 다른 기기의 사용량은 잠든 동안에도 늘 수 있으므로 캐시된 사용량을
    /// 전부 버리고 다음 판독까지 unknown 으로 둔다.
    func invalidateUsageOnWake() {
        guard !displayPinned else { return }
        usage = .unusable(.invalidatedOnWake)
    }

    /// 상태 파일의 derived 부분. export 전용이며 되읽지 않는다.
    func derived(at now: Date) -> AppDerivedState {
        AppDerivedState(
            health: health.rawValue,
            usageUnknown: health == .usageUnknown,
            keychain: keychain.rawValue,
            notificationsDenied: notifications.showsDeniedBanner,
            exportedAtEpoch: now.timeIntervalSince1970,
            accounts: rows.map(DerivedAccount.init))
    }
}

/// 상태 파일의 durable 부분 — 시작 시 되읽고 authoritative 다.
///
/// 이 슬라이스가 쥔 durable 사실은 기동 이력뿐이다. 타이밍 봉투·래치 같은 스케줄러 상태는
/// 스케줄러가 생길 때 이 타입에 더해지며, 그때 스키마 판본을 올린다.
struct AppDurableState: Codable, Sendable, Equatable {
    var launchCount: Int
    var lastLaunchEpoch: Double?

    static let initial = AppDurableState(launchCount: 0, lastLaunchEpoch: nil)

    func launched(at now: Date) -> AppDurableState {
        AppDurableState(launchCount: launchCount + 1, lastLaunchEpoch: now.timeIntervalSince1970)
    }
}

/// 상태 파일의 derived 부분 — export 전용, 절대 되읽지 않는다.
struct AppDerivedState: Codable, Sendable, Equatable {
    let health: String
    let usageUnknown: Bool
    let keychain: String
    let notificationsDenied: Bool
    let exportedAtEpoch: Double
    let accounts: [DerivedAccount]
}

struct DerivedAccount: Codable, Sendable, Equatable {
    let id: String
    let monitorOnly: Bool
    let showInMenuBar: Bool
    let fiveHour: DerivedWindow
    let sevenDay: DerivedWindow

    init(_ row: AccountRow) {
        id = row.id
        monitorOnly = row.isMonitorOnly
        showInMenuBar = row.showsInMenuBar
        fiveHour = DerivedWindow(row.usage.fiveHour)
        sevenDay = DerivedWindow(row.usage.sevenDay)
    }
}

struct DerivedWindow: Codable, Sendable, Equatable {
    /// `known` · `reset_elapsed` · `unknown`.
    let state: String
    let utilization: Double?
    let resetsAtEpoch: Double?
    let unknownReason: String?

    init(_ reading: WindowReading) {
        switch reading {
        case .known(let utilization, let resetsAt):
            state = "known"; self.utilization = utilization; resetsAtEpoch = resetsAt; unknownReason = nil
        case .resetElapsed:
            state = "reset_elapsed"; utilization = nil; resetsAtEpoch = nil; unknownReason = nil
        case .unknown(let reason):
            state = "unknown"; utilization = nil; resetsAtEpoch = nil; unknownReason = reason.rawValue
        }
    }
}
