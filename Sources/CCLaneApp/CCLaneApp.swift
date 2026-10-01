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
    }
}
