import Foundation

/// 호출자가 이미 쥔 판정 하나 — 판정한 주체와 그 선 위 토큰.
package struct UsageLoginEntry: Sendable, Equatable {
    package let subject: LoginSubject
    package let token: LoginToken

    package init(subject: LoginSubject, token: LoginToken) {
        self.subject = subject
        self.token = token
    }
}

/// 사용량 파일의 `login` 을 어디서 얻는가. 발행 한 번에 한 번 읽히는 값이다.
///
/// 발행은 판정을 하지 않는다. 판정은 비동기이고 발행 경로 밖에서 돌아야 하므로, 판정을 돌리는 쪽이 쥔
/// 결과를 스냅숏으로 넘긴다. 한 파일은 한 모드로만 쓰인다 — 두 판정기의 `ok` 는 뜻이 달라서, 섞으면
/// 소비자가 어느 쪽 값인지 가를 수 없다.
package enum UsageLoginSource: Sendable, Equatable {
    /// 판정기를 주입하지 않는다 — `.claude.json` 판정을 `LoginToken` 철자로 싣는다.
    case claudeJSON
    /// 호출자가 이미 쥔 판정의 스냅숏. 발행 한 번에 한 번 읽힌다.
    case judged([UsageLoginEntry])

    /// 계정 하나의 `login`. 판정할 수 없으면 `nil`(JSON `null`)이다.
    ///
    /// `.judged` 는 인벤토리의 id 와 축자 `config_dir` 로 만든 주체와 같은 항목이 정확히 하나일 때만 그
    /// 토큰이다. 없거나 둘 이상이면 `.claude.json` 판정으로 대신 채우지 않는다.
    ///
    /// 계정이 파킹됐거나 위치를 정하지 못하면 두 모드 모두 `nil` 이다 — 설정 디렉터리의 로그인 상태는 지금 레인에
    /// 든 계정의 것이다.
    func token(id: String, configDir: String, identity: AccountIdentity, owner: UsageSlotOwner) -> LoginToken? {
        if owner == .parked || owner == .unknown { return nil }
        switch self {
        case .claudeJSON:
            switch identity.login {
            case .ok: return .ok
            case .loggedOut: return .loggedOut
            case .unknown: return nil
            }
        case .judged(let entries):
            let subject = LoginSubject(id: id, configDir: configDir)
            let matches = entries.filter { $0.subject == subject }
            return matches.count == 1 ? matches[0].token : nil
        }
    }
}
