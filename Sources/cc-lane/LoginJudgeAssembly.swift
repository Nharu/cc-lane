import CCLaneKit
import Foundation

/// 상주 발행이 판정기를 얻는 조립. 실행 타깃에서 판정기 입구와 키체인 경로를 이름으로 부르는 곳은
/// 이 파일뿐이다.
///
/// 조립은 기본 키체인 경로 해석 → 그 실경로가 홈 아래 `Library/Keychains/` 인지 검사 → profile 원격 확인
/// 허용 판독을 담은 정책 → 판정기 입구 한 번의 순서로 돈다. 경로 해석이 던지면 그대로 던져 루프가 다음 틱에
/// 다시 시도하게 하고, 검사 실패와 정책 nil 은 그 수명 동안 다시 시도하지 않는 실패로 돌려준다. 판정기를
/// 얻은 뒤 이 클로저를 다시 부르지 않는 것은 루프가 진다.
///
/// 사용량 수집 작업도 같은 키체인 경로로 여기서 조립해 판정기와 함께 싣는다. 수집기는 루프가 수집 작업을 열 때
/// 수집용 입구로 한 번 만든다 — 되쓰지 못한 갱신 블롭을 수명 동안 메모리에 둔다.
enum LoginJudgeAssembly {
    /// `home` 과 `environmentUser` 는 합성 루트가 실행 시 읽은 `HOME`·`USER` 값이다. `configFile` 은 합성
    /// 루트가 설정 파일 위치 함수로 얻은 정책 설정 파일이고, 허용 판독은 원격 깊이 판정마다 그 파일에서
    /// `profileCheck` 효력을 새로 읽는다. 파일을 읽지 못하면 효력은 꺼짐이라 허용하지 않음으로 답한다.
    /// `environment` 는 발행기와 같은 사용량 환경이고 수집 상태 파일·표지·설치 기록의 위치를 준다.
    static func closure(home: String?, environmentUser: String?, configFile: URL,
                        environment: UsageEnvironment) -> @Sendable () throws -> LoginFeedAssembly {
        {
            let keychainPath = try LoginJudges.defaultKeychainPath()
            guard isUnderHomeKeychains(keychainPath, home: home) else {
                return .failed(.keychainPathOutsideHome)
            }
            let profileCheck = FeatureSwitch(feature: .profileCheck, file: configFile)
            guard let policy = LoginJudgePolicy(remoteCheckAllowed: { profileCheck.isEffective() }) else {
                return .failed(.policyNil)
            }
            let judge = LoginJudges.production(keychainPath: keychainPath, environmentUser: environmentUser,
                                               systemUserName: NSUserName(), policy: policy)
            let collection = LoginFeedCollection { lifetimeRemaining in
                let engine = LoginJudges.usageEngine(environment)
                let usage = LoginJudges.usageCollection(
                    keychainPath: keychainPath, environmentUser: environmentUser, systemUserName: NSUserName(),
                    usage: environment, engine: engine,
                    credentialsSignal: .recording(
                        audit: AuditLog(path: engine.vaultRoot.appendingPathComponent("cc-lane.log.jsonl")),
                        actor: .keepWarm),
                    lifetimeRemaining: lifetimeRemaining)
                return { accounts in await usage.runRound(accounts: accounts) }
            }
            return .assembled(judge, collection: collection)
        }
    }

    /// 두 경로를 실경로로 푼 뒤 키체인 경로가 `<홈>/Library/Keychains/` 로 시작하는지. 홈이 없거나 상대
    /// 경로이거나 둘 중 하나가 풀리지 않으면 거짓이다.
    private static func isUnderHomeKeychains(_ keychainPath: String, home: String?) -> Bool {
        guard let home, home.hasPrefix("/"),
              let resolvedHome = resolved(home), let resolvedKeychain = resolved(keychainPath) else { return false }
        let prefix = (resolvedHome.hasSuffix("/") ? resolvedHome : resolvedHome + "/") + "Library/Keychains/"
        return resolvedKeychain.hasPrefix(prefix)
    }

    private static func resolved(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
}
