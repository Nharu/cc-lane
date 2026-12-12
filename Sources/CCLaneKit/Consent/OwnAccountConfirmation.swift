import Foundation

/// 계정 등록 앞의 본인 계정 확인.
///
/// 등록할 때마다 고지를 보이고 확인을 받는다(대화형 `yes`, 비대화형 `--own-account`). 확인은 어느 파일에도
/// 기록하지 않으므로 다음 등록에서도 다시 묻는다. CLI `account add` 와 앱 계정 등록 창이 같은 문면을 쓴다.
package enum OwnAccountConfirmation {
    package static let noticeLines: [String] = [
        "본인이 소유한 Claude 계정만 등록할 수 있습니다.",
        "다른 사람의 계정을 등록하거나 다른 사람에게 계정을 빌려주는 사용은 지원하지 않습니다.",
    ]
    package static let question = "본인이 소유한 계정이면 yes 를 입력하십시오:"
    package static let refusalToken = "own_account_unconfirmed"

    /// 고지를 보이고 확인을 받는다. 확인되지 않으면 표준 오류에 낼 거절 줄을 돌려준다.
    package static func confirm(_ input: ConfirmationInput) -> String? {
        input.show(noticeLines)
        return input.confirms(question) ? nil : "cc-lane: 거부: \(refusalToken)"
    }
}
