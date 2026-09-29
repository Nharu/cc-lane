import CryptoKit
import Foundation

/// 조직 식별자의 유일한 바깥 표현 — 조직 uuid 문자열(UTF-8)의 sha256 앞 16 hex(소문자).
///
/// 원문 uuid 는 이 타입을 만드는 순간 버려진다. 사용량 파일·오류·로그에 조직을 적을 자리가 이것
/// 하나뿐이어야 원문이 새지 않는다. 같은 해시를 가진 계정들이 한 할당량 그룹이고, 그 그룹은 저장
/// 필드가 아니라 판독하는 쪽이 이 값으로 파생한다.
///
/// uuid 는 대소문자·공백을 포함해 **받은 문자열 그대로** 해시한다. 트래커 행과 계정 디렉터리의 조인이
/// 이 값의 동등으로 이뤄지므로, 한쪽만 정규화하면 같은 조직이 서로 다른 그룹으로 갈린다.
struct OrgHash: Hashable, Sendable {
    let value: String

    init(organizationUUID: String) {
        let digest = SHA256.hash(data: Data(organizationUUID.utf8))
        value = String(digest.map { String(format: "%02x", $0) }.joined().prefix(Self.hexLength))
    }

    static let hexLength = 16
}
