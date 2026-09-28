// 실행 타깃이 keychain 저장소와 슬롯을 얻는 입구.
//
// 프로덕션 어댑터(`SecurityCLIKeychain`)와 그것이 받는 spawner·환경 seam 은 넓히지 않는다 —
// 그것들은 어댑터를 테스트 더블과 갈아 끼우기 위한 의존성 주입 세부이고, 실행 타깃이 조립할
// 이유가 없다. 넓히면 앱이 spawner 를 직접 만들 수 있게 되어 「틱은 fork 0」이 규율로 내려앉는다.
// 같은 이유로 팩토리는 어댑터를 잠금 탐침 타입으로만 건넨다 — 앱이 자격증명을 읽고 쓰지 않는다는
// 성질이 관례가 아니라 타입으로 선다.

/// 실행 타깃용 keychain 팩토리.
package enum KeychainStores {
    /// 주입된 keychain 파일 하나로 스코프된 프로덕션 저장소의 잠금 탐침.
    ///
    /// 경로는 호출자가 계산해 넘긴다. 엔진은 자기 루트를 해석하지 않으므로 기본값을 두지 않으며,
    /// 기본값이 있으면 어댑터가 미주입 keychain 으로 폴백할 문이 다시 열린다.
    package static func production(keychainPath: String) -> any KeychainLockProbe {
        SecurityCLIKeychain(environment: InjectedKeychainPath(keychainPath: keychainPath),
                            runner: SecuritySpawn())
    }

    /// 계정 파킹 슬롯. slug 가 서비스명 가드를 통과하지 못하면 `nil` 이다.
    ///
    /// 이름은 vault 의 슬롯 대수에서 만든다 — 호출자가 서비스명 문자열을 조립하면 대수의 값역
    /// 밖(라이브 레인 슬롯 포함)을 겨누는 것이 규율 문제가 된다.
    package static func accountSlot(slug: String, account: String) -> KeychainSlot? {
        guard let validated = AccountSlug(slug) else { return nil }
        return VaultSlotNaming.accountSlot(slug: validated, account: account)
    }
}

/// 팩토리가 받은 경로를 그대로 싣는 환경. 파일 밖에서 만들 일이 없어 private 이다.
private struct InjectedKeychainPath: KeychainEnvironment {
    let keychainPath: String
}
