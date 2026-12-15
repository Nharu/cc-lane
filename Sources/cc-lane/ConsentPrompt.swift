import CCLaneKit
import Foundation

/// 위험 고지와 본인 계정 확인의 터미널 쪽. 표준 입력이 터미널인지 판정하고, 줄 읽기와 고지 출력을 맡는다.
/// 무엇을 묻고 어떤 답을 받아들이는지는 Kit 이 정한다.
enum ConsentPrompt {
    /// `flagGiven` 은 그 명령의 비대화형 확인 플래그(`--accept-risk`·`--own-account`)를 받았는지다.
    static func input(flagGiven: Bool) -> ConfirmationInput {
        ConfirmationInput(flagGiven: flagGiven, interactive: isatty(STDIN_FILENO) == 1,
                          show: { lines in for line in lines { Console.out(line) } },
                          readLine: { Swift.readLine(strippingNewline: true) })
    }
}
