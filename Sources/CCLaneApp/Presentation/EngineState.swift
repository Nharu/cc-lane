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

    /// 첫 의미 있는 순간으로 보는 사용률 — 서버 경고 단과 같은 값이다.
    static let warningUtilization = 0.9

    private(set) var usage: UsageSnapshot = .unusable(.notYetRead)
    private(set) var config: PolicyConfig = .empty
    /// config 를 읽거나 쓰지 못한 이유. 있으면 드롭다운이 보여 준다.
    private(set) var configProblem: String?
    /// 상태 파일을 되읽거나 내보내지 못한 이유.
    private(set) var stateProblem: String?
    private(set) var keychain: KeychainLockDisplay = .unknown
    private(set) var lastTickAt: Date?
    let notifications: NotificationGate

    init(notifications: NotificationGate) {
        self.notifications = notifications
    }

    var rows: [AccountRow] { AccountPresentation.rows(usage: usage, config: config) }

    var menuBarTitle: String { AccountPresentation.menuBarTitle(rows: rows) }

    var health: Health {
        if configProblem != nil || stateProblem != nil || keychain == .locked { return .degraded }
        let rows = rows
        let anyKnown = rows.contains { !$0.usage.fiveHour.isUnknown || !$0.usage.sevenDay.isUnknown }
        return anyKnown ? .ok : .usageUnknown
    }

    /// 탐침 대상에 더할, 사용량 파일 밖에서 알려진 계정.
    var knownSlugs: Set<String> { config.pooledSlugs }

    func applyTick(_ result: TickResult, at now: Date) {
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
        self.config = config
        configProblem = nil
    }

    func applyConfigProblem(_ problem: String) {
        configProblem = problem
    }

    func applyStateProblem(_ problem: String?) {
        stateProblem = problem
    }

    /// 잠자기에서 깨어났다. 다른 기기의 사용량은 잠든 동안에도 늘 수 있으므로 캐시된 사용량을
    /// 전부 버리고 다음 판독까지 unknown 으로 둔다.
    func invalidateUsageOnWake() {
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
