import Foundation
import Security

// SecItemCopyMatching 조회를 구성하는 유일한 곳. 시크릿 이동 경로는 SecItem을 아예 건드리지 않는다.
// 닫힌 enum이 시크릿 반환(kSecReturnData)을 구조적으로 배제한다 — 어느 케이스도 그것을 세팅하지 않으므로
// enum을 exhaustive하게 도는 테스트가 모든 도달 가능 입력에 대해 불변식을 증명한다.
// 근거: 속성/ref 반환은 복호화 인가가 불요하고 ACL을 조회하지 않으며, 시크릿 반환만 게이트된다.

/// 조회가 무엇을 돌려받을지. .data 케이스가 없어 시크릿 반환 경로가 타입 상 부재하다.
internal enum AttributeReturn: CaseIterable {
    case reference, attributes, referenceAndAttributes
}

internal enum AttributeQuery {
    /// 순수 빌더 — 실행 없이 dict를 반환한다(테스트가 직접 검사). 호출자는 dict를 넘기지 않고
    /// kSecReturnData를 옵션으로 보지도 못한다.
    static func build(service: String,
                      account: String,
                      searchList: [SecKeychain]?,
                      matchLimit: CFString = kSecMatchLimitOne,
                      returning: AttributeReturn) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecMatchLimit: matchLimit,
        ]
        if let searchList {
            query[kSecMatchSearchList] = searchList as CFArray
        }
        switch returning {
        case .reference:
            query[kSecReturnRef] = kCFBooleanTrue
        case .attributes:
            query[kSecReturnAttributes] = kCFBooleanTrue
        case .referenceAndAttributes:
            query[kSecReturnRef] = kCFBooleanTrue
            query[kSecReturnAttributes] = kCFBooleanTrue
        }
        return query
    }

    /// user interaction을 끈 채 SecItemCopyMatching을 실행한다. 항목 부재는 nil, 그 외 실패는
    /// .nativeFailure로 라우팅한다.
    static func copyMatching(service: String,
                             account: String,
                             searchList: [SecKeychain]?,
                             matchLimit: CFString = kSecMatchLimitOne,
                             returning: AttributeReturn,
                             op: KeychainOp) throws(KeychainError) -> CFTypeRef? {
        let query = build(service: service, account: account, searchList: searchList,
                          matchLimit: matchLimit, returning: returning)
        var result: CFTypeRef?
        let status = LegacyKeychainAPI.withUserInteractionDisabled {
            SecItemCopyMatching(query as CFDictionary, &result)
        }
        switch status {
        case errSecSuccess:
            return result
        case errSecItemNotFound:
            return nil
        default:
            throw .nativeFailure(op: op, status: status)
        }
    }
}
