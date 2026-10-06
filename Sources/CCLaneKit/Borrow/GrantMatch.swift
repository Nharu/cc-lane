import Foundation

/// 두 자격 사본이 같은 grant 인지 판정한다.
///
/// 같은 grant 는 액세스 토큰이 같거나, 비어 있지 않은 리프레시 토큰이 같은 것이다. 빈 토큰끼리의 같음은
/// 근거가 아니다 — 비운 슬롯과 비운 슬롯을 같은 grant 로 읽으면 해제 판정이 아무 근거 없이 선다.
///
/// 거짓 양성이 없다. 리프레시가 토큰을 회전하면 두 값이 모두 바뀌어 같은 grant 를 다른 것으로 읽는
/// 거짓 음성만 생기고, 이것을 쓰는 쪽은 음성을 해제가 아니라 분쟁·배제 유지로 받는다.
///
/// 토큰 값은 가린 형의 비교 메서드로만 본다. 이 파일은 문자열을 꺼내지도 블롭을 스스로 디코드하지도
/// 않는다.
enum GrantMatch {
    static func matches(_ a: GrantCopy, _ b: GrantCopy) -> Bool {
        (!a.bearer.isEmpty && a.bearer.isSameCredential(as: b.bearer))
            || (!a.refresh.isEmpty && a.refresh.isSameHandle(as: b.refresh))
    }

    /// 두 블롭을 투영해 비교한다. 어느 쪽이든 grant 로 읽히지 않으면(빈 봉투·형 불일치) 같지 않다.
    static func matches(blob a: Data, blob b: Data) -> Bool {
        guard let left = LoginCredentialProjection.projectGrant(a),
              let right = LoginCredentialProjection.projectGrant(b)
        else { return false }
        return matches(left, right)
    }
}
