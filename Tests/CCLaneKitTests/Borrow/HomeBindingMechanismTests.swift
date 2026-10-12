import Foundation
import Testing
@testable import CCLaneKit

/// 홈 결합 시험의 픽스처. 볼트·레인·기증자 디렉터리는 임시 디렉터리이고 키체인은 `InMemoryKeychain` 이다 —
/// 실패 주입은 그 `lockScript` 로 한다.
///
/// 인벤토리에는 대화형 예약 cc 행(홈 슬러그 `cc`)과 기증자 `u1` 이 있고, 레인 문서는 세대 3 에 홈 계정으로
/// 로그인돼 있다. 볼트는 기본으로 아직 없다.
struct HomeBindingFixture {
    let root: URL
    let env: EngineEnv
    let laneDirectory: String
    let donorDirectory: String
    let keychain: InMemoryKeychain
    let liveSlot = KeychainSlot(service: "Claude Code-credentials-d470192e", account: "tester")
    let donorSlot = KeychainSlot(service: "Claude Code-credentials-0d0n0r01", account: "tester")
    let inventory: [InventoryAccount]?

    static let laneDocument = """
        {"numStartups": 5, "oauthAccount": {"accountUuid": "uuid-home", "emailAddress": "h@example.test"},
         "userID": "user-h", "ccSwapLaneGeneration": 3}
        """

    /// - Parameters:
    ///   - reserved: cc 행이 대화형 예약인가.
    ///   - document: 레인 문서 원문.
    ///   - seedLive: 레인의 라이브 슬롯을 두는가.
    ///   - pool: 미리 둘 풀. `nil` 이면 볼트를 만들지 않는다.
    ///   - parking: 홈 파킹 슬롯에 미리 둘 값.
    init(trash: FixtureTrash, reserved: Bool = true, document: String = HomeBindingFixture.laneDocument,
         seedLive: Bool = true, pool: PoolFile? = nil, parking: Data? = nil, lockScript: [Bool] = []) throws {
        let fm = FileManager.default
        root = testTemporaryRoot.appendingPathComponent("cc-lane-home-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        let laneRoot = root.appendingPathComponent("lane-cc", isDirectory: true)
        let donorRoot = root.appendingPathComponent("donor-u1", isDirectory: true)
        try fm.createDirectory(at: laneRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: donorRoot, withIntermediateDirectories: true)
        laneDirectory = laneRoot.path
        donorDirectory = donorRoot.path
        env = EngineEnv(vaultRoot: root.appendingPathComponent("vault", isDirectory: true),
                        runStateRoot: root.appendingPathComponent("run", isDirectory: true),
                        laneConfigRoots: ["cc": laneRoot])
        try Data(document.utf8).write(to: laneRoot.appendingPathComponent(".claude.json"))
        try Data("""
            {"oauthAccount": {"accountUuid": "uuid-donor", "emailAddress": "d@example.test"}, "userID": "user-d"}
            """.utf8).write(to: donorRoot.appendingPathComponent(".claude.json"))
        if let pool {
            try VaultBootstrap.ensure(env.vault)
            try AccountSnapshotStore(layout: env.vault).savePool(pool)
        }

        let rows = [InventoryFixture.account("cc", laneRoot.path, reserved: reserved),
                    InventoryFixture.account("u1", donorRoot.path)]
        inventory = rows.compactMap { text in
            guard case .object(let object)? = try? CanonJSON.parse(Data(text.utf8)) else { return nil }
            return InventoryAccount(object)
        }

        var seed: [KeychainSlot: Data] = [donorSlot: Data(BorrowFixture.donorBlob.utf8)]
        if seedLive { seed[liveSlot] = Data(BorrowFixture.homeBlob.utf8) }
        if let parking { seed[VaultSlotNaming.accountSlot(slug: RebindFixture.slug("cc"), account: "tester")] = parking }
        keychain = InMemoryKeychain(seed: seed, lockScript: lockScript)
    }

    var parkingSlot: KeychainSlot { VaultSlotNaming.accountSlot(slug: RebindFixture.slug("cc"), account: "tester") }
    var store: AccountSnapshotStore { AccountSnapshotStore(layout: env.vault) }
    var spawn: BoundChildSpawner { BoundChildSpawner(spawner: NoopChildSpawner(), timeout: .seconds(2)) }

    func mechanism(inventory override: [InventoryAccount]?? = nil) -> HomeBindingMechanism {
        let rows = override ?? inventory
        return HomeBindingMechanism(env: env, keychain: keychain, liveSlot: liveSlot, inventory: { rows })
    }

    func pool() throws -> PoolFile { try store.loadPool() }

    /// 픽스처 루트 아래 모든 파일의 경로와 바이트. 「아무것도 쓰지 않았다」를 바이트로 단언한다.
    func files() -> [String: Data] {
        var files: [String: Data] = [:]
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = walker?.nextObject() as? URL {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            files[url.path] = isDirectory.boolValue ? Data() : (try? Data(contentsOf: url)) ?? Data()
        }
        return files
    }
}

@Suite struct HomeBindingMechanismTests {
    private let trash = FixtureTrash()

    private static let homeAccount = PoolFile.Account(slug: "cc", label: "cc",
                                                      credentialService: "Claude Code-credentials-acct-cc")

    // MARK: - 0단계 거부

    /// 0단계 거부는 타입 있는 거부라 조정자가 롤백 없이 돌려준다. 파일도 키체인도 바뀌지 않는다.
    private func expectRefusal(_ fx: HomeBindingFixture, _ refusal: BorrowRefusal,
                               mechanism: HomeBindingMechanism? = nil) async throws {
        let before = fx.files()
        let mechanism = mechanism ?? fx.mechanism()
        await #expect(throws: MutationFault.borrowRefused(refusal)) {
            _ = try await mechanism.apply(.migrate(lane: .cc), spawn: fx.spawn)
        }
        #expect(fx.files() == before)
        #expect(try await fx.keychain.entryExists(fx.parkingSlot) == false)
        #expect(await fx.keychain.spawnCount == 0)
        #expect(mechanism.rememberedPoolWrite == nil)
    }

    @Test func refusesWithoutReservedRow() async throws {
        let fx = try HomeBindingFixture(trash: trash, reserved: false)
        try await expectRefusal(fx, .homeNotReserved)
    }

    @Test func refusesWhenInventoryUnreadable() async throws {
        let fx = try HomeBindingFixture(trash: trash)
        try await expectRefusal(fx, .homeNotReserved, mechanism: fx.mechanism(inventory: .some(nil)))
    }

    @Test func refusesWithoutAccountUuid() async throws {
        let fx = try HomeBindingFixture(trash: trash, document: #"{"numStartups": 5, "ccSwapLaneGeneration": 3}"#)
        try await expectRefusal(fx, .homeNotLoggedIn)
    }

    @Test func refusesWithEmptyAccountUuid() async throws {
        let fx = try HomeBindingFixture(trash: trash, document: #"{"oauthAccount": {"accountUuid": ""}}"#)
        try await expectRefusal(fx, .homeNotLoggedIn)
    }

    @Test func refusesWithoutLiveSlot() async throws {
        let fx = try HomeBindingFixture(trash: trash, seedLive: false)
        try await expectRefusal(fx, .homeNotLoggedIn)
    }

    @Test func refusesWhenBoundToOtherAccount() async throws {
        let pool = PoolFile(
            accounts: [PoolFile.Account(slug: "work", label: "W", credentialService: "Claude Code-credentials-acct-work")],
            bindings: [PoolFile.Binding(lane: "cc", slug: "work", generation: 3)])
        let fx = try HomeBindingFixture(trash: trash, pool: pool)
        try await expectRefusal(fx, .laneBoundElsewhere)
    }

    @Test func refusesWhenBoundToHomeSlugMissingFromPool() async throws {
        let pool = PoolFile(accounts: [], bindings: [PoolFile.Binding(lane: "cc", slug: "cc", generation: 3)])
        let fx = try HomeBindingFixture(trash: trash, pool: pool)
        try await expectRefusal(fx, .laneBoundElsewhere)
    }

    // MARK: - 결합

    /// 결합 안 된 레인은 다섯 단계를 모두 돌고, 바인딩 세대는 레인 문서의 현재 세대 그대로다.
    @Test func unboundLaneRunsAllFiveSteps() async throws {
        let fx = try HomeBindingFixture(trash: trash)
        let mechanism = fx.mechanism()
        let result = try await mechanism.apply(.migrate(lane: .cc), spawn: fx.spawn)

        #expect(result == .migrated(LaneBinding(lane: .cc, slug: "cc", boundAccountUuid: "uuid-home",
                                                generationAfter: 3)))
        #expect(try await fx.keychain.read(fx.parkingSlot) == Data("{}".utf8))
        #expect(fx.store.snapshotExists(slug: RebindFixture.slug("cc")))
        #expect(HomeAdoption(layout: fx.env.vault).read() == .valid(RebindFixture.slug("cc")))
        #expect(try fx.pool() == PoolFile(accounts: [Self.homeAccount],
                                          bindings: [PoolFile.Binding(lane: "cc", slug: "cc", generation: 3)]))
        // 레인 문서와 라이브 슬롯은 건드리지 않는다.
        #expect(try LaneDocumentIO.read(fx.env.laneConfig("cc").documentFile)
                == RebindFixture.object(HomeBindingFixture.laneDocument))
        #expect(try await fx.keychain.read(fx.liveSlot) == Data(BorrowFixture.homeBlob.utf8))
        try await mechanism.verify(.migrate(lane: .cc), spawn: fx.spawn)
    }

    /// 이미 결합된 레인은 1–4 만 돌아 빠진 스냅숏을 다시 만들고 풀은 다시 쓰지 않는다.
    @Test func alreadyBoundRedoesStepsOneToFourOnly() async throws {
        let pool = PoolFile(accounts: [Self.homeAccount],
                            bindings: [PoolFile.Binding(lane: "cc", slug: "cc", generation: 3)])
        let fx = try HomeBindingFixture(trash: trash, pool: pool)
        let poolBytes = try Data(contentsOf: fx.env.vault.poolFile)
        let mechanism = fx.mechanism()
        #expect(!fx.store.snapshotExists(slug: RebindFixture.slug("cc")))

        let result = try await mechanism.apply(.migrate(lane: .cc), spawn: fx.spawn)
        #expect(result == .migrated(LaneBinding(lane: .cc, slug: "cc", boundAccountUuid: "uuid-home",
                                                generationAfter: 3)))
        #expect(fx.store.snapshotExists(slug: RebindFixture.slug("cc")))
        #expect(try Data(contentsOf: fx.env.vault.poolFile) == poolBytes)
        #expect(mechanism.rememberedPoolWrite == nil)
        try await mechanism.verify(.migrate(lane: .cc), spawn: fx.spawn)

        // 「이미 결합됨」의 롤백은 아무것도 지우지 않는다.
        _ = try await mechanism.rollback(.cc, spawn: fx.spawn)
        #expect(try Data(contentsOf: fx.env.vault.poolFile) == poolBytes)
    }

    /// 파킹 항목이 이미 있으면 덮어쓰지 않는다.
    @Test func existingParkingIsNotOverwritten() async throws {
        let parked = Data(#"{"claudeAiOauth":{"keep":"me"}}"#.utf8)
        let fx = try HomeBindingFixture(trash: trash, parking: parked)
        _ = try await fx.mechanism().apply(.migrate(lane: .cc), spawn: fx.spawn)
        #expect(try await fx.keychain.read(fx.parkingSlot) == parked)
    }

    // MARK: - 실패와 롤백

    /// 풀 쓰기 전의 실패(파킹 항목 생성)는 타입 없는 오류라 자동 롤백으로 가고, 풀을 건드리지 않으며 롤백도
    /// 아무것도 쓰지 않는다.
    @Test func failureBeforePoolWriteLeavesPoolAlone() async throws {
        let fx = try HomeBindingFixture(trash: trash, lockScript: [true])
        let mechanism = fx.mechanism()
        do {
            _ = try await mechanism.apply(.migrate(lane: .cc), spawn: fx.spawn)
            Issue.record("파킹 항목 생성 실패가 전파되어야 한다")
        } catch {
            #expect(!(error is MutationFault))
        }
        #expect(try fx.pool() == .empty)
        #expect(mechanism.rememberedPoolWrite == nil)
        let effect = try await mechanism.rollback(.cc, spawn: fx.spawn)
        #expect(effect.restoredGeneration == 3)
        #expect(try fx.pool() == .empty)
    }

    /// 풀 쓰기 뒤의 실패는 롤백이 쓴 바인딩과 새 풀 계정을 지운다. 두 번째 롤백은 아무것도 쓰지 않는다.
    @Test func rollbackRevertsPoolWriteOnce() async throws {
        let fx = try HomeBindingFixture(trash: trash)
        let mechanism = fx.mechanism()
        _ = try await mechanism.apply(.migrate(lane: .cc), spawn: fx.spawn)
        #expect(mechanism.rememberedPoolWrite == HomeBindingMechanism.PoolWrite(
            written: PoolFile.Binding(lane: "cc", slug: "cc", generation: 3), previous: nil, accountWasNew: true))

        let effect = try await mechanism.rollback(.cc, spawn: fx.spawn)
        #expect(effect.restoredGeneration == 3)
        #expect(try fx.pool() == .empty)
        #expect(mechanism.rememberedPoolWrite == nil)
        // 만든 파킹 항목과 스냅숏은 남는다.
        #expect(try await fx.keychain.entryExists(fx.parkingSlot))
        #expect(fx.store.snapshotExists(slug: RebindFixture.slug("cc")))

        // 그사이 누가 다시 결합해 두었어도 두 번째 롤백은 기억이 없어 건드리지 않는다.
        let rebound = PoolFile(accounts: [Self.homeAccount],
                               bindings: [PoolFile.Binding(lane: "cc", slug: "cc", generation: 3)])
        try fx.store.savePool(rebound)
        _ = try await mechanism.rollback(.cc, spawn: fx.spawn)
        #expect(try fx.pool() == rebound)
    }

    /// 쓴 뒤 바인딩이 바뀌었으면 롤백은 아무것도 쓰지 않는다.
    @Test func rollbackSkipsWhenBindingChanged() async throws {
        let fx = try HomeBindingFixture(trash: trash)
        let mechanism = fx.mechanism()
        _ = try await mechanism.apply(.migrate(lane: .cc), spawn: fx.spawn)
        var pool = try fx.pool()
        pool.bindings = [PoolFile.Binding(lane: "cc", slug: "cc", generation: 4)]
        try fx.store.savePool(pool)

        _ = try await mechanism.rollback(.cc, spawn: fx.spawn)
        #expect(try fx.pool() == pool)
    }

    // MARK: - verify

    @Test func verifyFailsWithoutSnapshot() async throws {
        let fx = try HomeBindingFixture(trash: trash)
        let mechanism = fx.mechanism()
        _ = try await mechanism.apply(.migrate(lane: .cc), spawn: fx.spawn)
        try FileManager.default.removeItem(at: fx.env.vault.snapshotFile(slug: RebindFixture.slug("cc")))
        await #expect(throws: HomeBindingError.verifyMismatch("홈 스냅숏이 없다")) {
            try await mechanism.verify(.migrate(lane: .cc), spawn: fx.spawn)
        }
    }

    @Test func verifyFailsWithoutBinding() async throws {
        let fx = try HomeBindingFixture(trash: trash)
        let mechanism = fx.mechanism()
        _ = try await mechanism.apply(.migrate(lane: .cc), spawn: fx.spawn)
        try fx.store.savePool(PoolFile(accounts: [Self.homeAccount], bindings: []))
        await #expect(throws: HomeBindingError.verifyMismatch("레인 바인딩이 홈 슬러그가 아니다")) {
            try await mechanism.verify(.migrate(lane: .cc), spawn: fx.spawn)
        }
    }

    // MARK: - 받지 않는 의도

    @Test func refusesEveryOtherIntent() async throws {
        let fx = try HomeBindingFixture(trash: trash)
        let mechanism = fx.mechanism()
        let donor = BorrowDonor(id: "u1", configDir: fx.donorDirectory, triggerWindow: .manual, homeWindows: .unknown)
        let others: [MutationIntent] = [.rebind(lane: .cc, targetSlug: "cc"), .rollback(lane: .cc),
                                        .refresh(slug: "cc"), .migrate(lane: .cci), .borrow(lane: .cc, donor: donor),
                                        .unborrow(lane: .cc), .reconcileBorrow(lane: .cc)]
        for intent in others {
            await #expect(throws: MutationFault.borrowRefused(.wiringAbsent)) {
                _ = try await mechanism.apply(intent, spawn: fx.spawn)
            }
            await #expect(throws: MutationFault.borrowRefused(.wiringAbsent)) {
                try await mechanism.verify(intent, spawn: fx.spawn)
            }
        }
        #expect(throws: MutationFault.borrowRefused(.wiringAbsent)) { _ = try mechanism.observe(.cc) }
    }

    // MARK: - 빈 봉투 파킹의 순서

    /// 결합 뒤 차용이 파킹 쓰기에서 실패하면, 자동 롤백이 기록을 `none` 으로 돌리고 라이브 슬롯은 그대로이며
    /// `intent/inject` 는 쓰이지 않는다 — 빈 봉투가 홈 사본으로 읽히는 상태에 닿지 않는다는 순서다.
    @Test func borrowFailingAtParkingAfterBindingStaysClean() async throws {
        // 잠금 대본: 결합의 항목 생성(자체 점검·되읽기) 둘, 차용의 라이브 읽기 하나는 열리고, 넷째 — 차용의
        // 파킹 쓰기 자체 점검 — 에서 잠긴다.
        let fx = try HomeBindingFixture(trash: trash, lockScript: [false, false, false, true])
        _ = try await fx.mechanism().apply(.migrate(lane: .cc), spawn: fx.spawn)

        let records = InMemoryBorrowRecordStore()
        let laneDirectory = fx.laneDirectory
        let donorDirectory = fx.donorDirectory
        let donorSlot = fx.donorSlot
        let inventory = fx.inventory ?? []
        let usage = """
            {"schema": "cc-lane-usage v1", "written_at_epoch": 1790416800, "publish_interval_s": 300, "accounts": [
              {"id": "u1", "config_dir": "\(donorDirectory)", "org_hash": "\(QuotaGroupMapTests.orgA.value)", "login": "ok"},
              {"id": "cc", "config_dir": "\(laneDirectory)", "org_hash": "\(QuotaGroupMapTests.orgHome.value)", "login": "ok"}
            ]}
            """
        let usageFile = fx.root.appendingPathComponent("usage.json")
        try Data(usage.utf8).write(to: usageFile)
        let borrow = KeychainBorrowMechanism(
            env: fx.env, keychain: fx.keychain, liveSlots: [.cc: fx.liveSlot], donorSlot: { _ in donorSlot },
            records: records,
            leases: RouterLeaseTable(leasesDirectory: fx.root.appendingPathComponent("leases", isDirectory: true),
                                     probe: FakeProcessProbe(alive: [], starts: [:]), bootEpoch: { nil }),
            usageFile: usageFile, inventory: { inventory },
            identity: { dir in
                dir == donorDirectory ? QuotaGroupMapTests.orgA
                    : dir == laneDirectory ? QuotaGroupMapTests.orgHome : nil
            },
            publisher: FakeBorrowPublisher(), now: { BorrowFixture.epoch },
            nonce: { "0123456789abcdef0123456789abcdef" })
        let donor = BorrowDonor(id: "u1", configDir: donorDirectory, triggerWindow: .manual, homeWindows: .unknown)
        do {
            _ = try await borrow.apply(.borrow(lane: .cc, donor: donor), spawn: fx.spawn)
            Issue.record("파킹 쓰기 실패가 전파되어야 한다")
        } catch {
            #expect(!(error is MutationFault))
        }
        _ = try await borrow.rollback(.cc, spawn: fx.spawn)

        guard case .valid(let record) = records.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(record.phase == BorrowPhase.none)
        #expect(!records.writes.map(\.phase).contains(.intent(.inject)))
        #expect(try await fx.keychain.read(fx.liveSlot) == Data(BorrowFixture.homeBlob.utf8))
        #expect(try await fx.keychain.read(fx.parkingSlot) == Data("{}".utf8))
    }

    // MARK: - 원천 단언

    @Test func sourceStaysWithinBorrowBans() throws {
        let url = packageRootDirectory().appendingPathComponent("Sources/CCLaneKit/Borrow/HomeBindingMechanism.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let home = "home" + "Directory"
        let codeBans = ["Task.sleep", "print(", "ProcessInfo", "getenv", home, "NSH" + "omeDirectory", "JSONDecoder"]
        for line in text.split(separator: "\n") {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            guard !trimmed.hasPrefix("//") && !trimmed.hasPrefix("*") else { continue }
            for banned in codeBans { #expect(!line.contains(banned), "\(banned)") }
        }
        for banned in ["access" + "Token", "refresh" + "Token"] { #expect(!text.contains(banned), "\(banned)") }
    }
}
