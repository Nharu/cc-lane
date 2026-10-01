import Foundation

/// 실행 파일의 argv 가 고르는 동작.
///
/// 로그인 항목 등록은 앱 번들 자신의 프로세스에서 일어나야 하므로 같은 실행 파일에 argv 모드를 둔다.
/// 이 파일은 해석과 토큰 변환만 맡는 순수 코드다 — 프레임워크 열거형은 진입점이 이 파일의
/// `LoginItemStatus` 로 바꿔 넘기므로 테스트 타깃에서 ServiceManagement 없이 검사할 수 있다.
enum LoginItemCommand: Equatable {
    case status
    case register
    case unregister
    /// 플래그 없음과 그 밖의 인자. 메뉴바 앱으로 뜬다.
    case launchGUI

    static let statusFlag = "--login-item-status"
    static let registerFlag = "--register-login-item"
    static let unregisterFlag = "--unregister-login-item"

    /// `arguments[0]` 은 실행 파일 경로다. 그 뒤의 인자가 정확히 하나이고 그것이 세 플래그 중
    /// 하나일 때만 argv 모드다. 플래그에 다른 인자가 섞이면 GUI 로 뜬다 — 무엇을 할지 모르는
    /// 조합에서 등록을 바꾸지 않는다.
    static func parse(_ arguments: [String]) -> LoginItemCommand {
        let rest = arguments.dropFirst()
        guard rest.count == 1, let flag = rest.first else { return .launchGUI }
        switch flag {
        case statusFlag: return .status
        case registerFlag: return .register
        case unregisterFlag: return .unregister
        default: return .launchGUI
        }
    }
}

/// 로그인 항목 상태. 셸 쪽 프로브가 읽는 토큰과 일대일이다.
enum LoginItemStatus: Equatable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
    /// 프레임워크가 이 판본이 모르는 값을 냈다. 프로브는 이것을 판정 불가로 읽는다.
    case unknown(Int)

    var token: String {
        switch self {
        case .notRegistered: return "notRegistered"
        case .enabled: return "enabled"
        case .requiresApproval: return "requiresApproval"
        case .notFound: return "notFound"
        case .unknown(let raw): return "unknown:\(raw)"
        }
    }
}
