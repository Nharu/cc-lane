import CCLaneKit
import Foundation

/// 상주 발행이 판정기를 얻는 조립. 실행 타깃에서 판정기 입구와 키체인 경로를 이름으로 부르는 곳은
/// 이 파일뿐이다.
///
/// 조립은 기본 키체인 경로 해석 → 그 실경로가 홈 아래 `Library/Keychains/` 인지 검사 → 정책 기본값 →
/// 판정기 입구 한 번의 순서로 돈다. 경로 해석이 던지면 그대로 던져 루프가 다음 틱에 다시 시도하게 하고,
/// 검사 실패와 정책 nil 은 그 수명 동안 다시 시도하지 않는 실패로 돌려준다. 판정기를 얻은 뒤 이 클로저를
/// 다시 부르지 않는 것은 루프가 진다.
enum LoginJudgeAssembly {
    /// `home` 과 `environmentUser` 는 합성 루트가 실행 시 읽은 `HOME`·`USER` 값이다.
    static func closure(home: String?, environmentUser: String?) -> @Sendable () throws -> LoginFeedAssembly {
        {
            let keychainPath = try LoginJudges.defaultKeychainPath()
            guard isUnderHomeKeychains(keychainPath, home: home) else {
                return .failed(.keychainPathOutsideHome)
            }
            guard let policy = LoginJudgePolicy() else { return .failed(.policyNil) }
            return .assembled(LoginJudges.production(keychainPath: keychainPath, environmentUser: environmentUser,
                                                     systemUserName: NSUserName(), policy: policy))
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
