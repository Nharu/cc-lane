import Foundation
import Testing
@testable import CCLaneKit

/// 차용 메커니즘 시험의 픽스처. 볼트·레인·기증자 디렉터리는 임시 디렉터리이고 키체인은
/// `ScriptedBorrowKeychain` 이다 — 로그인 키체인과 실제 설정 디렉터리에 닿는 경로가 없다.
///
/// 레인 `cc` 는 풀 계정 `work` 에 generation 3 으로 묶여 있고, 기증자는 인벤토리 계정 `u1` 이다. 풀에는
/// 리바인드 시험용 계정 `alt` 도 있다.
struct BorrowFixture {
    static let epoch: Int64 = 1_790_420_000

    let root: URL
    let env: EngineEnv
    let donorDirectory: String
    let keychain: ScriptedBorrowKeychain
    let records: InMemoryBorrowRecordStore
    let clock: TestEpochClock
    let publisher = FakeBorrowPublisher()
    let liveSlot = KeychainSlot(service: "Claude Code-credentials-d470192e", account: "tester")
    let donorSlot = KeychainSlot(service: "Claude Code-credentials-0d0n0r01", account: "tester")

    static func credential(access: String, refresh: String, expiresAt: Int64, extra: String = "") -> String {
        #"{"claudeAiOauth":{"accessToken":"\#(access)","refreshToken":"\#(refresh)","expiresAt":\#(expiresAt)}\#(extra)}"#
    }

    static var homeBlob: String {
        credential(access: "home-acc", refresh: "home-ref", expiresAt: (epoch + 3_600) * 1000,
                   extra: #","mcpOAuth":{"srv":{"token":"lane-mcp"}}"#)
    }

    static var donorBlob: String {
        credential(access: "donor-acc", refresh: "donor-ref", expiresAt: (epoch + 3_600) * 1000,
                   extra: #","mcpOAuth":{"donor":"stays"}"#)
    }

    init(trash: FixtureTrash, homeBlob: String = BorrowFixture.homeBlob, seedParking: Bool = true) throws {
        let fm = FileManager.default
        root = testTemporaryRoot.appendingPathComponent("cc-lane-borrow-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        let laneRoot = root.appendingPathComponent("lane-cc", isDirectory: true)
        let donorRoot = root.appendingPathComponent("donor-u1", isDirectory: true)
        try fm.createDirectory(at: laneRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: donorRoot, withIntermediateDirectories: true)
        donorDirectory = donorRoot.path
        env = EngineEnv(vaultRoot: root.appendingPathComponent("vault", isDirectory: true),
                        runStateRoot: root.appendingPathComponent("run", isDirectory: true),
                        laneConfigRoots: ["cc": laneRoot])
        try VaultBootstrap.ensure(env.vault)

        let store = AccountSnapshotStore(layout: env.vault)
        try store.savePool(PoolFile(
            accounts: [PoolFile.Account(slug: "work", label: "W", credentialService: "Claude Code-credentials-acct-work"),
                       PoolFile.Account(slug: "alt", label: "A", credentialService: "Claude Code-credentials-acct-alt")],
            bindings: [PoolFile.Binding(lane: "cc", slug: "work", generation: 3)]))
        try store.captureAndSave(from: RebindFixture.object(
            #"{"oauthAccount":{"accountUuid":"uuid-home","emailAddress":"h@example.test"},"userID":"user-h"}"#),
            slug: RebindFixture.slug("work"))
        try store.captureAndSave(from: RebindFixture.object(
            #"{"oauthAccount":{"accountUuid":"uuid-alt","emailAddress":"x@example.test"},"userID":"user-x"}"#),
            slug: RebindFixture.slug("alt"))

        try Data("""
            {"numStartups": 5, "oauthAccount": {"accountUuid": "uuid-home", "emailAddress": "h@example.test"},
             "userID": "user-h", "projects": {"/work": {}}, "ccSwapLaneGeneration": 3}
            """.utf8).write(to: laneRoot.appendingPathComponent(".claude.json"))
        try Data("""
            {"oauthAccount": {"accountUuid": "uuid-donor", "emailAddress": "d@example.test"}, "userID": "user-d"}
            """.utf8).write(to: donorRoot.appendingPathComponent(".claude.json"))

        let usage = """
            {"schema": "cc-lane-usage v1", "written_at_epoch": 1790416800, "publish_interval_s": 300, "accounts": [
              {"id": "u1", "config_dir": "\(donorRoot.path)", "org_hash": "\(QuotaGroupMapTests.orgA.value)", "login": "ok"},
              {"id": "work", "config_dir": "\(laneRoot.path)", "org_hash": "\(QuotaGroupMapTests.orgHome.value)", "login": "ok"}
            ]}
            """
        try Data(usage.utf8).write(to: root.appendingPathComponent("usage.json"))

        var seed: [KeychainSlot: Data] = [
            liveSlot: Data(homeBlob.utf8),
            donorSlot: Data(Self.donorBlob.utf8),
            VaultSlotNaming.accountSlot(slug: RebindFixture.slug("alt"), account: "tester"):
                Data(Self.credential(access: "alt-acc", refresh: "alt-ref", expiresAt: (Self.epoch + 3_600) * 1000).utf8),
        ]
        if seedParking {
            seed[VaultSlotNaming.accountSlot(slug: RebindFixture.slug("work"), account: "tester")] = Data(#"{"claudeAiOauth":{}}"#.utf8)
        }
        keychain = ScriptedBorrowKeychain(seed: seed)
        records = InMemoryBorrowRecordStore()
        clock = TestEpochClock(Self.epoch)
    }

    var documentURL: URL { env.laneConfigRoots["cc"]!.appendingPathComponent(".claude.json") }
    var laneDirectory: String { env.laneConfigRoots["cc"]!.path }
    var parkingSlot: KeychainSlot { VaultSlotNaming.accountSlot(slug: RebindFixture.slug("work"), account: "tester") }
    var store: AccountSnapshotStore { AccountSnapshotStore(layout: env.vault) }

    /// 픽스처 루트 아래 모든 파일의 내용 — 볼트·홈 채택 파일·레인과 기증자 문서.
    func fileTexts() -> [String] {
        var texts: [String] = []
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = walker?.nextObject() as? URL {
            guard let data = try? Data(contentsOf: url) else { continue }
            texts.append(String(decoding: data, as: UTF8.self))
        }
        return texts
    }

    var inventory: [InventoryAccount] {
        [("u1", donorDirectory), ("work", laneDirectory)].compactMap { id, dir in
            guard case .object(let object)? = try? CanonJSON.parse(Data(InventoryFixture.account(id, dir).utf8))
            else { return nil }
            return InventoryAccount(object)
        }
    }

    var donor: BorrowDonor {
        BorrowDonor(id: "u1", configDir: donorDirectory, triggerWindow: .fiveHour, homeWindows: .unknown)
    }

    func mechanism() -> KeychainBorrowMechanism {
        let donorSlot = donorSlot
        let donorDirectory = donorDirectory
        let laneDirectory = laneDirectory
        let inventory = inventory
        let clock = clock
        return KeychainBorrowMechanism(
            env: env, keychain: keychain, liveSlots: [.cc: liveSlot],
            donorSlot: { _ in donorSlot }, records: records,
            leases: RouterLeaseTable(leasesDirectory: root.appendingPathComponent("leases", isDirectory: true),
                                     probe: FakeProcessProbe(alive: [], starts: [:]), bootEpoch: { nil }),
            usageFile: root.appendingPathComponent("usage.json"), inventory: { inventory },
            identity: { dir in
                dir == donorDirectory ? QuotaGroupMapTests.orgA
                    : dir == laneDirectory ? QuotaGroupMapTests.orgHome : nil
            },
            publisher: publisher, now: { clock.now }, nonce: { "0123456789abcdef0123456789abcdef" })
    }

    var spawn: BoundChildSpawner { BoundChildSpawner(spawner: NoopChildSpawner(), timeout: .seconds(2)) }

    func document() throws -> JSONObject { try LaneDocumentIO.read(documentURL) }
    func generation() throws -> Int64 { LaneGenerationWriter.laneGeneration(of: try document()) }
    func documentUuid() throws -> String { LaneDocumentIO.accountUuid(of: try document()) }
    func binding() throws -> PoolFile.Binding? { try store.loadPool().bindings.first { $0.lane == "cc" } }

    /// 슬롯의 `claudeAiOauth.accessToken`. 없으면 `nil`.
    func access(_ slot: KeychainSlot) async throws -> String? {
        guard let data = await keychain.peek(slot) else { return nil }
        return RebindFixture.string(try RebindFixture.object(String(decoding: data, as: UTF8.self)),
                                    "claudeAiOauth", "accessToken")
    }

    func hasOAuth(_ slot: KeychainSlot) async throws -> Bool {
        guard let data = await keychain.peek(slot) else { return false }
        return !BorrowRecovery.isEmptyEnvelope(data)
    }

    var phase: BorrowPhase? {
        guard case .valid(let record) = records.read() else { return nil }
        return record.phase
    }

    /// 정방향 차용을 끝까지 돌린다.
    @discardableResult
    func borrow() async throws -> BorrowTransition {
        guard case .borrowTransitioned(let transition) = try await mechanism()
            .apply(.borrow(lane: .cc, donor: donor), spawn: spawn)
        else { throw RebindFixture.FixtureError.notAnObject }
        return transition
    }

    func run(_ intent: MutationIntent) async throws -> BorrowTransition {
        guard case .borrowTransitioned(let transition) = try await mechanism().apply(intent, spawn: spawn)
        else { throw RebindFixture.FixtureError.notAnObject }
        return transition
    }
}

/// 차용·반환·자동 롤백의 키체인 경로. spawn 계수(R1)와 세대 보고(R11)를 함께 잰다.
@Suite struct KeychainBorrowMechanismTests {
    private let trash = FixtureTrash()

    // MARK: - 정방향 차용

    @Test func forwardBorrowWalksEveryStage() async throws {
        let fx = try BorrowFixture(trash: trash)
        let transition = try await fx.borrow()

        #expect(transition == BorrowTransition(lane: .cc, before: .none, after: .borrowed(.settle), donorID: "u1",
                                               notBeforeEpoch: BorrowFixture.epoch + BorrowRecovery.settleSeconds))
        #expect(fx.records.writes.map(\.phase) == [.intent(.admit), .intent(.park), .intent(.inject),
                                                   .intent(.empty), .borrowed(.settle)])
        #expect(try await fx.access(fx.liveSlot) == "donor-acc")
        #expect(try await fx.access(fx.parkingSlot) == "home-acc")
        #expect(try await !fx.hasOAuth(fx.donorSlot))
        // 레인의 다른 키와 기증자 슬롯의 다른 키는 그대로다.
        let live = try RebindFixture.object(String(decoding: try #require(await fx.keychain.peek(fx.liveSlot)), as: UTF8.self))
        #expect(RebindFixture.string(live, "mcpOAuth", "srv", "token") == "lane-mcp")
        let donor = try RebindFixture.object(String(decoding: try #require(await fx.keychain.peek(fx.donorSlot)), as: UTF8.self))
        #expect(RebindFixture.string(donor, "mcpOAuth", "donor") == "stays")

        #expect(try fx.documentUuid() == "uuid-donor")
        #expect(try fx.generation() == 4)
        #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "u1", generation: 4))
        #expect(HomeAdoption(layout: fx.env.vault).read() == .valid(RebindFixture.slug("work")))
        #expect(try fx.store.load(slug: RebindFixture.slug("work")) == AccountSnapshot.capture(from: try RebindFixture.object(
            #"{"oauthAccount":{"accountUuid":"uuid-home","emailAddress":"h@example.test"},"userID":"user-h"}"#)))

        try await fx.mechanism().verify(.borrow(lane: .cc, donor: fx.donor), spawn: fx.spawn)
        #expect(await fx.keychain.spawnCount == 9)
    }

    // MARK: - 첫 쓰기 전의 타입 있는 거부

    @Test func refusalsBeforeTheFirstWriteAreTypedAndWriteNoSlot() async throws {
        let expiring = try BorrowFixture(trash: trash, homeBlob: BorrowFixture.credential(
            access: "home-acc", refresh: "home-ref", expiresAt: (BorrowFixture.epoch + 599) * 1000))
        await #expect(throws: MutationFault.borrowRefused(.outgoingTokenExpiring)) { try await expiring.borrow() }
        #expect(expiring.records.writes.map(\.phase) == [.intent(.admit), BorrowPhase.none])
        #expect(await expiring.keychain.totalWriteAttempts == 0)

        let dead = try BorrowFixture(trash: trash, homeBlob: BorrowFixture.credential(access: "", refresh: "", expiresAt: 0))
        await #expect(throws: MutationFault.borrowRefused(.outgoingTokenExpiring)) { try await dead.borrow() }

        let noParking = try BorrowFixture(trash: trash, seedParking: false)
        await #expect(throws: MutationFault.borrowRefused(.keychainAccessDenied)) { try await noParking.borrow() }
        #expect(noParking.records.writeAttempts == 0)

        let poolDonor = try BorrowFixture(trash: trash)
        let collides = BorrowDonor(id: "alt", configDir: poolDonor.donorDirectory, triggerWindow: .manual,
                                   homeWindows: .unknown)
        await #expect(throws: MutationFault.borrowRefused(.donorIneligible)) {
            _ = try await poolDonor.run(.borrow(lane: .cc, donor: collides))
        }
        let selfDonor = BorrowDonor(id: "u1", configDir: poolDonor.laneDirectory, triggerWindow: .manual,
                                    homeWindows: .unknown)
        await #expect(throws: MutationFault.borrowRefused(.donorIneligible)) {
            _ = try await poolDonor.run(.borrow(lane: .cc, donor: selfDonor))
        }

        let busy = try BorrowFixture(trash: trash)
        busy.records.set(.valid(BorrowRecordTests.record(.borrowed(.steady))))
        await #expect(throws: MutationFault.borrowRefused(.recordBusy)) { try await busy.borrow() }

        let parkRename = try BorrowFixture(trash: trash)
        parkRename.records.failWrite(attempt: 2)
        await #expect(throws: MutationFault.borrowRefused(.recordWriteFailed)) { try await parkRename.borrow() }
        #expect(await parkRename.keychain.totalWriteAttempts == 0)
    }

    // MARK: - R1 spawn 계수와 R11 세대 보고

    /// 모든 k 에 대해 k 번째 키체인 쓰기를 실패시킨다. 첫 쓰기 뒤의 실패는 타입 없는 오류이고, 같은 변형
    /// 안의 롤백이 중단 표대로 되돌리며, 롤백이 보고한 세대는 레인 문서의 세대다.
    @Test(arguments: [1, 2, 3])
    func everyFailedWriteRollsBackWithinBudget(k: Int) async throws {
        let fx = try BorrowFixture(trash: trash)
        await fx.keychain.failWrite(attempt: k)
        let mechanism = fx.mechanism()
        do {
            _ = try await mechanism.apply(.borrow(lane: .cc, donor: fx.donor), spawn: fx.spawn)
            Issue.record("k=\(k) 쓰기 실패가 전파되어야 한다")
        } catch {
            #expect(!(error is MutationFault))
        }
        #expect(await fx.keychain.spawnCount <= 10)

        await fx.keychain.resetSpawnCount()
        let effect = try await mechanism.rollback(.cc, spawn: fx.spawn)
        #expect(await fx.keychain.spawnCount <= 7)
        #expect(effect.restoredGeneration == Int(try fx.generation()))
        #expect(try await fx.access(fx.liveSlot) == "home-acc")

        switch k {
        case 1, 2:
            // A1(파킹 쓰기 실패)과 A2(cc 가 아직 홈) — 쓰기 없이 `none`.
            #expect(fx.phase == BorrowPhase.none)
            #expect(try fx.generation() == 3)
            #expect(try fx.binding()?.slug == "work")
        default:
            // A3 — cc 가 기증자 사본이고 기증자 슬롯이 아직 비지 않았다. 홈을 다시 넣는다.
            #expect(fx.phase == .returning(.settle))
            #expect(try fx.generation() == 5)
            #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "work", generation: 5))
            #expect(try fx.documentUuid() == "uuid-home")
            #expect(try await fx.access(fx.donorSlot) == "donor-acc")
        }
    }

    /// 기증자 슬롯을 비운 뒤 정착 기록 쓰기가 실패하면 A4 — cc 사본을 기증자에게 되쓰고 홈을 다시 넣는다.
    @Test func failureAfterEmptyingWritesBackThenReinjects() async throws {
        let fx = try BorrowFixture(trash: trash)
        fx.records.failWrite(attempt: 5)
        let mechanism = fx.mechanism()
        await #expect(throws: BorrowMechanismError.recordWriteFailed) {
            _ = try await mechanism.apply(.borrow(lane: .cc, donor: fx.donor), spawn: fx.spawn)
        }
        #expect(try await !fx.hasOAuth(fx.donorSlot))

        await fx.keychain.resetSpawnCount()
        let effect = try await mechanism.rollback(.cc, spawn: fx.spawn)
        #expect(await fx.keychain.spawnCount == 7)
        #expect(effect.restoredGeneration == 5)
        #expect(try fx.generation() == 5)
        #expect(try await fx.access(fx.donorSlot) == "donor-acc")
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        #expect(fx.phase == .returning(.settle))
    }

    /// 비우기 전 재판독의 첫 번째가 어긋나도 재시도 한 번으로 예산 안에서 끝난다.
    @Test func emptyRecheckFirstMismatchStaysWithinBudget() async throws {
        let fx = try BorrowFixture(trash: trash)
        await fx.keychain.onRead(fx.donorSlot, occurrence: 2, .init(returning: Data(#"{"claudeAiOauth":{"other":1}}"#.utf8)))
        try await fx.borrow()
        #expect(await fx.keychain.spawnCount == 10)
        #expect(fx.phase == .borrowed(.settle))
    }

    /// 두 번 다 어긋나면 타입 없는 오류이고, 롤백은 A3 로 홈을 다시 넣는다.
    @Test func emptyRecheckTwiceMismatchedRollsBack() async throws {
        let fx = try BorrowFixture(trash: trash)
        let other = ScriptedBorrowKeychain.ReadHook(returning: Data(#"{"claudeAiOauth":{"other":1}}"#.utf8))
        await fx.keychain.onRead(fx.donorSlot, occurrence: 2, other)
        await fx.keychain.onRead(fx.donorSlot, occurrence: 3, other)
        let mechanism = fx.mechanism()
        await #expect(throws: BorrowMechanismError.injectionRecheckMismatch) {
            _ = try await mechanism.apply(.borrow(lane: .cc, donor: fx.donor), spawn: fx.spawn)
        }
        #expect(await fx.keychain.spawnCount <= 10)
        let effect = try await mechanism.rollback(.cc, spawn: fx.spawn)
        #expect(effect.restoredGeneration == Int(try fx.generation()))
        #expect(fx.phase == .returning(.settle))
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
    }

    /// 차용 한 바퀴 뒤 리바인드 메커니즘의 사용자 롤백은 레인 드리프트로 거부된다 — 차용이 세대를
    /// 앞으로 올렸으므로 리바인드 백업의 세대와 맞지 않는다.
    @Test func rebindRollbackAfterABorrowCycleIsRefusedAsDrift() async throws {
        let fx = try BorrowFixture(trash: trash)
        let rebind = KeychainRebindMechanism(env: fx.env, keychain: fx.keychain, liveSlots: [.cc: fx.liveSlot])
        _ = try await rebind.apply(.rebind(lane: .cc, targetSlug: "alt"), spawn: fx.spawn)
        #expect(try fx.generation() == 4)

        try await fx.borrow()
        fx.clock.advance(BorrowRecovery.settleSeconds)
        _ = try await fx.run(.unborrow(lane: .cc))
        #expect(try fx.binding()?.slug == "alt")
        #expect(try fx.generation() == 6)

        await #expect(throws: MutationFault.self) {
            _ = try await KeychainRebindMechanism(env: fx.env, keychain: fx.keychain, liveSlots: [.cc: fx.liveSlot])
                .rollback(.cc, spawn: fx.spawn)
        }
        do {
            _ = try await KeychainRebindMechanism(env: fx.env, keychain: fx.keychain, liveSlots: [.cc: fx.liveSlot])
                .rollback(.cc, spawn: fx.spawn)
        } catch let MutationFault.rollbackRefusedLaneDrifted(report) {
            #expect(report.liveLaneGeneration == 6 && report.expectedGenerationAfter == 4)
        }
    }

    // MARK: - 반환

    @Test func unborrowReturnsHomeWithinBudget() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        await fx.keychain.resetSpawnCount()

        let transition = try await fx.run(.unborrow(lane: .cc))
        #expect(transition.before == .borrowed(.settle) && transition.after == .returning(.settle))
        #expect(await fx.keychain.spawnCount == 8)
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        #expect(try await fx.access(fx.donorSlot) == "donor-acc")
        #expect(try fx.documentUuid() == "uuid-home")
        #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "work", generation: 5))
        try await fx.mechanism().verify(.unborrow(lane: .cc), spawn: fx.spawn)
    }

    /// 덮기 전 재판독의 첫 번째가 어긋나면(그사이 cc 가 갱신됨) 되쓰기를 한 번 더 하고 13 안에 끝난다.
    @Test func unborrowRecheckFirstMismatchStaysWithinBudget() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        await fx.keychain.resetSpawnCount()
        let refreshed = BorrowFixture.credential(access: "donor-acc-2", refresh: "donor-ref",
                                                 expiresAt: (BorrowFixture.epoch + 7_200) * 1000)
        let seen = await fx.keychain.reads(of: fx.liveSlot)
        await fx.keychain.onRead(fx.liveSlot, occurrence: seen + 2,
                                 .init(plant: [fx.liveSlot: Data(refreshed.utf8)]))

        _ = try await fx.run(.unborrow(lane: .cc))
        #expect(await fx.keychain.spawnCount == 13)
        #expect(try await fx.access(fx.donorSlot) == "donor-acc-2")
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
    }

    /// 라이브가 이미 파킹된 홈 사본이면(낡은 차용 기록의 반환) 기증자 슬롯에 쓰지 않고 분쟁으로 끝난다.
    @Test func unborrowWithHomeCopyLiveIsDisputedWithoutWritingDonor() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        await fx.keychain.plant(try #require(await fx.keychain.peek(fx.parkingSlot)), in: fx.liveSlot)
        let donorBytes = await fx.keychain.peek(fx.donorSlot)
        let keychainWrites = await fx.keychain.totalWriteAttempts
        let recordWrites = fx.records.writes.count

        await #expect(throws: MutationFault.borrowSlotDisputed(
            BorrowDisputeReport(lane: .cc, phase: .borrowed(.settle), slot: .lane))) {
            _ = try await fx.run(.unborrow(lane: .cc))
        }
        #expect(await fx.keychain.peek(fx.donorSlot) == donorBytes)
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites)
        #expect(fx.records.writes.count == recordWrites)
        #expect(fx.phase == .borrowed(.settle))
    }

    /// 차용 중 갱신된 기증자 grant 는 파킹 사본과 맞지 않으므로 오늘처럼 되쓰고 끝난다.
    @Test func unborrowWithDonorGrantRefreshedDuringBorrowStillWritesBack() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        let refreshed = BorrowFixture.credential(access: "donor-acc-3", refresh: "donor-ref-3",
                                                 expiresAt: (BorrowFixture.epoch + 7_200) * 1000)
        await fx.keychain.plant(Data(refreshed.utf8), in: fx.liveSlot)

        let transition = try await fx.run(.unborrow(lane: .cc))
        #expect(transition.after == .returning(.settle))
        #expect(try await fx.access(fx.donorSlot) == "donor-acc-3")
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
    }

    /// 반환 중 k 번째 쓰기가 실패하면 단계가 남고, 정숙 뒤 진행이 그 단계부터 이어 간다.
    @Test(arguments: [1, 2])
    func unborrowWriteFailureResumesThroughReconcile(k: Int) async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        let base = await fx.keychain.totalWriteAttempts
        await fx.keychain.failWrite(attempt: base + k)
        await fx.keychain.resetSpawnCount()
        await #expect(throws: BorrowMechanismError.self) { _ = try await fx.run(.unborrow(lane: .cc)) }
        #expect(await fx.keychain.spawnCount <= 13)
        #expect(fx.phase == (k == 1 ? .returning(.writeback) : .returning(.reinject)))

        // 정숙 창 안에서는 슬롯을 읽지 않는다.
        await fx.keychain.resetSpawnCount()
        let waiting = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(waiting.before == waiting.after)
        #expect(await fx.keychain.spawnCount == 0)

        fx.clock.advance(BorrowRecovery.quietSeconds)
        let resumed = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(resumed.after == .returning(.settle))
        #expect(await fx.keychain.spawnCount <= 13)
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        #expect(try await fx.access(fx.donorSlot) == "donor-acc")
        #expect(try fx.binding()?.slug == "work")
    }

    @Test func unborrowDispositionsByPhase() async throws {
        let fx = try BorrowFixture(trash: trash)
        let idle = try await fx.run(.unborrow(lane: .cc))
        #expect(idle.before == .none && idle.after == .none)

        fx.records.set(.valid(BorrowRecordTests.record(.intent(.inject))))
        await #expect(throws: MutationFault.borrowRefused(.recordBusy)) { _ = try await fx.run(.unborrow(lane: .cc)) }

        fx.records.set(.corrupt)
        await #expect(throws: MutationFault.borrowRefused(.recordCorrupt)) { _ = try await fx.run(.unborrow(lane: .cc)) }

        for stage in [BorrowPhase.Returning.settle, .publish] {
            fx.records.set(.valid(BorrowRecordTests.record(.returning(stage))))
            let held = try await fx.run(.unborrow(lane: .cc))
            #expect(held.before == .returning(stage) && held.after == .returning(stage))
        }
        #expect(await fx.keychain.spawnCount == 0)
    }

    /// 리바인드 계열 의도와 `observe` 는 이 메커니즘의 것이 아니다.
    @Test func rebindIntentsAreUnsupported() async throws {
        let fx = try BorrowFixture(trash: trash)
        #expect(throws: BorrowMechanismError.unsupportedIntent) { _ = try fx.mechanism().observe(.cc) }
        await #expect(throws: BorrowMechanismError.unsupportedIntent) {
            _ = try await fx.mechanism().apply(.rebind(lane: .cc, targetSlug: "alt"), spawn: fx.spawn)
        }
    }
}
