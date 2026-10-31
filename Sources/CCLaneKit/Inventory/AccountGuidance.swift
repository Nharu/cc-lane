import Foundation

/// 명령이 성공한 뒤 CLI 가 찍는 안내 줄. 문면을 라이브러리에 두어 시험이 CLI 가 찍을 줄 그대로를 본다.
package enum AccountGuidance {
    /// `account add` 뒤의 안내.
    ///
    /// 무인 사용을 켜라는 안내는 **이 도구가 준비한 디렉터리에만** 낸다. `--config-dir` 로 채택한
    /// 디렉터리는 공유 링크를 만들지 않았고 준비 상태를 이 도구가 모르므로, 채택했다는 사실과 예약
    /// 여부만 알린다.
    ///
    /// 발행 전용 행(``InventoryAccount/isPublishOnly``)에는 두 갈래 모두 무인 사용 안내 대신 같은 계정(cc)으로
    /// 로그인하고 무인 사용을 켜지 않는다는 안내를 낸다. 채택 갈래는 채택 사실 줄을 남기고 그 뒤에 더한다.
    package static func added(_ result: AccountAddResult) -> [String] {
        let account = result.account
        let publish = "다음: 사람이 \(account.configDir) 안에서 같은 계정(cc)으로 로그인한다 — "
            + "발행 전용 행이라 무인 사용은 켜지 않는다"
        guard result.provisioning != nil else {
            let check = result.driftInspected
                ? "`cc-lane account check` 가 드리프트를 본다"
                : "`cc-lane account check` 의 드리프트 검사 대상이 아니다"
            let adopted = "채택함: cc-lane 이 준비한 디렉터리가 아니다 — 공유 링크를 만들지 않았고 \(check). "
                + "interactive_reserved=\(account.interactiveReserved)"
            return account.isPublishOnly ? [adopted, publish] : [adopted]
        }
        if account.isPublishOnly { return [publish] }
        guard account.unattended == .disabled, !account.interactiveReserved else { return [] }
        return ["다음: 사람이 \(account.configDir) 안에서 로그인한 뒤 "
                + "`cc-lane account set \(account.id) --unattended enabled`"]
    }

    /// `account retire` 뒤의 안내.
    ///
    /// 되돌릴 수 없는 정리(디렉터리 폐기·키체인 슬롯 삭제)에 조건을 붙인다. 라우터는 런 시작 시점의
    /// 인벤토리를 그 런이 끝날 때까지 쓰므로, 은퇴 검사를 통과했다는 것은 **지금** 살아 있는 임대가
    /// 없다는 뜻일 뿐이다.
    package static func retired(_ result: AccountRetireResult) -> [String] {
        [
            "은퇴함: \(result.account.id) (인벤토리에서 뺐다)",
            "남은 사람 단계: 이 계정이 draining 으로 바뀌기 전에 시작한 자동 운행 런은 런 시작 시점의 인벤토리를 "
                + "쓰므로 은퇴 뒤에도 이 디렉터리에 새 임대를 줄 수 있다. 그런 런이 모두 끝난 뒤에 디렉터리 "
                + "\(result.account.configDir) 를 휴지통으로 옮기고, 그 디렉터리의 키체인 슬롯을 사람이 지운다.",
        ]
    }
}
