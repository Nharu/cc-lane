import Foundation
import Observation

/// 알림 권한 상태. 프레임워크 타입을 그대로 쓰지 않는 이유는 이 파일이 시험 타깃에도
/// 컴파일되기 때문이다 — 운영 어댑터가 프레임워크 값을 이 값으로 옮긴다.
enum NotificationAuthorization: Equatable, Sendable {
    case notDetermined
    case denied
    case authorized
    /// 이 프로세스에서 알림 센터를 쓸 수 없다(번들 없이 실행됐다). 경고를 받을 수 없다는 점에서
    /// 거부와 같게 표시한다.
    case unavailable
}

/// 알림 권한의 조회와 요청. 운영 구현은 앱 전용 파일에 있다.
protocol NotificationAuthorizing: Sendable {
    func authorizationStatus() async -> NotificationAuthorization
    /// 시스템 권한 대화상자를 띄운다. 허용되면 `true`.
    func requestAuthorization() async -> Bool
}

/// 배너 하나. `identifier` 는 `borrow.<사유>.<키>` 꼴이고, 리셋권 알림은 `resetpass.press.<리셋권 id>.<창>.<그 창
/// 리셋 epoch>` 와 `resetpass.expiry.<리셋권 id>` 꼴이다.
struct NotificationContent: Equatable, Sendable {
    let identifier: String
    let title: String
    let body: String
}

/// 배너 게시. 운영 구현은 앱 전용 파일에 있다.
protocol NotificationPosting: Sendable {
    func post(_ content: NotificationContent) async
}

/// 아무것도 게시하지 않는 게시기. 게시기를 넘기지 않은 게이트의 기본값이다.
struct SilentNotificationPoster: NotificationPosting {
    func post(_ content: NotificationContent) async {}
}

/// 권한 안내를 연 계기.
enum MeaningfulMoment: Equatable, Sendable {
    /// 사용률이 경고 임계에 닿았다.
    case warningThreshold
    /// 권한이 미결정인 채 차용 사건이 났다.
    case borrowEvent
    /// 리셋권을 지금 누를 때이거나 리셋권 만료가 가깝다.
    case resetPass
}

/// 알림 권한의 상태기계와 배너 게시.
///
/// 규칙은 셋이다. 기동 시에는 **상태만** 확인하고 요청하지 않는다. 요청은 첫 의미 있는 순간
/// (경고 임계 첫 도달, 첫 차용 사건, 첫 리셋권 알림)에 앱이 먼저 왜 필요한지 보여 준 뒤, 사용자가 그 안내에 응할 때만 한다.
/// 거부되면 고정 배너를 띄운다 — 알림만으로 전달되는 치명 상태가 없도록, 경고를 받지 못한다는
/// 사실 자체를 드롭다운이 계속 보여 준다.
///
/// 게시는 권한을 받은 뒤에만 한다. 그 전의 사건은 나중에 다시 띄우지 않고, 호출자가 드롭다운의 최근 알림으로 보인다.
@Observable
@MainActor
final class NotificationGate {
    enum Phase: Equatable, Sendable {
        /// 아직 상태를 확인하지 않았다.
        case unchecked
        /// 미결정. 첫 의미 있는 순간을 기다린다.
        case awaitingMeaningfulMoment
        /// 의미 있는 순간이 왔고 안내를 보이는 중이다. 사용자가 응하면 요청한다.
        case priming
        case authorized
        case denied
        case unavailable
    }

    static let deniedBannerText = "알림이 꺼져 있어 스왑 전에 경고받지 못합니다"
    static let primingText = "사용량이 경고 임계에 닿았습니다. 스왑 전에 경고를 받으려면 알림을 허용하십시오."
    static let borrowPrimingText = "차용 상태가 바뀌었습니다. 차용과 반환을 배너로 받으려면 알림을 허용하십시오."
    static let resetPassPrimingText = "리셋권을 누르거나 쓸 때가 왔습니다. 리셋권 알림을 배너로 받으려면 알림을 허용하십시오."
    /// 시스템 설정의 알림 패널.
    static let settingsDeepLink = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!

    private let authorizer: any NotificationAuthorizing
    private let poster: any NotificationPosting
    private(set) var phase: Phase = .unchecked
    /// 안내를 연 계기. 안내가 열린 적이 없으면 `nil` 이다.
    private(set) var primingMoment: MeaningfulMoment?

    init(authorizer: any NotificationAuthorizing, poster: any NotificationPosting = SilentNotificationPoster()) {
        self.authorizer = authorizer
        self.poster = poster
    }

    /// 경고를 받지 못한다는 고정 배너를 띄울 상태인가.
    var showsDeniedBanner: Bool { phase == .denied || phase == .unavailable }

    /// 드롭다운의 권한 안내 문구. 안내를 연 계기에 따라 다르다.
    var primingMessage: String {
        switch primingMoment {
        case .borrowEvent: return Self.borrowPrimingText
        case .resetPass: return Self.resetPassPrimingText
        case .warningThreshold, nil: return Self.primingText
        }
    }

    /// 기동 시 확인. 상태만 읽고 요청하지 않는다.
    func checkAtLaunch() async {
        apply(await authorizer.authorizationStatus())
    }

    /// 시스템 설정에서 돌아온 뒤 등 상태가 바뀌었을 수 있을 때 다시 읽는다. 요청하지 않는다.
    func refresh() async {
        guard phase != .unchecked else { return }
        let status = await authorizer.authorizationStatus()
        // 안내 중에 다시 읽어도 미결정이면 안내를 거두지 않는다.
        if phase == .priming, status == .notDetermined { return }
        apply(status)
    }

    /// 첫 의미 있는 순간. 미결정이면 안내를 띄우고 그 계기를 남긴다. 요청은 여기서 하지 않는다.
    func meaningfulMomentReached(_ moment: MeaningfulMoment = .warningThreshold) {
        guard phase == .awaitingMeaningfulMoment else { return }
        phase = .priming
        primingMoment = moment
    }

    /// 배너 묶음을 게시한다. 권한을 받았을 때만 게시하고, 게시하지 않은 것을 돌려준다.
    ///
    /// 미결정인 채 비지 않은 묶음이 오면 차용 사건을 계기로 안내를 연다. 그 묶음은 게시하지 않는다.
    func deliver(_ contents: [NotificationContent]) async -> [NotificationContent] {
        guard !contents.isEmpty else { return [] }
        if phase == .awaitingMeaningfulMoment { meaningfulMomentReached(.borrowEvent) }
        guard phase == .authorized else { return contents }
        for content in contents {
            await poster.post(content)
        }
        return []
    }

    /// 사용자가 안내에 응했다. 이 경로만이 요청한다.
    func primingAccepted() async {
        guard phase == .priming else { return }
        let granted = await authorizer.requestAuthorization()
        phase = granted ? .authorized : .denied
    }

    private func apply(_ status: NotificationAuthorization) {
        switch status {
        case .notDetermined: phase = .awaitingMeaningfulMoment
        case .denied: phase = .denied
        case .authorized: phase = .authorized
        case .unavailable: phase = .unavailable
        }
    }
}
