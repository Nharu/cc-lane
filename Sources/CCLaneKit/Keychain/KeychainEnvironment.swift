// 픽스처-vs-프로덕션 seam. 어댑터가 건드릴 keychain 파일 경로를 주입으로만 받는다.

/// 어댑터의 모든 네이티브 조회·`security` 인자가 스코프할 keychain 파일 경로.
///
/// 단일 required·non-optional String이다. 경로를 주입 필수로 만들면 어댑터가
/// ambient 기본 search-list(= 미주입 실제 login keychain)로 폴백할 수 없어,
/// "어댑터는 미주입 keychain을 건드리지 않는다"가 구조적 불변식이 된다.
/// nil/기본 옵션은 그 문을 다시 연다.
///
/// 프로덕션에서는 엔진 root를 보유한 상위 타입이 root에서 이 경로를 계산해 conform한다.
internal protocol KeychainEnvironment: Sendable {
    var keychainPath: String { get }
}
