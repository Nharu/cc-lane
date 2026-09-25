import Testing
import Foundation
@testable import CCLaneKit

/// 모든 호출을 세는 keychain 페이크. 시크릿을 움직이는 `read`·`write` 는 불리면 안 된다.
private actor CountingKeychain: KeychainStore {
    enum Answer: Sendable { case status(KeychainLockStatus), error(KeychainError) }

    private let answers: [String: Answer]
    private(set) var reads = 0
    private(set) var writes = 0
    private(set) var existenceChecks = 0
    private(set) var locates = 0
    private(set) var probedServices: [String] = []

    init(answers: [String: Answer]) { self.answers = answers }

    func read(_ slot: KeychainSlot) async throws(KeychainError) -> Data {
        reads += 1
        return Data("{}".utf8)
    }

    func write(_ blob: Data, to slot: KeychainSlot) async throws(KeychainError) {
        writes += 1
    }

    func entryExists(_ slot: KeychainSlot) async throws(KeychainError) -> Bool {
        existenceChecks += 1
        return true
    }

    func probeLockStatus(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainLockStatus {
        probedServices.append(slot.service)
        switch answers[slot.service] ?? .error(.entryMissing(slot: slot)) {
        case .status(let status): return status
        case .error(let error): throw error
        }
    }

    func containingKeychain(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainRef {
        locates += 1
        return KeychainRef(path: "/fixture/login.keychain-db")
    }
}

// 틱 경로의 자격증명 무접촉 — 잠금 탐침만 부르고 시크릿을 움직이는 연산은 한 번도 부르지 않는다.
@Suite struct TickWorkTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func service(_ slug: String) -> String {
        KeychainStores.accountSlot(slug: slug, account: "fixture")!.service
    }

    private func work(_ keychain: CountingKeychain, usagePath: URL? = nil) -> TickWork {
        TickWork(reader: UsageSnapshotReader(path: usagePath), keychain: keychain, keychainAccount: "fixture")
    }

    @Test func tickTouchesNoCredentialBytes() async {
        let keychain = CountingKeychain(answers: [Self.service("b"): .status(.unlocked)])
        let result = await work(keychain).run(knownSlugs: ["a", "b", "c"], now: Self.now)
        #expect(result.keychain == .unlocked)
        #expect(await keychain.reads == 0)
        #expect(await keychain.writes == 0)
        #expect(await keychain.existenceChecks == 0)
        #expect(await keychain.locates == 0)
        #expect(await keychain.probedServices == [Self.service("a"), Self.service("b")])
    }

    /// 탐침 대상은 vault 의 계정 파킹 슬롯이며, 라이브 레인 슬롯이 아니다.
    @Test func probedSlotsAreVaultManagedAccountSlots() async {
        let keychain = CountingKeychain(answers: [:])
        _ = await work(keychain).run(knownSlugs: ["a"], now: Self.now)
        let probed = await keychain.probedServices
        #expect(!probed.isEmpty)
        #expect(probed.allSatisfy { VaultSlotNaming.isVaultManaged(service: $0) })
    }

    @Test func lockedKeychainIsReported() async {
        let keychain = CountingKeychain(answers: [Self.service("a"): .status(.locked)])
        #expect(await work(keychain).probe(slugs: ["a"]) == .locked)
    }

    @Test func noParkedSlotIsNotReportedAsUnlocked() async {
        #expect(await work(CountingKeychain(answers: [:])).probe(slugs: ["a", "b"]) == .noSlot)
    }

    /// 탐침 실패는 잠기지 않았다는 뜻이 아니다.
    @Test func probeFailureIsUnknownNotUnlocked() async {
        let keychain = CountingKeychain(answers: [
            Self.service("a"): .error(.nativeFailure(op: .probeLock, status: -25_300)),
        ])
        #expect(await work(keychain).probe(slugs: ["a", "b"]) == .unknown)
    }

    /// 서비스명 가드를 통과하지 못하는 slug 는 슬롯이 없으므로 탐침하지 않는다.
    @Test func invalidSlugIsSkipped() async {
        let keychain = CountingKeychain(answers: [:])
        #expect(await work(keychain).probe(slugs: ["bad_slug", "../x"]) == .noSlot)
        #expect(await keychain.probedServices.isEmpty)
    }

    /// 사용량 파일의 계정도 탐침 대상에 합쳐진다.
    @Test func usageAccountsJoinTheProbeSet() async throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("usage.json")
        let root: [String: Any] = [
            "schema": UsageSnapshotReader.schema,
            "written_at_epoch": Self.now.timeIntervalSince1970,
            "publish_interval_s": 60,
            "accounts": [["id": "u"]],
        ]
        try JSONSerialization.data(withJSONObject: root).write(to: path)
        let keychain = CountingKeychain(answers: [:])
        let result = await work(keychain, usagePath: path).run(knownSlugs: [], now: Self.now)
        #expect(result.usage.accountIDs == ["u"])
        #expect(await keychain.probedServices == [Self.service("u")])
    }
}
