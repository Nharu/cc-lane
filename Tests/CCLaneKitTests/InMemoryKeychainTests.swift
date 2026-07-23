import Testing
import Foundation
@testable import CCLaneKit

// 순수·결정적·spawn 0 더블로 KeychainStore 계약을 검증한다.
@Suite struct InMemoryKeychainTests {
    private let slot = KeychainSlot(service: "Claude Code-credentials-x", account: "lane1")

    @Test func readRoundTripsJSON() async throws {
        let payload = Data("{\"token\":\"abc\"}".utf8)
        let kc = InMemoryKeychain(seed: [slot: payload])
        #expect(try await kc.read(slot) == payload)
    }

    @Test func readRoundTripsBinary() async throws {
        let payload = Data([0x00, 0x7b, 0xff, 0x10])
        let kc = InMemoryKeychain(seed: [slot: payload])
        #expect(try await kc.read(slot) == payload)
    }

    @Test func readMissingThrowsEntryMissing() async {
        let kc = InMemoryKeychain()
        await #expect(throws: KeychainError.entryMissing(slot: slot)) {
            _ = try await kc.read(slot)
        }
    }

    // 없는 슬롯을 write하면 생성하지 않고 entryMissing으로 중단한다.
    @Test func writeDoesNotCreateMissingSlot() async throws {
        let kc = InMemoryKeychain()
        await #expect(throws: KeychainError.entryMissing(slot: slot)) {
            try await kc.write(Data("{}".utf8), to: slot)
        }
        #expect(try await kc.entryExists(slot) == false)
    }

    @Test func writeCleanRoundTrips() async throws {
        let kc = InMemoryKeychain(seed: [slot: Data("{}".utf8)])
        let updated = Data("{\"v\":2}".utf8)
        try await kc.write(updated, to: slot)
        #expect(try await kc.read(slot) == updated)
    }

    // 무장된 cliff가 라인을 절단해 read-back-verify가 손상을 잡는다.
    @Test func writeTruncationThrowsVerifyMismatch() async {
        let big = Data(repeating: 0xAB, count: 3297)
        let kc = InMemoryKeychain(seed: [slot: Data("{}".utf8)], stdinCliff: 4096)
        await #expect(throws: KeychainError.writeVerifyMismatch(slot: slot)) {
            try await kc.write(big, to: slot)
        }
    }

    @Test func lockedReadRoutesToLockedWithNoSpawn() async {
        let kc = InMemoryKeychain(seed: [slot: Data("{}".utf8)], lockScript: [true])
        await #expect(throws: KeychainError.self) { _ = try await kc.read(slot) }
        #expect(await kc.spawnCount == 0)
    }

    @Test func lockedWriteRoutesToLockedWithNoSpawn() async {
        let kc = InMemoryKeychain(seed: [slot: Data("{}".utf8)], lockScript: [true])
        await #expect(throws: KeychainError.self) { try await kc.write(Data("{}".utf8), to: slot) }
        #expect(await kc.spawnCount == 0)
    }

    @Test func invalidServiceRejectedBeforeIO() async {
        let bad = KeychainSlot(service: "bad/name", account: "lane1")
        let kc = InMemoryKeychain()
        await #expect(throws: KeychainError.serviceNameRejected(service: "bad/name")) {
            try await kc.write(Data("{}".utf8), to: bad)
        }
    }

    @Test func containingKeychainIsInjectedNotDefault() async throws {
        let kc = InMemoryKeychain(seed: [slot: Data("{}".utf8)], keychainPath: "/fixture/login.keychain-db")
        #expect(try await kc.containingKeychain(slot) == KeychainRef(path: "/fixture/login.keychain-db"))
    }

    @Test func probeLockStatusReflectsScript() async throws {
        let locked = InMemoryKeychain(seed: [slot: Data("{}".utf8)], lockScript: [true])
        #expect(try await locked.probeLockStatus(slot) == .locked)
        let unlocked = InMemoryKeychain(seed: [slot: Data("{}".utf8)])
        #expect(try await unlocked.probeLockStatus(slot) == .unlocked)
    }

    @Test func wireFormClassifierMatchesObservation() {
        #expect(InMemoryKeychain.wireForm(for: Data("{}".utf8)) == .raw)
        #expect(InMemoryKeychain.wireForm(for: Data([0x00, 0xff])) == .hex)
    }
}
