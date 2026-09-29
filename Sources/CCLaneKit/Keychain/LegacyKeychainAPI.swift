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

    /// 항목 ref의 ACL에서 decrypt 권한 항목의 신뢰 앱 경로(nil = 모든 앱)와 파티션 권한 항목의
    /// 설명 바이트만 읽는다. 시크릿은 받지 않는다. 신뢰되지 않은 조회가 대화 상자 대신 오류로
    /// 끝나도록 모든 네이티브 호출을 user interaction을 끈 채 돌린다.
    static func decryptAccess(ofItemRef ref: CFTypeRef) throws(KeychainError) -> (applications: [String]?, partitions: Data?) {
        guard CFGetTypeID(ref) == SecKeychainItemGetTypeID() else {
            throw .nativeFailure(op: .locate, status: errSecInvalidItemRef)
        }
        let item = ref as! SecKeychainItem
        // 클로저는 던지지 않으므로 상태 코드를 값으로 들고 나와 밖에서 던진다.
        let outcome: (status: OSStatus, applications: [String]?, partitions: Data?) = withUserInteractionDisabled {
            var access: SecAccess?
            let accessStatus = SecKeychainItemCopyAccess(item, &access)
            guard accessStatus == errSecSuccess, let access else {
                return (accessStatus == errSecSuccess ? errSecInternalComponent : accessStatus, nil, nil)
            }
            var list: CFArray?
            let listStatus = SecAccessCopyACLList(access, &list)
            guard listStatus == errSecSuccess, let entries = list as? [SecACL] else {
                return (listStatus == errSecSuccess ? errSecInternalComponent : listStatus, nil, nil)
            }
            var anyApplication = false
            var paths: [String] = []
            var partitions: Data?
            for entry in entries {
                let authorizations = (SecACLCopyAuthorizations(entry) as? [String]) ?? []
                let decrypt = authorizations.contains(kSecACLAuthorizationDecrypt as String)
                let partition = authorizations.contains(kSecACLAuthorizationPartitionID as String)
                guard decrypt || partition else { continue }
                var applications: CFArray?
                var description: CFString?
                var selector = SecKeychainPromptSelector()
                let contentsStatus = SecACLCopyContents(entry, &applications, &description, &selector)
                guard contentsStatus == errSecSuccess else { return (contentsStatus, nil, nil) }
                if decrypt {
                    // 신뢰 앱 목록이 없으면 모든 앱이 decrypt 할 수 있다는 뜻이다.
                    guard let trusted = applications as? [SecTrustedApplication] else {
                        anyApplication = true
                        continue
                    }
                    for application in trusted {
                        var data: CFData?
                        let dataStatus = SecTrustedApplicationCopyData(application, &data)
                        guard dataStatus == errSecSuccess, let bytes = data as Data? else {
                            return (dataStatus == errSecSuccess ? errSecInternalComponent : dataStatus, nil, nil)
                        }
                        paths.append(String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self))
                    }
                }
                if partition, partitions == nil {
                    partitions = Data(((description as String?) ?? "").utf8)
                }
            }
            return (errSecSuccess, anyApplication ? nil : paths, partitions)
        }
        guard outcome.status == errSecSuccess else {
            throw .nativeFailure(op: .locate, status: outcome.status)
        }
        return (outcome.applications, outcome.partitions)
    }

    /// 사용자 기본 keychain의 파일 경로를 푼다. 경로 없이 쓰는 CC의 자격 항목이 이 keychain에 있다.
    static func defaultKeychainPath() throws(KeychainError) -> String {
        let outcome: (status: OSStatus, path: String?) = withUserInteractionDisabled {
            var keychain: SecKeychain?
            let copyStatus = SecKeychainCopyDefault(&keychain)
            guard copyStatus == errSecSuccess, let keychain else {
                return (copyStatus == errSecSuccess ? errSecNoDefaultKeychain : copyStatus, nil)
            }
            var length = UInt32(PATH_MAX)
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let pathStatus = SecKeychainGetPath(keychain, &length, &buffer)
            guard pathStatus == errSecSuccess else { return (pathStatus, nil) }
            let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return path.isEmpty ? (errSecNoDefaultKeychain, nil) : (errSecSuccess, path)
        }
        guard outcome.status == errSecSuccess, let path = outcome.path else {
            throw .nativeFailure(op: .locate, status: outcome.status == errSecSuccess ? errSecNoDefaultKeychain : outcome.status)
        }
        return path
    }

    /// user interaction을 끈 채 body를 실행하고 끝나면 복원한다.
    /// 잠긴/외부 keychain 조회가 GUI 프롬프트를 띄우는 것을 막는다.
    static func withUserInteractionDisabled<T>(_ body: () -> T) -> T {
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        return body()
    }
}
