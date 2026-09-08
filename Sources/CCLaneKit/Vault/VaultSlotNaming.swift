import Foundation

/// 계정 슬롯 이름의 순수 문자열 대수. I/O 가 없다.
///
/// **라이브 레인 슬롯 이름은 이 대수의 값역 밖이다.** 라이브 슬롯의 접미사는 레인 설정 디렉터리
/// 경로의 해시라 네임스페이스 접두를 갖지 않는데, 이 대수는 모든 이름의 접미사 자리를
/// ``accountNamespace`` 또는 ``usageNamespace`` 로 시작하게 강제한다. 즉 vault 코드가 실수로
/// 라이브 슬롯을 겨누는 것은 규율의 문제가 아니라 값역의 문제다.
enum VaultSlotNaming {
    /// CC 자격증명 슬롯의 공통 서비스명 접두.
    static let servicePrefix = "Claude Code-credentials-"
    /// 계정 파킹 슬롯의 네임스페이스.
    static let accountNamespace = "acct-"
    /// monitor 전용 사용량 자격증명의 네임스페이스.
    static let usageNamespace = "usage-"

    /// 계정 파킹 슬롯의 서비스명.
    static func accountService(slug: String) -> String {
        servicePrefix + accountNamespace + slug
    }

    /// 사용량 전용 슬롯의 서비스명.
    static func usageService(slug: String) -> String {
        servicePrefix + usageNamespace + slug
    }

    static func accountSlot(slug: String, account: String) -> KeychainSlot {
        KeychainSlot(service: accountService(slug: slug), account: account)
    }

    static func usageSlot(slug: String, account: String) -> KeychainSlot {
        KeychainSlot(service: usageService(slug: slug), account: account)
    }

    /// 이 대수가 만들 수 있는 이름인지. 라이브 레인 슬롯은 접미사가 네임스페이스로 시작하지
    /// 않으므로 `false` 다.
    static func isVaultManaged(service: String) -> Bool {
        guard service.hasPrefix(servicePrefix) else { return false }
        let suffix = service.dropFirst(servicePrefix.count)
        return suffix.hasPrefix(accountNamespace) || suffix.hasPrefix(usageNamespace)
    }

    /// slug 가 서비스명에 실릴 수 있는지. 어댑터의 쓰기 경로가 서비스명에 이름 가드를 걸므로,
    /// 가드를 통과하지 못하는 slug 는 읽을 수는 있으나 쓸 수는 없는 슬롯을 만든다 — 그 비대칭을
    /// 슬롯을 만드는 자리에서 미리 잡는다.
    static func isValidSlug(_ slug: String) -> Bool {
        !slug.isEmpty && slug.allSatisfy { c in
            c.isASCII && (c.isLetter || c.isNumber || c == "-")
        }
    }
}
