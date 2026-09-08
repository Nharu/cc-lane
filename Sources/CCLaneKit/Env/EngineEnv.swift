import Foundation

/// 엔진이 쓰는 두 주입 루트.
///
/// **엔진은 자기 루트를 스스로 해석하지 않는다 — 주입받는다.** 실제 루트를 프로세스 환경에서
/// 읽는 일은 실행 타깃의 조립 지점에만 있고, `EngineGuards` 의 엔진 전용 패턴이 엔진 안에서
/// 그 조회를 막는다. 그래서 이 타입은 편의가 아니라 그 금지의 반대편이다 — 금지만 있고 받을
/// 그릇이 없으면 엔진은 루트를 얻을 방법이 없다.
///
/// 두 루트를 한 값으로 묶는 이유: 테스트가 임시 디렉터리 하나를 만들어 두 루트를 그 아래로
/// 겨누면 어떤 엔진 코드도 사용자의 실제 자격증명을 만질 수 없다. 루트를 인자로 흩어 놓으면
/// 그 성질이 호출부마다 다시 지켜져야 하는 규율이 된다.
///
/// 저장 프로퍼티는 이 둘뿐이고 파생 경로는 ``VaultLayout`` 이 계산한다 — 경로 대수를 값 타입에
/// 넣으면 루트를 바꾸는 것과 레이아웃을 바꾸는 것이 같은 편집이 된다.
package struct EngineEnv: Sendable, Equatable {
    /// 비시크릿 store 의 루트. 프로덕션에서는 레인 설정 디렉터리 아래 `vault` 다.
    package let vaultRoot: URL
    /// 파이프라인 런 상태의 루트.
    package let runStateRoot: URL

    package init(vaultRoot: URL, runStateRoot: URL) {
        self.vaultRoot = vaultRoot
        self.runStateRoot = runStateRoot
    }
}
