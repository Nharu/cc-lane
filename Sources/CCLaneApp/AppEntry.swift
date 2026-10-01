import Foundation
import ServiceManagement

/// 실행 파일의 진입점.
///
/// AppKit 객체를 하나도 만들기 전에 argv 를 본다. 로그인 항목 명령이면 그것만 하고 끝나므로
/// `DaemonLock`·vault·링크 치유·메뉴바를 건드리지 않는다. 그 밖에는 메뉴바 앱으로 넘긴다.
/// `agent(plistName:)` 은 호출한 앱의 `Contents/Library/LaunchAgents` 에서 plist 를 찾으므로
/// 등록은 번들 자신의 이 프로세스에서 해야 한다.
@main
@MainActor
enum AppEntry {
    /// `Scripts/mkapp.sh` 가 번들에 쓰는 에이전트 plist 이름(`$BUNDLE_ID.plist`)과 같다.
    private static let agentPlistName = "cc-lane.app.plist"

    static func main() {
        switch LoginItemCommand.parse(CommandLine.arguments) {
        case .status:
            print(currentStatus().token)
            exit(0)
        case .register:
            exit(register())
        case .unregister:
            exit(unregister())
        case .launchGUI:
            CCLaneApp.main()
        }
    }

    private static var service: SMAppService { SMAppService.agent(plistName: agentPlistName) }

    private static func currentStatus() -> LoginItemStatus {
        let status = service.status
        switch status {
        case .notRegistered: return .notRegistered
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .unknown(status.rawValue)
        }
    }

    /// 이미 `enabled` 이면 먼저 해제한다 — 교체된 번들을 같은 라벨로 다시 bootstrap 시키기 위해서다.
    /// 끝난 뒤 상태가 `enabled` 일 때만 0 이다.
    private static func register() -> Int32 {
        if currentStatus() == .enabled {
            do {
                try service.unregister()
            } catch {
                reportError("unregister", error)
            }
        }
        do {
            try service.register()
        } catch {
            reportError("register", error)
        }
        let after = currentStatus()
        print(after.token)
        return after == .enabled ? 0 : 1
    }

    /// 이미 해제된 상태도 성공이다. 해제 뒤에도 등록이 살아 있을 때만 1 이다.
    private static func unregister() -> Int32 {
        do {
            try service.unregister()
        } catch {
            reportError("unregister", error)
        }
        let after = currentStatus()
        print(after.token)
        switch after {
        case .enabled, .requiresApproval: return 1
        case .notRegistered, .notFound, .unknown: return 0
        }
    }

    private static func reportError(_ operation: String, _ error: any Error) {
        FileHandle.standardError.write(Data("CCLaneApp: \(operation) 실패 — \(error)\n".utf8))
    }
}
