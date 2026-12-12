import Foundation

/// 위험 고지의 id. 동의 기록(`consent.<id>`)의 키이고, 기능 id 와 같은 철자다.
package enum RiskNoticeID: String, CaseIterable, Sendable {
    case autoSwap = "auto-swap"
    case autoLending = "auto-lending"
    case profileCheck = "profile-check"
    case borrowEnable = "borrow-enable"
    case borrowStart = "borrow-start"
}

/// 고지 하나. 판은 문면의 뜻이 바뀔 때 올리며, 기록된 동의의 판이 이보다 낮으면 다시 묻는다.
package struct RiskNotice: Equatable, Sendable {
    package let id: RiskNoticeID
    package let version: Int64
    /// 공통 머리 뒤에 고지별 문면이 이어진 줄들.
    package let lines: [String]
}

/// 다섯 위험 고지의 목록.
///
/// 공통 머리는 비공식 도구라는 것, 전환·차용이 Claude 자격증명을 키체인 안에서 보관·이동하므로 계정이
/// 예고 없이 제한·정지될 수 있다는 것, 본인 소유 계정만 쓴다는 것이다. 고지별 문면은 그 기능이 무엇을
/// 하는지만 더한다.
package enum RiskNotices {
    package static let common: [String] = [
        "cc-lane 은 Anthropic 이 만들거나 지원하는 도구가 아닌 비공식 도구입니다.",
        "계정 전환과 차용은 Claude 자격증명을 이 기기의 키체인 안에서 보관하고 옮깁니다. 이 때문에 계정이 예고 없이 제한되거나 정지될 수 있습니다.",
        "본인이 소유한 계정에만 사용하십시오.",
    ]

    package static func notice(_ id: RiskNoticeID) -> RiskNotice {
        RiskNotice(id: id, version: 1, lines: common + [specific(id)])
    }

    package static var all: [RiskNotice] { RiskNoticeID.allCases.map(notice) }

    private static func specific(_ id: RiskNoticeID) -> String {
        switch id {
        case .autoSwap:
            return "자동 스왑은 사용량에 따라 레인에 묶인 계정을 사람의 조작 없이 다른 계정으로 바꿉니다."
        case .autoLending:
            return "자동 대여는 한 계정의 남은 사용량을 같은 사람의 다른 레인에 자동으로 내어 줍니다."
        case .profileCheck:
            return "profile 원격 확인은 공개 문서로 보장되지 않은 api/oauth/profile 엔드포인트를 호출하며, 예고 없이 동작을 멈출 수 있습니다."
        case .borrowEnable:
            return "자동 차용은 조건이 맞으면 다른 계정의 자격증명을 레인으로 자동으로 옮깁니다."
        case .borrowStart:
            return "수동 차용은 지금 다른 계정의 자격증명을 레인으로 옮깁니다."
        }
    }
}
