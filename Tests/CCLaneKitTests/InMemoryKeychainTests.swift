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

    // 분류기의 골든 벡터. 실 `security` 왕복에 대한 고정은 픽스처 스위트가 담당한다.
    @Test func wireFormClassifierGoldenVectors() {
        #expect(SecurityCLIKeychain.wireForm(for: Data("{}".utf8)) == .raw)
        #expect(SecurityCLIKeychain.wireForm(for: Data([0x00, 0xff])) == .hex)
    }

    // 더블도 프로덕션과 같은 왕복 가드를 걸어, 퇴화 blob이 저장값을 파괴하지 못하게 한다.
    @Test func degenerateBlobRejectedWithoutDestroyingStoredValue() async throws {
        let original = Data("{\"v\":1}".utf8)
        let kc = InMemoryKeychain(seed: [slot: original])
        await #expect(throws: KeychainError.blobRejected(slot: slot)) {
            try await kc.write(Data(), to: slot)
        }
        await #expect(throws: KeychainError.blobRejected(slot: slot)) {
            try await kc.write(Data("deadbeef".utf8), to: slot)
        }
        #expect(try await kc.read(slot) == original)
    }

    // 더블도 같은 순서다 — 시드 안 된 슬롯에 퇴화 blob이면 entryMissing이 아니라 blobRejected.
    // 프로덕션·더블의 가드 순서 동형성이 사람 눈이 아니라 단언으로 고정되는 지점.
    @Test func degenerateBlobRejectedBeforeMissingSlotCheck() async throws {
        let absent = KeychainSlot(service: "svc-absent", account: "lane1")
        let kc = InMemoryKeychain()
        await #expect(throws: KeychainError.blobRejected(slot: absent)) {
            try await kc.write(Data(), to: absent)
        }
        #expect(await kc.spawnCount == 0)
    }

    // 관측 계약 고정 — 성공 write는 store + read-back 두 번 spawn한 것으로 센다.
    @Test func successfulWriteCountsTwoSpawns() async throws {
        let kc = InMemoryKeychain(seed: [slot: Data("{}".utf8)])
        try await kc.write(Data("{\"v\":2}".utf8), to: slot)
        #expect(await kc.spawnCount == 2)
    }

    // write의 자체 잠금 점검은 통과하고 내부 read-back에서 잠기는 시나리오 —
    // 스토어는 이미 커밋된 채 keychainLocked가 도착한다(택소노미의 '구분 불가' 갈래).
    @Test func writeLockedAtReadBackLeavesStoreCommitted() async throws {
        let updated = Data("{\"v\":2}".utf8)
        let kc = InMemoryKeychain(seed: [slot: Data("{}".utf8)], lockScript: [false, true])
        await #expect(throws: KeychainError.keychainLocked(keychain: KeychainRef(path: "/inmemory/login.keychain-db"))) {
            try await kc.write(updated, to: slot)
        }
        #expect(await kc.spawnCount == 1)
        #expect(try await kc.read(slot) == updated)
    }

    // MARK: - createItem

    private let vaultSlot = KeychainSlot(service: "Claude Code-credentials-acct-work", account: "lane1")

    // 없는 vault 항목을 만들고, 만든 값을 그대로 읽는다.
    @Test func createItemCreatesAbsentVaultSlot() async throws {
        let kc = InMemoryKeychain()
        try await kc.createItem(Data("{}".utf8), at: vaultSlot)
        #expect(try await kc.read(vaultSlot) == Data("{}".utf8))
    }

    // 있는 항목은 덮어쓰지 않고 중복 종료 코드로 실패하며, 기존 값이 남는다.
    @Test func createItemOnPresentSlotFailsAndKeepsValue() async throws {
        let original = Data("{\"v\":1}".utf8)
        let kc = InMemoryKeychain(seed: [vaultSlot: original])
        do {
            try await kc.createItem(Data("{}".utf8), at: vaultSlot)
            Issue.record("securityCommandFailed 기대")
        } catch {
            guard case .securityCommandFailed(let op, let code, _) = error else {
                Issue.record("securityCommandFailed 기대, 실제 \(error)"); return
            }
            #expect(op == .write)
            #expect(code == SecurityCLIKeychain.itemDuplicateExit)
        }
        #expect(try await kc.read(vaultSlot) == original)
    }

    // vault 값역 밖의 라이브 슬롯은 거부되고 저장소는 그대로다.
    @Test func createItemRejectsNonVaultLiveSlot() async throws {
        let kc = InMemoryKeychain()
        await #expect(throws: KeychainError.serviceNameRejected(service: slot.service)) {
            try await kc.createItem(Data("{}".utf8), at: slot)
        }
        #expect(try await kc.entryExists(slot) == false)
        #expect(await kc.spawnCount == 0)
    }
}
