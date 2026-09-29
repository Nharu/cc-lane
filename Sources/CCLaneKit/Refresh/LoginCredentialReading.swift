import Foundation

// 판정기가 keychain 에 묻는 두 가지 — 슬롯이 있는가, 블롭이 무엇인가 — 만 담은 좁은 표면과
// 트리의 keychain 저장소 위에 선 어댑터. 쓰기·잠금 탐침·holder 조회에는 닿지 않는다.

enum LoginSlotPresence: Sendable, Equatable {
    case present, absent, failed
}

enum LoginCredentialRead: Sendable {
    case blob(Data)
    /// ACL 사전 검사나 읽기가 항목 부재를 냈다. 판정은 L1 부재 갈래로 다시 들어간다.
    case entryMissing
    case failed(ReadFailure)
}

protocol LoginCredentialReading: Sendable {
    func exists(_ slot: KeychainSlot) async -> LoginSlotPresence
    func read(_ slot: KeychainSlot) async -> LoginCredentialRead
}

struct LoginKeychainReader: LoginCredentialReading {
    private let store: any KeychainStore
    private let access: any LoginCredentialAccessChecking

    init(store: any KeychainStore, access: any LoginCredentialAccessChecking) {
        self.store = store
        self.access = access
    }

    func exists(_ slot: KeychainSlot) async -> LoginSlotPresence {
        do {
            return try await store.entryExists(slot) ? .present : .absent
        } catch {
            return .failed
        }
    }

    /// ACL 을 먼저 한 번 묻고, 대화 상자 없이 읽을 수 있을 때만 security 를 띄운다.
    func read(_ slot: KeychainSlot) async -> LoginCredentialRead {
        switch access.check(slot) {
        case .readable:
            break
        case .wouldPrompt:
            return .failed(.untrustedAccess)
        case .unknown(let status):
            return .failed(.nativeFailure(status))
        case .entryMissing:
            return .entryMissing
        }
        do {
            return .blob(try await store.read(slot))
        } catch {
            return Self.outcome(of: error)
        }
    }

    /// keychain 오류를 판정기의 닫힌 결과로 옮긴다. 새 경우가 생기면 컴파일이 멈추도록 포괄 갈래를 두지 않는다.
    static func outcome(of error: KeychainError) -> LoginCredentialRead {
        switch error {
        case .entryMissing:
            return .entryMissing
        case .keychainLocked:
            return .failed(.locked)
        case .timedOut:
            return .failed(.timedOut)
        case .securityCommandFailed(_, let exitCode, _) where exitCode == 36:
            return .failed(.interactionNotAllowed)
        case .securityCommandFailed(_, let exitCode, _):
            return .failed(.commandFailed(exitCode: exitCode))
        case .nativeFailure(_, let status):
            return .failed(.nativeFailure(status))
        case .emptyReadResult:
            return .failed(.emptyResult)
        case .writeVerifyMismatch, .serviceNameRejected, .blobRejected:
            return .failed(.commandFailed(exitCode: -1))
        }
    }
}
