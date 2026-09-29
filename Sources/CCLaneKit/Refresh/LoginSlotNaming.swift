import CryptoKit
import Foundation

// CC 가 config_dir 에서 keychain 슬롯과 계정을 고르는 규칙을 순수 함수로 옮긴다.

enum LoginSlotNaming {
    /// 슬롯 유도의 결과. 무효한 입력은 슬롯을 만들지 않는다.
    enum Derivation: Sendable, Equatable {
        case service(String)
        case invalid(InvalidSubject)
    }

    /// NFC 정규화한 config_dir 의 UTF-8 SHA-256 앞 8자리 소문자 16진을 접두사 뒤에 붙인다.
    /// 빈 값은 CC 에서 접미사 없는 사람의 기본 슬롯을 가리키므로 유도하지 않는다.
    static func service(forConfigDir configDir: String) -> Derivation {
        if configDir.isEmpty { return .invalid(.empty) }
        if configDir.allSatisfy(\.isWhitespace) { return .invalid(.whitespaceOnly) }
        guard configDir.hasPrefix("/") else { return .invalid(.notAbsolute) }
        let normalized = configDir.precomposedStringWithCanonicalMapping
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return .service(VaultSlotNaming.servicePrefix + hex.prefix(8))
    }
}

/// CC 가 keychain 항목의 계정으로 쓰는 이름. 환경값이 비어 있지 않으면 그것, 아니면 시스템 값이고,
/// 둘 다 없거나 허용 문자 밖이면 고정 대체 이름이다.
struct LoginKeychainAccount: Sendable, Equatable {
    static let fallbackName = "claude-code-user"

    let name: String

    init(environmentUser: String?, systemUserName: String?) {
        let candidate: String?
        if let environmentUser, !environmentUser.isEmpty {
            candidate = environmentUser
        } else {
            candidate = systemUserName
        }
        guard let candidate, Self.isAcceptable(candidate) else {
            name = Self.fallbackName
            return
        }
        name = candidate
    }

    /// `^[a-zA-Z0-9._-]+$`
    private static func isAcceptable(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
                || scalar == "." || scalar == "_" || scalar == "-"
        }
    }
}
