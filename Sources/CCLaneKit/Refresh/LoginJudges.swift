import Foundation

// 실행 타깃이 로그인 판정기를 얻는 입구.
//
// 판정기의 어댑터(keychain 저장소·ACL 검사·릴레이·프로브·평문 조회)는 여기서만 조립하고 밖으로
// 건네지 않는다. 입구는 경로와 사용자 이름을 문자열로 받는다 — 환경은 실행 타깃의 합성 루트가 읽고,
// 엔진은 자기 루트를 해석하지 않는다.

package enum LoginJudges {
    /// 상주 에이전트가 자격을 한 번 읽을 때의 제한 시간. 부하로 `security` 가 늦게 답해도 실패로 세지 않을
    /// 만큼 길다. 갱신 잠금 안의 읽기에는 쓰지 않는다 — 잠금의 보유 상한이 저장소의 기본 제한을 전제로 한다.
    static let agentReadDeadline: Duration = .seconds(5)

    /// 주입된 keychain 파일 하나로 스코프된 프로덕션 판정기. 부를 때마다 새 릴레이를 만들므로 프로세스에서
    /// 한 번만 부르고, 돌려받은 판정기를 모든 판정 호출이 공유한다.
    ///
    /// `environmentUser` 는 합성 루트가 읽은 사용자 환경값, `systemUserName` 은 시스템 사용자 이름이다.
    /// CC 는 앞의 것이 비어 있지 않으면 그것을 keychain 계정으로 쓴다.
    package static func production(keychainPath: String, environmentUser: String?, systemUserName: String?,
                                   policy: LoginJudgePolicy) -> LoginJudge {
        let store = SecurityCLIKeychain(environment: InjectedLoginKeychainPath(keychainPath: keychainPath),
                                        runner: SecuritySpawn(), readDeadline: agentReadDeadline)
        let reader = LoginKeychainReader(store: store, access: LoginKeychainAccessCheck(keychainPath: keychainPath))
        return LoginJudge(keychain: LoginKeychainRelay(reader: reader),
                          plaintext: LoginFileStatPresence(),
                          remote: LoginHTTPSProbe(timeout: policy.remoteTimeout),
                          account: LoginKeychainAccount(environmentUser: environmentUser,
                                                        systemUserName: systemUserName),
                          now: Date.init,
                          sleep: { duration in try await Task.sleep(for: duration) },
                          deadlineArming: LoginDispatchDeadlineArming(),
                          policy: policy)
    }

    /// 주입된 keychain 파일 하나로 스코프된 사용량 수집기. 판정기와 같은 keychain 저장소·판독기·ACL 점검기
    /// 구현을 여기서 조립해 수집 쪽 조립에 넘긴다 — 전송·갱신기·자격의 주인 판독·표지 확인은 수집 쪽이 묶는다.
    /// 되쓰지 못한 갱신 블롭을 돌려받은 값의 메모리에 두므로 수명마다 한 번만 부른다.
    ///
    /// - Parameters:
    ///   - credentialsSignal: 갱신한 자격을 되써 넣은 설정 디렉터리에 보낼 자격 파일 신호. 감사 행위자는 조립
    ///     지점이 정한다.
    ///   - lifetimeRemaining: 수명 마감까지 남은 시간. 회차 상한보다 짧으면 새 갱신 요청을 시작하지 않는다.
    package static func usageCollection(keychainPath: String, environmentUser: String?, systemUserName: String?,
                                        usage: UsageEnvironment, engine: EngineEnv,
                                        credentialsSignal: LaneCredentialsSignal,
                                        lifetimeRemaining: @escaping @Sendable () -> Duration?) -> UsageCollection {
        let environment = InjectedLoginKeychainPath(keychainPath: keychainPath)
        let readingStore = SecurityCLIKeychain(environment: environment, runner: SecuritySpawn(),
                                               readDeadline: agentReadDeadline)
        let refreshStore = SecurityCLIKeychain(environment: environment, runner: SecuritySpawn())
        let access = LoginKeychainAccessCheck(keychainPath: keychainPath)
        return UsageCollection.assemble(
            readingStore: readingStore, refreshStore: refreshStore, access: access,
            keychainAccount: LoginKeychainAccount(environmentUser: environmentUser, systemUserName: systemUserName).name,
            usage: usage, engine: engine, credentialsSignal: credentialsSignal, lifetimeRemaining: lifetimeRemaining)
    }

    /// 수집기가 읽는 엔진 환경. 차용 명령과 같은 자리 — 계정 홈의 cc 레인 설정 디렉터리와 그 아래 vault —
    /// 를 가리키고, 실행 상태 자리는 사용량 디렉터리다. 수집기는 그 vault 의 풀 파일·재결속
    /// 백업과 레인 설정 디렉터리 표를 읽고, 레인·파킹 슬롯을 갱신하는 동안 그 vault 의 잠금을 쥔다.
    package static func usageEngine(_ usage: UsageEnvironment) -> EngineEnv {
        let accountHome = URL(fileURLWithPath: usage.inventory.home, isDirectory: true)
        let ccLane = accountHome.appendingPathComponent(FeatureSwitch.laneDirectoryName, isDirectory: true)
        return EngineEnv(vaultRoot: ccLane.appendingPathComponent("vault", isDirectory: true),
                         runStateRoot: usage.usageDirectory,
                         laneConfigRoots: EngineEnv.laneConfigRoots(accountHome: accountHome))
    }

    /// 사용자 기본 keychain 의 파일 경로. CC 는 경로 없이 쓰므로 자격 항목이 여기에 있다. 풀지 못하면
    /// 판정기를 조립하지 말아야 한다 — 추측한 경로는 풀 전체를 신선한 logged_out 으로 만든다.
    package static func defaultKeychainPath() throws(KeychainError) -> String {
        try LegacyKeychainAPI.defaultKeychainPath()
    }
}

/// 입구가 받은 경로를 그대로 싣는 환경. 파일 밖에서 만들 일이 없어 private 이다.
private struct InjectedLoginKeychainPath: KeychainEnvironment {
    let keychainPath: String
}
