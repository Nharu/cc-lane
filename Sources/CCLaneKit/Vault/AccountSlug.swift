import Foundation

/// 경로와 서비스명에 실릴 수 있음이 **이미 검증된** slug.
///
/// **검사가 아니라 값역이다.** 슬롯을 만드는 자리마다 `isValidSlug` 를 부르는 형태는 새 진입점이
/// 생길 때마다 다시 지켜야 하는 규율이고, 이 트리는 그 형태를 명시적으로 기각한다. 대신 검증을
/// 통과할 때만 값이 존재하게 만들면 미검증 slug 가 경로 구성에 도달하는 것이 런타임 검사에
/// 걸리는 게 아니라 **애초에 구성 불가능**해진다.
///
/// 막는 것이 무엇인지 구체적으로: `VaultLayout.snapshotFile(slug:)` 은
/// `appendingPathComponent` 로 경로를 만드는데 그 API 는 `..` 를 정규화하지 않고, 착지시키는
/// `rename(2)` 는 커널이 해소한다. 그래서 `"../../OUTSIDE/pwned"` 같은 slug 는 vault 밖에
/// 파일을 쓴다. 빈 문자열은 숨김 파일을 만든다. 두 경우 다 이 타입의 이니셜라이저가 거부한다.
///
/// 문자열에서 이 타입으로 들어오는 자리가 곧 **신뢰 경계**다 — 풀 파일에서 읽은 slug 도 그
/// 경계를 통과해야 슬롯이 된다.
struct AccountSlug: Hashable, Sendable {
    /// 검증을 통과한 원문.
    let rawValue: String

    /// 서비스명 가드를 통과하는 slug 일 때만 값을 만든다.
    init?(_ rawValue: String) {
        guard VaultSlotNaming.isValidSlug(rawValue) else { return nil }
        self.rawValue = rawValue
    }
}

extension AccountSlug: CustomStringConvertible {
    var description: String { rawValue }
}
