import SwiftUI

/// 메뉴바 액세서리 앱.
///
/// 실행 파일의 진입점은 `AppEntry` 이고, argv 에 로그인 항목 명령이 없을 때 이 앱의 `main()` 을 부른다.
/// 씬은 델리게이트가 쥔 `EngineState` 를 **넘겨받아 보여 줄 뿐**이다. 씬의 내용 클로저는 메뉴가
/// 열릴 때만 평가되므로 여기서는 아무것도 만들지 않는다. 드롭다운은 계정 행마다 대화형 토글을
/// 두므로 `.window` 스타일이다.
struct CCLaneApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(state: delegate.engineState, actions: delegate)
        } label: {
            MenuBarLabel(state: delegate.engineState)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(state: delegate.engineState, actions: delegate)
        }

        // 등록 흐름은 델리게이트가 쥔다. 창이 닫히면 진행 중인 로그인 프로세스를 끝낸다.
        Window(AccountRegistrationWindow.title, id: AccountRegistrationWindow.id) {
            if let flow = delegate.registrationFlow {
                AccountRegistrationView(flow: flow) { delegate.registrationWindowClosed() }
            } else {
                Text("계정 목록 경로를 정하지 못해 등록할 수 없습니다")
                    .font(.system(size: 12))
                    .padding(20)
                    .frame(width: 420)
            }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}
