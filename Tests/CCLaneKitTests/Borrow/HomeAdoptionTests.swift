import Foundation
import Testing
@testable import CCLaneKit

/// adopt-home 의 홈 슬러그 파일, 기록과 풀 바인딩의 쌍 판정, 고아 차용 바인딩의 기록 재구성.
@Suite struct HomeAdoptionTests {
    private let trash = FixtureTrash()

    private func layout() throws -> VaultLayout {
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        let env = EngineEnv(vaultRoot: root.appendingPathComponent("vault", isDirectory: true),
                            runStateRoot: root.appendingPathComponent("run", isDirectory: true),
                            laneConfigRoots: ["cc": root.appendingPathComponent("lane-cc", isDirectory: true)])
        try VaultBootstrap.ensure(env.vault)
        return env.vault
    }

    private static func slug(_ raw: String) -> AccountSlug { AccountSlug(raw)! }

    // MARK: - 홈 슬러그 파일

    @Test func adoptWritesAModeSixHundredFileThatReadsBack() throws {
        let adoption = HomeAdoption(layout: try layout())
        #expect(adoption.read() == .absent)
        try adoption.adopt(home: Self.slug("work"))
        #expect(adoption.read() == .valid(Self.slug("work")))
        let mode = try FileManager.default.attributesOfItem(atPath: adoption.file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        #expect(adoption.file.lastPathComponent == "borrow-home.json")
        #expect(adoption.file.deletingLastPathComponent() == adoption.layout.root)

        try adoption.adopt(home: Self.slug("other"))
        #expect(adoption.read() == .valid(Self.slug("other")))
    }

    @Test(arguments: [
        "",
        "{\"schema\":\"cc-lane-borrow-home v1\"",
        "{\"schema\":\"cc-lane-borrow-home v2\",\"home\":\"work\"}",
        "{\"home\":\"work\"}",
        "{\"schema\":\"cc-lane-borrow-home v1\",\"home\":7}",
        "{\"schema\":\"cc-lane-borrow-home v1\",\"home\":\"../escape\"}",
        "{\"schema\":\"cc-lane-borrow-home v1\",\"home\":\"\"}",
        "[]",
    ])
    func malformedFilesReadAsCorrupt(text: String) throws {
        let adoption = HomeAdoption(layout: try layout())
        try Data(text.utf8).write(to: adoption.file)
        #expect(adoption.read() == .corrupt)
    }

    @Test func oversizeFileReadsAsCorrupt() throws {
        let adoption = HomeAdoption(layout: try layout())
        try Data(repeating: 0x20, count: HomeAdoption.readLimit + 1).write(to: adoption.file)
        #expect(adoption.read() == .corrupt)
    }

    // MARK: - 쌍 판정

    private static let pool = PoolFile(
        accounts: [PoolFile.Account(slug: "work", label: "W", credentialService: "Claude Code-credentials-acct-work")],
        bindings: [PoolFile.Binding(lane: "cc", slug: "work", generation: 3)])

    private static func pool(boundTo slug: String) -> PoolFile {
        PoolFile(accounts: pool.accounts, bindings: [PoolFile.Binding(lane: "cc", slug: slug, generation: 4)])
    }

    @Test func pairingSeesTheThreeCases() {
        let held = BorrowRecordRead.valid(BorrowRecordTests.record(.borrowed(.steady)))
        let none = BorrowRecordRead.valid(BorrowRecordTests.record(.none).revertedToNone(at: 1))

        #expect(HomeAdoption.pairing(record: .absent, pool: Self.pool, lane: .cc) == .consistent)
        #expect(HomeAdoption.pairing(record: none, pool: Self.pool, lane: .cc) == .consistent)
        #expect(HomeAdoption.pairing(record: held, pool: Self.pool(boundTo: "u1"), lane: .cc) == .consistent)
        #expect(HomeAdoption.pairing(record: .absent, pool: PoolFile(accounts: Self.pool.accounts), lane: .cc)
            == .consistent)

        #expect(HomeAdoption.pairing(record: .absent, pool: Self.pool(boundTo: "u1"), lane: .cc)
            == .orphanBorrowBinding(slug: "u1"))
        #expect(HomeAdoption.pairing(record: none, pool: Self.pool(boundTo: "u1"), lane: .cc)
            == .orphanBorrowBinding(slug: "u1"))

        #expect(HomeAdoption.pairing(record: .corrupt, pool: Self.pool, lane: .cc) == .corrupt)
    }

    // MARK: - 기록 재구성

    private static let usage = QuotaGroupMap.decodeUsage(Data(QuotaGroupMapTests.usageText.utf8))

    private func reconstruct(adoption: HomeAdoptionRead, donor: String = "u1",
                             usage: QuotaGroupMap.UsageInput = HomeAdoptionTests.usage,
                             inventory: [InventoryAccount] = QuotaGroupMapTests.inventory)
        -> BorrowReconstruction {
        HomeAdoption.reconstruct(lane: .cc, donorSlug: donor, laneConfigDir: "/fixture/.claude-cc",
                                 adoption: adoption, inventory: inventory, usage: usage,
                                 identity: QuotaGroupMapTests.identity, now: 1_790_420_000, nonce: "n-1")
    }

    @Test func reconstructionFillsTheChosenValues() throws {
        guard case .record(let record) = reconstruct(adoption: .valid(Self.slug("work"))) else {
            Issue.record("재구성되어야 한다")
            return
        }
        #expect(record.phase == .borrowed(.steady))
        #expect(record.donor == BorrowRecordDonor(id: "u1", configDir: QuotaGroupMapTests.dir("u1"),
                                                  group: BorrowAdmissionTests.expectedGroup))
        #expect(record.home == "work")
        #expect(record.laneConfigDir == "/fixture/.claude-cc")
        #expect(record.triggerWindow == .manual)
        #expect(record.homeWindows == .unknown)
        #expect(record.sinceEpoch == 1_790_420_000 && record.writtenAtEpoch == 1_790_420_000)
        #expect(record.notBeforeEpoch == nil && record.attempt == 0)
    }

    @Test func missingMaterialIsADisputeWithNoRecord() {
        let dispute = BorrowDisputeReport(lane: .cc, phase: .none, slot: .lane)
        #expect(reconstruct(adoption: .absent) == .dispute(dispute))
        #expect(reconstruct(adoption: .corrupt) == .dispute(dispute))
        #expect(reconstruct(adoption: .valid(Self.slug("work")), donor: "not-in-inventory") == .dispute(dispute))
        #expect(reconstruct(adoption: .valid(Self.slug("work")), usage: .unusable) == .dispute(dispute))
        #expect(reconstruct(adoption: .valid(Self.slug("work")), donor: "u3") == .dispute(dispute))
    }
}
