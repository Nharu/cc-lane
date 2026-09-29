import Foundation
import Security

// 자격 읽기 전에 항목의 ACL 만 프로세스 안에서 읽어, 대화 상자를 띄울 읽기를 하지 않게 한다.
// 비밀 바이트는 받지 않는다. 네이티브 호출은 keychain 격리 파일의 멤버를 거친다.

enum LoginAccessVerdict: Sendable, Equatable {
    case readable
    case wouldPrompt(LoginAccessBlock)
    case unknown(OSStatus)
    /// 항목 참조 조회가 부재를 냈다. 판정은 L1 부재 갈래로 다시 들어간다.
    case entryMissing
}

enum LoginAccessBlock: Sendable, Equatable {
    case decryptUntrusted, partitionExcludesAppleTool
}

protocol LoginCredentialAccessChecking: Sendable {
    func check(_ slot: KeychainSlot) -> LoginAccessVerdict
}

struct LoginKeychainAccessCheck: LoginCredentialAccessChecking {
    static let trustedReader = "/usr/bin/security"
    static let appleToolPartition = "apple-tool:"

    private let keychainPath: String

    init(keychainPath: String) {
        self.keychainPath = keychainPath
    }

    func check(_ slot: KeychainSlot) -> LoginAccessVerdict {
        do {
            let keychain = try LegacyKeychainAPI.open(path: keychainPath)
            guard let ref = try AttributeQuery.copyMatching(service: slot.service, account: slot.account,
                                                            searchList: [keychain], returning: .reference,
                                                            op: .locate) else {
                return .entryMissing
            }
            let access = try LegacyKeychainAPI.decryptAccess(ofItemRef: ref)
            return Self.classify(decryptApplications: access.applications, partitions: access.partitions)
        } catch {
            switch error {
            case .nativeFailure(_, let status):
                return .unknown(status)
            default:
                return .unknown(errSecInternalComponent)
            }
        }
    }

    /// decrypt 신뢰 앱이 모든 앱(`nil`)이거나 security 명령을 담고, 파티션 목록이 없거나 apple-tool 을
    /// 담으면 읽을 수 있다. 둘 다 어긋나면 decrypt 쪽을 먼저 보고한다.
    static func classify(decryptApplications: [String]?, partitions: Data?) -> LoginAccessVerdict {
        if let decryptApplications, !decryptApplications.contains(trustedReader) {
            return .wouldPrompt(.decryptUntrusted)
        }
        if let partitions, !mentionsAppleTool(partitions) {
            return .wouldPrompt(.partitionExcludesAppleTool)
        }
        return .readable
    }

    /// 파티션 항목의 설명은 파티션 목록 plist 를 16진으로 적은 문자열로 온다. 16진이면 풀어서, 아니면
    /// 그대로 찾는다.
    private static func mentionsAppleTool(_ partitions: Data) -> Bool {
        let needle = Data(appleToolPartition.utf8)
        if partitions.range(of: needle) != nil { return true }
        guard let decoded = decodeHex(partitions) else { return false }
        return decoded.range(of: needle) != nil
    }

    private static func decodeHex(_ text: Data) -> Data? {
        let digits = text.filter { !($0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09) }
        guard !digits.isEmpty, digits.count % 2 == 0 else { return nil }
        var bytes = Data(capacity: digits.count / 2)
        var high: UInt8?
        for byte in digits {
            guard let nibble = hexValue(byte) else { return nil }
            if let pending = high {
                bytes.append(pending << 4 | nibble)
                high = nil
            } else {
                high = nibble
            }
        }
        return bytes
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
}
