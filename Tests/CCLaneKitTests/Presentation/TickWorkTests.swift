import Testing
import Foundation
@testable import CCLaneKit

/// 탐침한 슬롯을 기록하는 잠금 탐침 페이크.
private actor RecordingLockProbe: KeychainLockProbe {
    enum Answer: Sendable { case status(KeychainLockStatus), error(KeychainError) }

    private let answers: [String: Answer]
    private(set) var probedServices: [String] = []

    init(answers: [String: Answer]) { self.answers = answers }

    func probeLockStatus(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainLockStatus {
        probedServices.append(slot.service)
        switch answers[slot.service] ?? .error(.entryMissing(slot: slot)) {
        case .status(let status): return status
        case .error(let error): throw error
        }
    }
}

// 틱 경로의 자격증명 무접촉 — 틱이 받는 keychain 은 잠금 탐침 타입이라 시크릿을 움직이는 연산은
// 컴파일되지 않는다. 여기서는 탐침이 어느 슬롯을 어떤 순서로 묻는지를 고정한다.
@Suite struct TickWorkTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func service(_ slug: String) -> String {
        KeychainStores.accountSlot(slug: slug, account: "fixture")!.service
    }

    private func work(_ keychain: RecordingLockProbe, usagePath: URL? = nil, resetPassFile: URL? = nil,
                      ccCmdsStateDirectory: URL? = nil) -> TickWork {
        TickWork(reader: UsageSnapshotReader(path: usagePath), keychain: keychain, keychainAccount: "fixture",
                 resetPassFile: resetPassFile, ccCmdsStateDirectory: ccCmdsStateDirectory)
    }

    /// 틱은 cc-cmds 상태 디렉터리를 보아 판정을 싣는다. 없는 경로는 없음, 있는 디렉터리와 풀지 못한 경로는 있음이고,
    /// 사용량과 리셋권 판독은 판정과 무관하게 같다.
    @Test func ccCmdsPresenceRidesTheTick() async throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let usagePath = dir.appendingPathComponent("usage.json")
        let root: [String: Any] = [
            "schema": UsageSnapshotReader.schema,
            "written_at_epoch": Self.now.timeIntervalSince1970,
            "publish_interval_s": 60,
            "accounts": [["id": "u"]],
        ]
        try JSONSerialization.data(withJSONObject: root).write(to: usagePath)
        let file = dir.appendingPathComponent(ResetPassRecord.fileName)
        try ResetPassStore(file: file).add(account: "u", kind: .sevenDay, expiresAtEpoch: 1_800_100_000, note: nil,
                                           now: 1_800_000_000)
        let missing = dir.appendingPathComponent("state/cc-cmds", isDirectory: true)
        let existing = dir.appendingPathComponent("present/cc-cmds", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let keychain = RecordingLockProbe(answers: [:])

        func tick(_ directory: URL?) async -> TickResult {
            await work(keychain, usagePath: usagePath, resetPassFile: file, ccCmdsStateDirectory: directory)
                .run(knownSlugs: [], now: Self.now)
        }
        let absent = await tick(missing)
        let present = await tick(existing)
        let unresolved = await tick(nil)
        #expect(absent.ccCmds == .absent)
        #expect(present.ccCmds == .present)
        #expect(unresolved.ccCmds == .present)
        for result in [present, unresolved] {
            #expect(result.usage == absent.usage)
            #expect(result.resetPasses == absent.resetPasses)
        }
        guard case .present(let record)? = absent.resetPasses else {
            Issue.record("기록이 실리지 않았다"); return
        }
        #expect(record.passes.map(\.account) == ["u"])
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    /// 인벤토리 환경을 받은 틱은 두 임대 표를 세어 점유를 싣는다. cc-cmds 가 없는 상태 루트에서도 실행 임대만으로 세고,
    /// cc-cmds 상태 디렉터리를 만들지 않는다. 인벤토리 환경을 받지 않은 틱은 점유가 `nil` 이다.
    @Test func occupancyRidesTheTick() async throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateRoot = dir.appendingPathComponent("state", isDirectory: true)
        let inventory = try InventoryEnvironment.resolve(home: dir.path, xdgConfigHome: nil,
                                                         xdgStateHome: stateRoot.path)
        let pid = getpid()
        let start = try #require(SystemProcessProbe().startEpochSecond(of: pid))
        let lease = RunnerLease(id: RunnerLease.newID(), account: "work", configDir: inventory.configDirPrefix + "work",
                                holders: [RunnerLease.Holder(pid: pid, startEpoch: start)],
                                acquiredAtEpoch: Int64(Self.now.timeIntervalSince1970), via: .acquire, label: nil)
        let table = RunnerLeaseTable(directory: inventory.runnerLeasesDirectory, probe: SystemProcessProbe(),
                                     bootEpoch: { BootClock.epochSecond() })
        try table.withLock { writer throws(RunnerLeaseTableError) in try writer.write(lease) }
        let keychain = RecordingLockProbe(answers: [:])

        var counted = work(keychain, ccCmdsStateDirectory: inventory.ccCmdsStateDirectory)
        counted.inventory = inventory
        let result = await counted.run(knownSlugs: [], now: Self.now)
        #expect(result.occupancy == ["work": 1])
        #expect(result.ccCmds == .absent)
        #expect(!FileManager.default.fileExists(atPath: inventory.ccCmdsStateDirectory.path))
        #expect(await work(keychain).run(knownSlugs: [], now: Self.now).occupancy == nil)
    }

    /// 틱의 인벤토리 판독은 환경이 없거나 파일을 읽지 못하면 `nil`, 파일이 없으면 빈 목록, 정상 파일이면 그 계정
    /// 목록이다.
    @Test func inventoryAccountsFollowTheInventoryFile() throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inventory = try InventoryEnvironment.resolve(home: dir.path, xdgConfigHome: nil, xdgStateHome: nil)
        #expect(TickWork.inventoryAccounts(nil) == nil)
        #expect(TickWork.inventoryAccounts(inventory) == [])

        try FileManager.default.createDirectory(at: inventory.inventoryDirectory, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: inventory.inventoryFile)
        #expect(TickWork.inventoryAccounts(inventory) == nil)

        try Data(InventoryFixture.document([
            InventoryFixture.account("u1", inventory.configDirPrefix + "u1", unattended: "enabled"),
            InventoryFixture.account("cc", inventory.configDirPrefix + "cc", reserved: true),
        ]).utf8).write(to: inventory.inventoryFile)
        let accounts = try #require(TickWork.inventoryAccounts(inventory))
        #expect(accounts.map(\.id) == ["u1", "cc"])
        #expect(accounts.map(\.unattended) == [.enabled, .disabled])
    }

    /// 인벤토리 계정 목록은 틱마다 읽혀 결과에 실린다. 환경이 없으면 `nil`, 파일이 없으면 빈 목록, 깨진 파일은 `nil` 이다.
    @Test func inventoryAccountsRideTheTick() async throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inventory = try InventoryEnvironment.resolve(home: dir.path, xdgConfigHome: nil,
                                                         xdgStateHome: dir.appendingPathComponent("state").path)
        #expect(TickWork.inventoryAccounts(nil) == nil)
        #expect(TickWork.inventoryAccounts(inventory)?.isEmpty == true)

        try FileManager.default.createDirectory(at: inventory.inventoryDirectory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: inventory.inventoryFile)
        #expect(TickWork.inventoryAccounts(inventory) == nil)

        try Data(InventoryFixture.document([
            InventoryFixture.account("work", inventory.configDirPrefix + "work"),
            InventoryFixture.account("work2", inventory.configDirPrefix + "work2"),
        ]).utf8).write(to: inventory.inventoryFile)
        var counted = work(RecordingLockProbe(answers: [:]))
        counted.inventory = inventory
        let result = await counted.run(knownSlugs: [], now: Self.now)
        #expect(result.inventoryAccounts?.map(\.id) == ["work", "work2"])
        #expect(await work(RecordingLockProbe(answers: [:])).run(knownSlugs: [], now: Self.now)
                    .inventoryAccounts == nil)
    }

    /// 리셋권 기록은 틱마다 읽혀 결과에 실린다. 없음과 판독 실패를 가르고, 경로가 없으면 읽지 않는다.
    @Test func resetPassRecordRidesTheTick() async throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(ResetPassRecord.fileName)
        let keychain = RecordingLockProbe(answers: [:])

        #expect(await work(keychain).run(knownSlugs: [], now: Self.now).resetPasses == nil)
        #expect(await work(keychain, resetPassFile: file).run(knownSlugs: [], now: Self.now).resetPasses == .absent)

        try ResetPassStore(file: file).add(account: "a", kind: .sevenDay, expiresAtEpoch: 1_800_100_000, note: nil,
                                           now: 1_800_000_000)
        guard case .present(let record)? = await work(keychain, resetPassFile: file)
            .run(knownSlugs: [], now: Self.now).resetPasses else {
            Issue.record("기록이 실리지 않았다"); return
        }
        #expect(record.passes.map(\.account) == ["a"])

        try Data("{".utf8).write(to: file)
        guard case .unreadable? = await work(keychain, resetPassFile: file)
            .run(knownSlugs: [], now: Self.now).resetPasses else {
            Issue.record("판독 실패가 실리지 않았다"); return
        }
    }

    @Test func tickTouchesNoCredentialBytes() async {
        let keychain = RecordingLockProbe(answers: [Self.service("b"): .status(.unlocked)])
        let result = await work(keychain).run(knownSlugs: ["a", "b", "c"], now: Self.now)
        #expect(result.keychain == .unlocked)
        #expect(await keychain.probedServices == [Self.service("a"), Self.service("b")])
    }

    /// 탐침 대상은 vault 의 계정 파킹 슬롯이며, 라이브 레인 슬롯이 아니다.
    @Test func probedSlotsAreVaultManagedAccountSlots() async {
        let keychain = RecordingLockProbe(answers: [:])
        _ = await work(keychain).run(knownSlugs: ["a"], now: Self.now)
        let probed = await keychain.probedServices
        #expect(!probed.isEmpty)
        #expect(probed.allSatisfy { VaultSlotNaming.isVaultManaged(service: $0) })
    }

    @Test func lockedKeychainIsReported() async {
        let keychain = RecordingLockProbe(answers: [Self.service("a"): .status(.locked)])
        #expect(await work(keychain).probe(slugs: ["a"]) == .locked)
    }

    @Test func noParkedSlotIsNotReportedAsUnlocked() async {
        #expect(await work(RecordingLockProbe(answers: [:])).probe(slugs: ["a", "b"]) == .noSlot)
    }

    /// 탐침 실패는 잠기지 않았다는 뜻이 아니다.
    @Test func probeFailureIsUnknownNotUnlocked() async {
        let keychain = RecordingLockProbe(answers: [
            Self.service("a"): .error(.nativeFailure(op: .probeLock, status: -25_300)),
        ])
        #expect(await work(keychain).probe(slugs: ["a", "b"]) == .unknown)
    }

    /// 서비스명 가드를 통과하지 못하는 slug 는 슬롯이 없으므로 탐침하지 않는다.
    @Test func invalidSlugIsSkipped() async {
        let keychain = RecordingLockProbe(answers: [:])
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
        let keychain = RecordingLockProbe(answers: [:])
        let result = await work(keychain, usagePath: path).run(knownSlugs: [], now: Self.now)
        #expect(result.usage.accountIDs == ["u"])
        #expect(await keychain.probedServices == [Self.service("u")])
    }
}
