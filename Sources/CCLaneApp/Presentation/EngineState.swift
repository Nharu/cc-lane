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
    /// 대화형 레인 알림 목록이 지니는 최대 수. 넘치면 오래된 것부터 버린다.
    static let schedulerNoticeLimit = 20

    private(set) var usage: UsageSnapshot = .unusable(.notYetRead)
    private(set) var config: PolicyConfig = .empty
    /// config 를 읽거나 쓰지 못한 이유. 있으면 드롭다운이 보여 준다.
    private(set) var configProblem: String?
    /// 상태 파일을 되읽거나 내보내지 못한 이유.
    private(set) var stateProblem: String?
    /// 스케줄러 틱이 시작되지 않는 구간 안에 있다.
    private(set) var tickSilent = false
    /// 대화형 레인 알림. 차용 목록과 따로 두어, 코어가 차용 목록을 바꿔 끼워도 지워지지 않는다.
    private(set) var schedulerNotices: [MenuNotice] = []
    /// 걸린 래치. 게이트 상태를 다시 읽어 정하며, 있으면 드롭다운에 해제 항목이 보인다.
    private(set) var latch: LatchIncident?
    /// 대화형 레인을 조립하지 못한 이유. 있으면 드롭다운이 보여 준다.
    private(set) var laneProblem: String?
    /// 앱 시작 때 사용량 발행 에이전트를 등록하지 못한 줄. 있으면 낡음 안내 대신 드롭다운이 보여 준다.
    private(set) var publishAgentProblem: String?
    /// 앱 시작이나 잠자기 복귀 뒤 새 발행을 기다리는 유예. 없으면 낡음 안내가 바로 선다.
    private(set) var publishGrace: UsagePublishGrace?
    /// 배너 전달의 사슬. 다음 묶음은 앞 묶음의 전달을 기다린 뒤 보낸다.
    private(set) var bannerChain: Task<Void, Never>?
    /// 레인 알림 메뉴 항목 id 를 가르는 일련번호.
    private var schedulerNoticeSequence = 0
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
    /// 마지막 틱의 리셋권 기록 판독. 기록 경로를 풀지 못했거나 틱 전이면 `nil`.
    private(set) var resetPasses: ResetPassRead?
    /// 이미 낸 리셋권 알림 식별자. 앱 메모리에만 있고, 권한 상태를 확인한 뒤라면 권한을 받기 전에 조건이 선 알림도
    /// 여기 적혀 다시 나가지 않는다.
    private(set) var resetPassLedger: Set<String> = []
    /// 마지막 틱의 cc-cmds 상태 판정. 첫 틱 전에는 있음이라 지금 표시다.
    private(set) var ccCmds: CCCmdsPresence = .present
    /// 마지막 틱의 계정별 산 임대 수. 판정할 수 없었거나 틱 전이면 `nil` 이고 실행 수 줄이 없다.
    private(set) var occupancy: [String: Int]?
    /// 마지막 틱의 인벤토리 계정 목록. 읽지 못했거나 틱 전이면 `nil` 이고 계정 집합에 더하지 않으며 카드에 역할이
    /// 보이지 않는다.
    private(set) var inventoryAccounts: [InventoryAccount]?
    /// 「지금 다시 읽기」를 누른 뒤 결과를 기다리는 계정.
    private(set) var readRetrying: Set<String> = []
    let notifications: NotificationGate

    init(notifications: NotificationGate) {
        self.notifications = notifications
    }

    /// 리셋권 칸은 마지막 틱 시각으로 판정한다 — 틱 사이에 배지가 바뀌면 알림 장부와 어긋난다.
    var rows: [AccountRow] {
        AccountPresentation.rows(usage: usage, config: config, resetPasses: resetPasses,
                                 now: Self.epochSeconds(lastTickAt ?? Date()), ccCmds: ccCmds, occupancy: occupancy,
                                 inventory: inventoryAccounts, readRetrying: readRetrying)
    }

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

    /// 사용량 파일 전체가 쓸 수 없는 이유. 낡음 안내와 유예 중의 다음 확인이 읽는다.
    var usageFileFailure: UsageUnknownReason? { usage.fileFailure }

    /// 등록 실패 줄이 있으면 그 줄이 낡음의 더 구체적인 안내이므로 세우지 않는다. 유예 중에는 새 발행으로 풀릴 수
    /// 있는 사유로 세우지 않는다.
    var showsStaleUsageNotice: Bool {
        guard publishAgentProblem == nil, let usageFileFailure else { return false }
        if publishGrace != nil, UsagePublishGrace.awaitedReasons.contains(usageFileFailure) { return false }
        return Self.staleUsageReasons.contains(usageFileFailure)
    }

    /// 유예 중 파일을 다시 읽을 때까지의 간격. 유예가 없거나 더 기다릴 것이 없으면 `nil` 이다.
    func publishCheckInterval(at now: Date) -> TimeInterval? {
        publishGrace?.nextCheck(after: usageFileFailure, now: now)
    }

    /// 차용과 대화형 레인의 최근 알림을 합친 것.
    var allMenuNotices: [MenuNotice] { menuNotices + schedulerNotices }

    /// 드롭다운에 보이는 최근 알림 — 최신순으로 셋까지.
    var visibleMenuNotices: [MenuNotice] {
        Array(allMenuNotices.sorted { $0.postedAt > $1.postedAt }.prefix(Self.visibleNoticeLimit))
    }

    /// `외 n건` 의 n.
    var hiddenMenuNoticeCount: Int { max(allMenuNotices.count - Self.visibleNoticeLimit, 0) }

    var interactiveCardMode: InteractiveCardMode { AccountPresentation.interactiveCardMode(borrow: borrow) }

    var interactiveRow: AccountRow? {
        AccountPresentation.interactiveRow(rows: rows, interactiveID: interactiveAccountID)
    }

    var donorRow: AccountRow? { AccountPresentation.donorRow(rows: rows, borrow: borrow) }

    /// 드롭다운 계정 목록의 정렬 기준.
    var accountSort: AccountSortOrder { config.accountSort }

    /// 매 읽기마다 계산하므로 틱이 사용량을 바꾸면 다음 읽기에서 순서가 바로 바뀐다.
    var orderedAccountRows: [AccountRow] {
        AccountPresentation.orderedAccountRows(rows: rows, interactiveID: interactiveAccountID, borrow: borrow,
                                               sort: accountSort)
    }

    var hiddenAccountCount: Int {
        AccountPresentation.hiddenCount(rows: rows, interactiveID: interactiveAccountID, borrow: borrow)
    }

    var health: Health {
        if configProblem != nil || stateProblem != nil || keychain == .locked || tickSilent || latch != nil
            || laneProblem != nil { return .degraded }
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
        if publishGrace?.isOver(at: now) == true { publishGrace = nil }
        let reachedWarning = result.usage.accounts.values.contains { account in
            [account.fiveHour, account.sevenDay].contains {
                ($0.knownUtilization ?? 0) >= Self.warningUtilization
            }
        }
        if reachedWarning { notifications.meaningfulMomentReached() }
        resetPasses = result.resetPasses
        ccCmds = result.ccCmds
        occupancy = result.occupancy
        inventoryAccounts = result.inventoryAccounts
        presentResetPassAlerts(at: now)
    }

    /// 조건이 선 리셋권 알림 가운데 장부에 없는 것을 장부에 적고 배너로 보낸다. 게시되지 않은 것은 다시 보내지 않는다.
    ///
    /// 권한 상태를 아직 확인하지 않았으면 적지도 보내지도 않는다. 적어 두면 이미 허용된 권한이 확인된 뒤에도 그
    /// 알림이 걸러진다. 앱 시작 때의 확인 뒤에는 틱이 이어지므로 알림은 그 틱에서 나간다.
    private func presentResetPassAlerts(at now: Date, calendar: Calendar = .autoupdatingCurrent) {
        guard notifications.phase != .unchecked else { return }
        guard case .present(let record)? = resetPasses else { return }
        let fresh = ResetPassPresentation.alerts(record: record, usage: usage, now: Self.epochSeconds(now),
                                                 calendar: calendar, ccCmds: ccCmds)
            .map(\.content)
            .filter { !resetPassLedger.contains($0.identifier) }
        guard !fresh.isEmpty else { return }
        resetPassLedger.formUnion(fresh.map(\.identifier))
        notifications.meaningfulMomentReached(.resetPass)
        enqueueBanners(fresh)
    }

    private static func epochSeconds(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970.rounded(.down))
    }

    /// 자동 스왑 스위치. Kit 해석기의 판정이고, 해석할 수 없으면 꺼짐이며 설정 문제로 보인다.
    var autoSwap: AutoSwapSetting { config.autoSwap }

    func applyConfig(_ config: PolicyConfig) {
        guard !displayPinned else { return }
        self.config = config
        configProblem = Self.autoSwapProblem(config.autoSwap)
    }

    /// 드롭다운에서 고른 정렬 기준을 반영한다. 보는 사람의 조작이라 디버그 픽스처가 걸려 있어도 반영한다.
    func applyAccountSort(_ order: AccountSortOrder) {
        config.accountSort = order
    }

    /// 자동 스왑 설정이 해석되지 않았을 때의 설정 문제 문구.
    static func autoSwapProblem(_ setting: AutoSwapSetting) -> String? {
        guard case .invalid(let problem) = setting else { return nil }
        return "자동 스왑 설정(autoSwap.enabled)을 해석하지 못해 자동 스왑을 꺼 두었습니다: \(problem.rawValue)"
    }

    /// 드롭다운의 자동 스왑 상태 줄. 정지·조립 실패가 설정보다 앞선다.
    var autoSwapStatusText: String {
        if latch != nil { return "자동 스왑 정지 — 해제가 필요합니다" }
        if laneProblem != nil { return "자동 스왑 꺼짐 — 대화형 레인을 조립하지 못함" }
        switch autoSwap {
        case .enabled: return "자동 스왑 켜짐"
        case .disabled: return "자동 스왑 꺼짐(설정)"
        case .invalid: return "자동 스왑 꺼짐(설정 오류)"
        }
    }

    /// 배출한 레인 알림 묶음. 메뉴 항목은 곧바로 붙이고, 배너는 앞 전달이 끝난 뒤 보낸다.
    ///
    /// 메뉴에 이미 붙었으므로 게시되지 않은 배너를 다시 넘기지 않는다. 버린 수가 있으면 메뉴 줄 하나를 더한다.
    func applyLaneNotices(_ batch: LaneNoticeBatch, now: Date) {
        guard !displayPinned else { return }
        var texts = batch.notices.map { notice in
            if case .runtimeUnavailable(let reason) = notice {
                laneProblem = "대화형 레인을 조립하지 못해 자동 스왑이 꺼져 있습니다(\(reason))"
            }
            return SchedulerNoticePresentation.text(notice)
        }
        if batch.dropped > 0 { texts.append(SchedulerNoticePresentation.dropped(batch.dropped)) }
        present(texts, now: now)
    }

    /// 래치 해제의 결과. 해제되지 않았거나 낡은 사건이면 아무것도 보이지 않는다.
    func applyLatchRelease(_ result: LatchRelease, incident: UUID, now: Date) {
        guard !displayPinned, let text = SchedulerNoticePresentation.release(result, incident: incident) else { return }
        present([text], now: now)
    }

    /// 게이트 상태를 다시 읽은 값. 걸림이면 해제 항목이 보인다. 게이트가 없으면 `nil`.
    func applyGateState(_ state: GateState?) {
        guard !displayPinned else { return }
        if case .engaged(let incident, _, _)? = state {
            latch = incident
        } else {
            latch = nil
        }
    }

    private func present(_ texts: [SchedulerNoticeText], now: Date) {
        guard !texts.isEmpty else { return }
        for text in texts {
            schedulerNoticeSequence += 1
            schedulerNotices.append(MenuNotice(id: "\(text.key).\(schedulerNoticeSequence)", kind: text.kind,
                                               title: text.title, body: text.body, postedAt: now))
        }
        if schedulerNotices.count > Self.schedulerNoticeLimit {
            schedulerNotices.removeFirst(schedulerNotices.count - Self.schedulerNoticeLimit)
        }
        enqueueBanners(texts.compactMap(\.banner))
    }

    /// 배너 묶음을 앞 전달 뒤에 잇는다.
    private func enqueueBanners(_ banners: [NotificationContent]) {
        guard !banners.isEmpty else { return }
        let previous = bannerChain
        let notifications = notifications
        bannerChain = Task { @MainActor in
            await previous?.value
            _ = await notifications.deliver(banners)
        }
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

    /// 다시 읽기의 결과를 기다리는 계정 전체. 더하는 것이 아니라 바꿔 끼운다.
    func applyReadRetrying(_ accounts: Set<String>) {
        guard !displayPinned else { return }
        readRetrying = accounts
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
        resetPasses = nil
        occupancy = nil
        inventoryAccounts = nil
        readRetrying = []
        borrow = scene.borrow
        menuNotices = scene.notices
        schedulerNotices = []
        latch = nil
        laneProblem = nil
        publishAgentProblem = nil
        publishGrace = nil
        interactiveAccountID = scene.interactiveAccountID
        lastTickAt = scene.lastTickAt
        configProblem = nil
        displayPinned = true
    }
#endif

    /// 설정을 읽거나 쓰지 못했다. 그 실패가 자동 스왑 판정을 바꾸면 `autoSwap` 으로 함께 넘긴다.
    func applyConfigProblem(_ problem: String, autoSwap: AutoSwapSetting? = nil) {
        configProblem = problem
        if let autoSwap, !displayPinned { config.autoSwap = autoSwap }
    }

    func applyStateProblem(_ problem: String?) {
        stateProblem = problem
    }

    /// 앱 시작 때의 발행 에이전트 확인 결과. 디버그 픽스처가 걸려 있으면 바꾸지 않는다.
    func applyPublishAgentProblem(_ problem: String?) {
        guard !displayPinned else { return }
        publishAgentProblem = problem
    }

    /// 틱 침묵 구간이 열리거나 닫혔다.
    func applyTickSilence(_ event: TickSilenceEpisode.Event) {
        switch event {
        case .opened: tickSilent = true
        case .closed: tickSilent = false
        }
    }

    /// 잠자기에서 깨어났다. 다른 기기의 사용량은 잠든 동안에도 늘 수 있으므로 캐시된 사용량을
    /// 전부 버리고 다음 판독까지 unknown 으로 둔다. 잠든 동안 발행도 멈췄으므로 새 발행을 기다리는 유예를 건다.
    func invalidateUsageOnWake(at now: Date) {
        guard !displayPinned else { return }
        usage = .unusable(.invalidatedOnWake)
        beginPublishGrace(at: now)
    }

    /// 새 발행을 기다리는 유예를 건다. 이미 있으면 새 시각부터 다시 센다. 디버그 픽스처가 걸려 있으면 걸지 않는다.
    func beginPublishGrace(at now: Date) {
        guard !displayPinned else { return }
        publishGrace = UsagePublishGrace(startedAt: now)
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

/// 틱 침묵 구간. 사용량 틱마다 런타임의 `tickStartOverdue()` 값을 받아 구간을 열고 닫는다.
///
/// 문턱은 Kit 의 것 하나뿐이다 — `nil` 이 아닌 값이 오면 침묵이다. 구간마다 열림과 닫힘을 한 번씩만
/// 사건으로 돌려주고, 감사 기록은 받는 쪽(델리게이트)이 한다.
struct TickSilenceEpisode: Equatable, Sendable {
    enum Event: Equatable, Sendable {
        /// 구간이 열렸다. 경과는 초 단위로 내림한다.
        case opened(elapsedSeconds: Int)
        case closed

        static let silentEventName = "scheduler_tick_silent"
        static let resumedEventName = "scheduler_tick_resumed"

        /// 이 사건이 남길 감사 행.
        var auditEvent: AuditEvent {
            switch self {
            case .opened(let elapsed):
                return AuditEvent(event: Self.silentEventName, actor: .menubar,
                                  fields: ["elapsed_seconds": .int(elapsed)])
            case .closed:
                return AuditEvent(event: Self.resumedEventName, actor: .menubar, fields: [:])
            }
        }
    }

    private(set) var isOpen = false

    init() {}

    /// 들어온 값 하나. 구간이 열리거나 닫힐 때만 사건을 돌려준다.
    mutating func observe(_ overdue: Duration?) -> Event? {
        switch (isOpen, overdue) {
        case (false, let elapsed?):
            isOpen = true
            return .opened(elapsedSeconds: Int(elapsed.components.seconds))
        case (true, nil):
            isOpen = false
            return .closed
        case (false, nil), (true, .some):
            return nil
        }
    }
}

/// 상태 파일의 durable 부분 — 시작 시 되읽고 authoritative 다.
///
/// 이 슬라이스가 쥔 durable 사실은 기동 이력뿐이다. 스케줄러 상태(타이밍 봉투·래치)는 Kit 이
/// `<vault>/scheduler/` 아래에 두며 이 타입의 스키마는 바뀌지 않는다.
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
        monitorOnly = row.role == .monitorOnly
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
