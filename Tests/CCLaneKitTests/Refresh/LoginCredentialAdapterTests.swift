import Foundation
import Testing
@testable import CCLaneKit

@Suite struct LoginCredentialAdapterTests {
    private static let slot = LoginFixtures.slot("adapter")
    private static let blob = LoginFixtures.liveBlob(access: "adapter-access", refresh: "adapter-refresh", expiresAt: 9)

    enum Mapped: Equatable, Sendable {
        case blob, entryMissing, failed(ReadFailure)
    }

    private func mapped(_ read: LoginCredentialRead) -> Mapped {
        switch read {
        case .blob: return .blob
        case .entryMissing: return .entryMissing
        case .failed(let failure): return .failed(failure)
        }
    }

    /// 모든 `KeychainError` 경우와 그 기대 결과. 시험 쪽도 전수 switch 로 적어 새 경우가 생기면 멈춘다.
    private static func expected(for error: KeychainError) -> Mapped {
        switch error {
        case .entryMissing: return .entryMissing
        case .keychainLocked: return .failed(.locked)
        case .timedOut: return .failed(.timedOut)
        case .securityCommandFailed(_, let exitCode, _):
            return exitCode == 36 ? .failed(.interactionNotAllowed) : .failed(.commandFailed(exitCode: exitCode))
        case .nativeFailure(_, let status): return .failed(.nativeFailure(status))
        case .emptyReadResult: return .failed(.emptyResult)
        case .writeVerifyMismatch, .serviceNameRejected, .blobRejected: return .failed(.commandFailed(exitCode: -1))
        }
    }

    static let everyError: [KeychainError] = [
        .entryMissing(slot: slot),
        .keychainLocked(keychain: KeychainRef(path: "/nonexistent/lh-fixture/kc")),
        .timedOut(op: .read, budget: .seconds(5)),
        .writeVerifyMismatch(slot: slot),
        .serviceNameRejected(service: "x"),
        .blobRejected(slot: slot),
        .emptyReadResult(op: .read),
        .securityCommandFailed(op: .read, exitCode: 36, stderr: "adapter stderr"),
        .securityCommandFailed(op: .read, exitCode: 44, stderr: "adapter stderr"),
        .nativeFailure(op: .locate, status: -25293),
    ]

    @Test(arguments: everyError)
    func everyKeychainErrorMapsToItsClosedResult(error: KeychainError) async {
        let store = LoginTrapKeychain(seed: [Self.slot: Self.blob], readErrors: [Self.slot.service: error])
        let access = LoginScriptedAccess()
        let reader = LoginKeychainReader(store: store, access: access)
        #expect(mapped(await reader.read(Self.slot)) == Self.expected(for: error))
        #expect(access.checkCount == 1)
        #expect(await store.readCount == 1)
        #expect(await store.trapCount == 0)
    }

    @Test func exitThirtySixIsNotLocked() {
        let exit36 = LoginKeychainReader.outcome(of: .securityCommandFailed(op: .read, exitCode: 36, stderr: ""))
        let locked = LoginKeychainReader.outcome(of: .keychainLocked(keychain: KeychainRef(path: "/nonexistent/lh-fixture/kc")))
        #expect(mapped(exit36) == .failed(.interactionNotAllowed))
        #expect(mapped(locked) == .failed(.locked))
        #expect(mapped(exit36) != mapped(locked))
    }

    @Test func readableSlotSpawnsOncePerRead() async {
        let store = LoginTrapKeychain(seed: [Self.slot: Self.blob])
        let access = LoginScriptedAccess()
        let reader = LoginKeychainReader(store: store, access: access)
        #expect(mapped(await reader.read(Self.slot)) == .blob)
        #expect(mapped(await reader.read(Self.slot)) == .blob)
        #expect(await store.spawnCount == 2)
        #expect(await store.readCount == 2)
        #expect(access.checkCount == 2)
        #expect(await store.trapCount == 0)
    }

    @Test(arguments: [
        (LoginAccessVerdict.wouldPrompt(.decryptUntrusted), Mapped.failed(.untrustedAccess)),
        (LoginAccessVerdict.wouldPrompt(.partitionExcludesAppleTool), Mapped.failed(.untrustedAccess)),
        (LoginAccessVerdict.unknown(-25293), Mapped.failed(.nativeFailure(-25293))),
        (LoginAccessVerdict.entryMissing, Mapped.entryMissing),
    ])
    func blockedPrecheckNeverSpawns(verdict: LoginAccessVerdict, expected: Mapped) async {
        let store = LoginTrapKeychain(seed: [Self.slot: Self.blob])
        let access = LoginScriptedAccess([Self.slot.service: verdict])
        let reader = LoginKeychainReader(store: store, access: access)
        #expect(mapped(await reader.read(Self.slot)) == expected)
        #expect(await store.readCount == 0)
        #expect(await store.spawnCount == 0)
        #expect(access.checkCount == 1)
    }

    @Test func precheckAbsenceMatchesReadAbsence() async {
        let store = LoginTrapKeychain()
        let viaPrecheck = await LoginKeychainReader(store: store, access: LoginScriptedAccess([Self.slot.service: .entryMissing]))
            .read(Self.slot)
        let viaRead = await LoginKeychainReader(store: store, access: LoginScriptedAccess()).read(Self.slot)
        #expect(mapped(viaPrecheck) == mapped(viaRead))
        #expect(mapped(viaRead) == .entryMissing)
    }

    @Test func existsAsksAttributesOnlyAndFoldsErrors() async {
        let other = LoginFixtures.slot("adapter-other")
        let store = LoginTrapKeychain(seed: [Self.slot: Self.blob],
                                      existsErrors: [other.service: .nativeFailure(op: .locate, status: -1)])
        let access = LoginScriptedAccess()
        let reader = LoginKeychainReader(store: store, access: access)
        #expect(await reader.exists(Self.slot) == .present)
        #expect(await reader.exists(LoginFixtures.slot("adapter-missing")) == .absent)
        #expect(await reader.exists(other) == .failed)
        #expect(await store.entryExistsCount == 3)
        #expect(await store.spawnCount == 0)
        #expect(access.checkCount == 0)
        #expect(await store.trapCount == 0)
    }
}
