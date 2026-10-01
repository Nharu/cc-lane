import Testing
import Foundation
@testable import CCLaneKit

// 로그인 항목 argv 해석과 상태 토큰. 소스는 `AppPresentation` 심볼릭 링크로 앱 타깃과 같은 파일을
// 이 모듈에 컴파일한다 — ServiceManagement 없이 검사한다.
@Suite struct LoginItemCommandTests {
    private static let exe = "/Applications/cc-lane.app/Contents/MacOS/CCLaneApp"

    @Test func flagsSelectTheirCommands() {
        #expect(LoginItemCommand.parse([Self.exe, "--login-item-status"]) == .status)
        #expect(LoginItemCommand.parse([Self.exe, "--register-login-item"]) == .register)
        #expect(LoginItemCommand.parse([Self.exe, "--unregister-login-item"]) == .unregister)
    }

    @Test func noArgumentsLaunchesTheApp() {
        #expect(LoginItemCommand.parse([Self.exe]) == .launchGUI)
        #expect(LoginItemCommand.parse([]) == .launchGUI)
    }

    /// 모르는 인자와 플래그가 섞인 조합은 등록을 바꾸지 않고 앱으로 뜬다.
    @Test func otherArgumentsLaunchTheApp() {
        #expect(LoginItemCommand.parse([Self.exe, "-NSDocumentRevisionsDebugMode", "YES"]) == .launchGUI)
        #expect(LoginItemCommand.parse([Self.exe, "--bogus"]) == .launchGUI)
        #expect(LoginItemCommand.parse([Self.exe, "--register-login-item", "--login-item-status"]) == .launchGUI)
        #expect(LoginItemCommand.parse(["--login-item-status"]) == .launchGUI)
    }

    @Test func statusesMapToProbeTokens() {
        #expect(LoginItemStatus.notRegistered.token == "notRegistered")
        #expect(LoginItemStatus.enabled.token == "enabled")
        #expect(LoginItemStatus.requiresApproval.token == "requiresApproval")
        #expect(LoginItemStatus.notFound.token == "notFound")
        #expect(LoginItemStatus.unknown(7).token == "unknown:7")
    }
}
