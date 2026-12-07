import Foundation

/// `claude` 실행 파일의 고정 후보. 공식 설치기의 자리가 맨 앞이다.
///
/// 로그인 셸 없이 뜬 GUI 앱은 셸의 PATH 를 물려받지 않으므로 PATH 를 보지 않고 이 목록을 차례로 본다. 등록 창의
/// 위치 찾기와 계정 이동 승인 계약 검사가 같은 목록을 쓴다.
package enum ClaudeBinaryCandidates {
    package static func candidates(home: String) -> [String] {
        [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
         home + "/.claude/local/claude"]
    }
}
