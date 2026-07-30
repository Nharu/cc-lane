import Foundation
import Security

// 모든 deprecated SecKeychain* 네이티브 호출을 이 한 파일로 격리한다(감사 가능).
// 파일 기반 keychain의 잠금 상태에는 비-deprecated 대체가 없다 — 모던 대체는
// claude가 읽지 않는 데이터 보호 keychain을 타깃해 금지되어 있다.
// 동결 매니페스트에 -warnings-as-errors가 없어 deprecated 경고만으로 빌드는 green이다.

internal enum LegacyKeychainAPI {
    /// keychainPath에서 SecKeychain 참조를 유도한다 — 조회 스코프·상태점검·holder 대조의 앵커.
    static func open(path: String) throws(KeychainError) -> SecKeychain {
        var keychain: SecKeychain?
        let status = SecKeychainOpen(path, &keychain)
        guard status == errSecSuccess, let keychain else {
            throw .nativeFailure(op: .locate, status: status)
        }
        return keychain
    }

    /// keychain의 잠금 상태를 프롬프트 없이 사전점검한다(SecurityAgent 다이얼로그 없음).
    static func isUnlocked(_ keychain: SecKeychain) throws(KeychainError) -> Bool {
        var rawStatus: SecKeychainStatus = 0
        let status = SecKeychainGetStatus(keychain, &rawStatus)
        guard status == errSecSuccess else {
            throw .nativeFailure(op: .probeLock, status: status)
        }
        return (rawStatus & SecKeychainStatus(kSecUnlockStateStatus)) != 0
    }

    /// 항목 ref가 실제로 담긴 keychain을 발견한다(기본 keychain 복사가 아님).
    /// deprecated SecKeychainItem 타입 참조를 이 파일 안에 가두려 CFTypeRef를 받는다.
    static func containingKeychain(ofItemRef ref: CFTypeRef) throws(KeychainError) -> SecKeychain {
        // 호출자는 항상 generic password 항목 ref를 넘기지만, 강제 캐스트로 신뢰하지 않고
        // 런타임 타입을 확인해 fail-closed로 거른다(모듈 전반의 실패 처리 방식과 동일).
        guard CFGetTypeID(ref) == SecKeychainItemGetTypeID() else {
            throw .nativeFailure(op: .locate, status: errSecInvalidItemRef)
        }
        let item = ref as! SecKeychainItem
        var keychain: SecKeychain?
        let status = SecKeychainItemCopyKeychain(item, &keychain)
        guard status == errSecSuccess, let keychain else {
            throw .nativeFailure(op: .locate, status: status)
        }
        return keychain
    }

    /// user interaction을 끈 채 body를 실행하고 끝나면 복원한다.
    /// 잠긴/외부 keychain 조회가 GUI 프롬프트를 띄우는 것을 막는다.
    static func withUserInteractionDisabled<T>(_ body: () -> T) -> T {
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        return body()
    }
}
