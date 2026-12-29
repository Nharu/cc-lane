import Foundation
import Testing
@testable import CCLaneKit

/// 차용 메커니즘 시험의 픽스처. 볼트·레인·기증자 디렉터리는 임시 디렉터리이고 키체인은
/// `ScriptedBorrowKeychain` 이다 — 로그인 키체인과 실제 설정 디렉터리에 닿는 경로가 없다.
///
/// 레인 `cc` 는 풀 계정 `work` 에 generation 3 으로 묶여 있고, 기증자는 인벤토리 계정 `u1` 이다. 풀에는
/// 리바인드 시험용 계정 `alt` 도 있다. `secondDonor` 를 켜면 다른 조직의 인벤토리 계정 `u2` 가 두 번째
/// 기증자로 더해진다.
struct BorrowFixture {
    static let epoch: Int64 = 1_790_420_000

    let root: URL
    let env: EngineEnv
    let donorDirectory: String
    /// 두 번째 기증자 `u2` 의 설정 디렉터리. `secondDonor` 를 켰을 때만 만들어진다.
    let secondDonorDirectory: String
    let keychain: ScriptedBorrowKeychain
    let records: InMemoryBorrowRecordStore
    let clock: TestEpochClock
    let publisher = FakeBorrowPublisher()
    /// 공유 점검이 기증자 디렉터리를 재는 센서스. 기본은 판정불가다.
    let census = FixtureBorrowCensus()
    let liveSlot = KeychainSlot(service: "Claude Code-credentials-d470192e", account: "tester")
    let donorSlot = KeychainSlot(service: "Claude Code-credentials-0d0n0r01", account: "tester")
    let secondDonorSlot = KeychainSlot(service: "Claude Code-credentials-0d0n0r02", account: "tester")
    private let hasSecondDonor: Bool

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

    static var secondDonorBlob: String {
        credential(access: "donor2-acc", refresh: "donor2-ref", expiresAt: (epoch + 3_600) * 1000)
    }

    init(trash: FixtureTrash, homeBlob: String = BorrowFixture.homeBlob, seedParking: Bool = true,
         secondDonor: Bool = false) throws {
        let fm = FileManager.default
        root = testTemporaryRoot.appendingPathComponent("cc-lane-borrow-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        let laneRoot = root.appendingPathComponent("lane-cc", isDirectory: true)
        let donorRoot = root.appendingPathComponent("donor-u1", isDirectory: true)
        let secondDonorRoot = root.appendingPathComponent("donor-u2", isDirectory: true)
        try fm.createDirectory(at: laneRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: donorRoot, withIntermediateDirectories: true)
        donorDirectory = donorRoot.path
        secondDonorDirectory = secondDonorRoot.path
        hasSecondDonor = secondDonor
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
        var secondRow = ""
        if secondDonor {
            try fm.createDirectory(at: secondDonorRoot, withIntermediateDirectories: true)
            try Data("""
                {"oauthAccount": {"accountUuid": "uuid-donor2", "emailAddress": "e@example.test"}, "userID": "user-e"}
                """.utf8).write(to: secondDonorRoot.appendingPathComponent(".claude.json"))
            secondRow = """
                ,
                  {"id": "u2", "config_dir": "\(secondDonorRoot.path)", "org_hash": "\(QuotaGroupMapTests.orgB.value)", "login": "ok"}
                """
        }

        let usage = """
            {"schema": "cc-lane-usage v1", "written_at_epoch": 1790416800, "publish_interval_s": 300, "accounts": [
              {"id": "u1", "config_dir": "\(donorRoot.path)", "org_hash": "\(QuotaGroupMapTests.orgA.value)", "login": "ok"},
              {"id": "work", "config_dir": "\(laneRoot.path)", "org_hash": "\(QuotaGroupMapTests.orgHome.value)", "login": "ok"}\(secondRow)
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
        if secondDonor {
            seed[secondDonorSlot] = Data(Self.secondDonorBlob.utf8)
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
        let accounts = [("u1", donorDirectory), ("work", laneDirectory)]
            + (hasSecondDonor ? [("u2", secondDonorDirectory)] : [])
        return accounts.compactMap { id, dir in
            guard case .object(let object)? = try? CanonJSON.parse(Data(InventoryFixture.account(id, dir).utf8))
            else { return nil }
            return InventoryAccount(object)
        }
    }

    var donor: BorrowDonor {
        BorrowDonor(id: "u1", configDir: donorDirectory, triggerWindow: .fiveHour, homeWindows: .unknown)
    }

    /// 두 번째 기증자. `secondDonor` 를 켠 픽스처에서만 차용할 수 있다.
    var secondDonor: BorrowDonor {
        BorrowDonor(id: "u2", configDir: secondDonorDirectory, triggerWindow: .fiveHour, homeWindows: .unknown)
    }

    /// `keychain` 을 주면 픽스처 키체인 대신 그것을 쓴다 — 쓰기 순간을 가로채는 시험이 픽스처 키체인을 감싸 넘긴다.
    func mechanism(credentialsSignal: LaneCredentialsSignal = .disabled,
                   approvalSignal: AccountMoveApprovalSignal = .disabled,
                   keychain: (any KeychainStore)? = nil) -> KeychainBorrowMechanism {
        let donorSlot = donorSlot
        let secondDonorSlot = secondDonorSlot
        let donorDirectory = donorDirectory
        let secondDonorDirectory = secondDonorDirectory
        let laneDirectory = laneDirectory
        let inventory = inventory
        let clock = clock
        return KeychainBorrowMechanism(
            env: env, keychain: keychain ?? self.keychain, liveSlots: [.cc: liveSlot],
            donorSlot: { dir in dir == secondDonorDirectory ? secondDonorSlot : donorSlot }, records: records,
            leases: RouterLeaseTable(leasesDirectory: root.appendingPathComponent("leases", isDirectory: true),
                                     probe: FakeProcessProbe(alive: [], starts: [:]), bootEpoch: { nil }),
            usageFile: root.appendingPathComponent("usage.json"), inventory: { inventory },
            identity: { dir in
                dir == donorDirectory ? QuotaGroupMapTests.orgA
                    : dir == secondDonorDirectory ? QuotaGroupMapTests.orgB
                    : dir == laneDirectory ? QuotaGroupMapTests.orgHome : nil
            },
            publisher: publisher, now: { clock.now }, nonce: { "0123456789abcdef0123456789abcdef" },
            census: census, credentialsSignal: credentialsSignal, approvalSignal: approvalSignal)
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
    func borrow(credentialsSignal: LaneCredentialsSignal = .disabled,
                approvalSignal: AccountMoveApprovalSignal = .disabled,
                keychain: (any KeychainStore)? = nil) async throws -> BorrowTransition {
        try await run(.borrow(lane: .cc, donor: donor), credentialsSignal: credentialsSignal,
                      approvalSignal: approvalSignal, keychain: keychain)
    }

    @discardableResult
    func run(_ intent: MutationIntent,
             credentialsSignal: LaneCredentialsSignal = .disabled,
             approvalSignal: AccountMoveApprovalSignal = .disabled,
             keychain: (any KeychainStore)? = nil) async throws -> BorrowTransition {
        guard case .borrowTransitioned(let transition) = try await mechanism(
            credentialsSignal: credentialsSignal, approvalSignal: approvalSignal, keychain: keychain)
            .apply(intent, spawn: spawn)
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

    /// `intent/park` 에서 철회로 끝나는 쓰기 전 거부.
    enum ParkWithdrawal: String, CaseIterable, Sendable {
        case keychainAccessDenied, outgoingTokenExpiring, donorIneligible, laneUnbound, shareGrantExpiring
    }

    /// 직전 `none` 기록의 기록 시각. 체류가 아직 돌고 있는 값이다.
    static let priorWrittenAt: Int64 = BorrowFixture.epoch - 600

    /// 사유마다 픽스처를 그 거부에 닿게 꾸미고 차용을 돌려, 던진 거부를 돌려준다.
    private func withdrawn(_ reason: ParkWithdrawal, prior: BorrowRecord?) async throws -> (BorrowFixture, BorrowRefusal) {
        let fx: BorrowFixture
        let refusal: BorrowRefusal
        var share = false
        switch reason {
        case .keychainAccessDenied:
            fx = try BorrowFixture(trash: trash)
            await fx.keychain.onRead(fx.liveSlot, occurrence: 1, .init(missing: true))
            refusal = .keychainAccessDenied
        case .outgoingTokenExpiring:
            fx = try BorrowFixture(trash: trash, homeBlob: BorrowFixture.credential(
                access: "home-acc", refresh: "home-ref", expiresAt: (BorrowFixture.epoch + 599) * 1000))
            refusal = .outgoingTokenExpiring
        case .donorIneligible:
            fx = try BorrowFixture(trash: trash)
            Self.pointDocument(URL(fileURLWithPath: fx.donorDirectory, isDirectory: true)
                .appendingPathComponent(".claude.json"), to: "uuid-home")
            refusal = .donorIneligible
        case .laneUnbound:
            fx = try BorrowFixture(trash: trash)
            Self.pointDocument(fx.documentURL, to: "")
            refusal = .laneUnbound
        case .shareGrantExpiring:
            fx = try BorrowFixture(trash: trash)
            let expiresAt = (BorrowFixture.epoch + BorrowPolicyConfig.shareStartMarginSeconds - 1) * 1000
            await fx.keychain.plant(Data(BorrowFixture.credential(access: "donor-acc", refresh: "donor-acc-ref",
                                                                  expiresAt: expiresAt).utf8), in: fx.donorSlot)
            refusal = .shareGrantExpiring
            share = true
        }
        if let prior { fx.records.set(.valid(prior)) }
        let donor = share ? BorrowDonor(id: "u1", configDir: fx.donorDirectory, triggerWindow: .fiveHour,
                                        homeWindows: .unknown, share: true) : fx.donor
        await #expect(throws: MutationFault.borrowRefused(refusal)) {
            _ = try await fx.run(.borrow(lane: .cc, donor: donor))
        }
        return (fx, refusal)
    }

    /// `intent/park` 의 다섯 철회는 되돌린 `none` 에 직전 기록 시각을 그대로 싣는다 — 레인을 건드리기 전에
    /// 끝난 시도라 체류를 다시 시작하지 않는다.
    @Test(arguments: ParkWithdrawal.allCases)
    func parkWithdrawalKeepsThePriorWrittenAt(_ reason: ParkWithdrawal) async throws {
        let prior = BorrowRecordTests.record(.none).revertedToNone(at: Self.priorWrittenAt)
        let (fx, _) = try await withdrawn(reason, prior: prior)
        #expect(fx.records.writes.map(\.phase) == [.intent(.admit), BorrowPhase.none])
        #expect(fx.records.writes.first?.writtenAtEpoch == BorrowFixture.epoch)
        guard case .valid(let last) = fx.records.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(last.phase == .none && last.writtenAtEpoch == Self.priorWrittenAt)
        #expect(await fx.keychain.totalWriteAttempts == 0)
    }

    /// 직전 기록이 없었으면 철회한 `none` 의 기록 시각은 0 이다.
    @Test(arguments: ParkWithdrawal.allCases)
    func parkWithdrawalWithoutAPriorRecordWritesZero(_ reason: ParkWithdrawal) async throws {
        let (fx, _) = try await withdrawn(reason, prior: nil)
        guard case .valid(let last) = fx.records.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(last.phase == .none && last.writtenAtEpoch == 0)
    }

    /// 되쓰기 가드가 반환 때 거부할 쌍.
    enum UnreturnablePair: String, CaseIterable, Sendable {
        /// 기증자 문서가 홈과 같은 계정 — 한 로그인 계정이 두 조직에 속한 경우.
        case sameAccount
        case donorWithoutAccount
        case laneWithoutAccount
    }

    /// 반환의 되쓰기 가드가 거부할 쌍은 차용 시작에서 거부한다. 키체인에 쓰지 않고 기록을 철회하며, 레인
    /// 문서·바인딩·홈 사본 슬롯은 그대로다.
    @Test(arguments: UnreturnablePair.allCases)
    func unreturnablePairsAreRefusedBeforeTheFirstWrite(_ pair: UnreturnablePair) async throws {
        let fx = try BorrowFixture(trash: trash)
        let donorDocument = URL(fileURLWithPath: fx.donorDirectory, isDirectory: true)
            .appendingPathComponent(".claude.json")
        let refusal: BorrowRefusal
        switch pair {
        case .sameAccount:
            Self.pointDocument(donorDocument, to: "uuid-home")
            refusal = .donorIneligible
        case .donorWithoutAccount:
            Self.pointDocument(donorDocument, to: "")
            refusal = .donorIneligible
        case .laneWithoutAccount:
            Self.pointDocument(fx.documentURL, to: "")
            refusal = .laneUnbound
        }
        let laneDocument = try Data(contentsOf: fx.documentURL)
        let parked = await fx.keychain.peek(fx.parkingSlot)

        await #expect(throws: MutationFault.borrowRefused(refusal)) { try await fx.borrow() }
        #expect(fx.records.writes.map(\.phase) == [.intent(.admit), BorrowPhase.none])
        #expect(await fx.keychain.totalWriteAttempts == 0)
        #expect(try Data(contentsOf: fx.documentURL) == laneDocument)
        #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "work", generation: 3))
        #expect(await fx.keychain.peek(fx.parkingSlot) == parked)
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

    // MARK: - 회전된 홈 grant 의 정착

    /// 레인 CLI 가 갱신한 홈 grant — 두 토큰이 모두 새 값이고 만료는 미래이며, 레인 고유 키를 그대로 둔다.
    private static func rotated(_ access: String = "home-acc-R", _ refresh: String = "home-ref-R",
                                in seconds: Int64 = 28_800, mcp: String = "lane-mcp-2") -> Data {
        Data(BorrowFixture.credential(access: access, refresh: refresh,
                                      expiresAt: (BorrowFixture.epoch + seconds) * 1000,
                                      extra: #","mcpOAuth":{"srv":{"token":"\#(mcp)"}}"#).utf8)
    }

    /// 레인 CLI 가 회전시킨 기증자 계보 grant.
    private static let donorRotated = Data(BorrowFixture.credential(
        access: "donor-acc-9", refresh: "donor-ref-9", expiresAt: (BorrowFixture.epoch + 28_800) * 1000).utf8)

    private static let stranger = Data(BorrowFixture.credential(
        access: "other-acc", refresh: "other-ref", expiresAt: (BorrowFixture.epoch + 28_800) * 1000).utf8)

    private static func disputed(_ phase: BorrowPhase) -> MutationFault {
        .borrowSlotDisputed(BorrowDisputeReport(lane: .cc, phase: phase, slot: .lane))
    }

    /// 레인 문서의 계정 uuid 를 바꾼다. 나머지 키는 그대로다.
    private static func pointDocument(_ url: URL, to uuid: String) {
        guard var document = try? LaneDocumentIO.read(url) else { return }
        var account = JSONObject()
        account.set("accountUuid", .mint(uuid))
        document.set("oauthAccount", .object(account))
        try? LaneDocumentIO.write(document, to: url)
    }

    /// 차용과 반환을 마치고 레인 슬롯에 `blob` 을 심은 뒤 정착 기한을 넘긴다. 기록은 `returning/settle` 이다.
    private func returned(_ fx: BorrowFixture, planting blob: Data = rotated()) async throws {
        try await fx.borrow()
        _ = try await fx.run(.unborrow(lane: .cc))
        await fx.keychain.plant(blob, in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.settleSeconds)
    }

    /// U1 — 회전된 홈은 볼트 홈 슬롯을 갱신하고 `none` 으로 내려오며, 다음 차용은 회전된 grant 를 파킹한다.
    @Test func rotatedHomeSettlesToNoneAndTheNextBorrowParksIt() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await returned(fx)
        let donorBytes = await fx.keychain.peek(fx.donorSlot)
        await fx.keychain.resetSpawnCount()

        let settled = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(settled.after == .returning(.publish))
        // 읽기 셋, 볼트 쓰기 하나(저장과 되읽기), cc 재확인 읽기 하나.
        #expect(await fx.keychain.spawnCount == 6)
        #expect(try await fx.access(fx.parkingSlot) == "home-acc-R")
        // 파킹 블롭의 OAuth 밖 키는 파킹 때의 것이고, 레인의 새 레인 고유 키는 볼트로 가지 않는다.
        let parked = try RebindFixture.object(String(decoding: try #require(await fx.keychain.peek(fx.parkingSlot)),
                                                     as: UTF8.self))
        #expect(RebindFixture.string(parked, "mcpOAuth", "srv", "token") == "lane-mcp")
        #expect(await fx.keychain.peek(fx.donorSlot) == donorBytes)

        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == BorrowPhase.none)
        #expect(fx.publisher.publishCount == 1)
        let again = try await fx.borrow()
        #expect(again.after == .borrowed(.settle))
        #expect(try await fx.access(fx.parkingSlot) == "home-acc-R")
        #expect(try await fx.access(fx.liveSlot) == "donor-acc")
    }

    /// U2(나) — 새 빌드 이전에 묶인 기록은 기록 시각을 기준으로 판정되어, 기증자 만료 뒤에도 풀린다.
    /// 지금을 기준으로 했다면 기증자 슬롯이 이미 만료돼 분쟁인 칸이다.
    @Test func boundRecordIsReleasedFromItsWrittenTime() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await returned(fx)
        guard case .valid(let record) = fx.records.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(record.writtenAtEpoch == BorrowFixture.epoch && record.attempt == 0)
        fx.clock.set(BorrowFixture.epoch + 7_200)
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.publish))
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == BorrowPhase.none)
    }

    /// U2(다) — 기록 시각에 기증자 grant 가 여유 안에 만료되던 기록은 분쟁이고 쓰지 않는다. 기증자 레인이
    /// 새 grant 를 받으면 다음 판정이 푼다.
    @Test func boundRecordWithAnExpiringDonorWaitsForTheDonorLane() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        fx.clock.advance(3_300)
        _ = try await fx.run(.unborrow(lane: .cc))
        await fx.keychain.plant(Self.rotated(), in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.settleSeconds)
        let keychainWrites = await fx.keychain.totalWriteAttempts
        let recordWrites = fx.records.writeAttempts
        await #expect(throws: Self.disputed(.returning(.settle))) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites)
        #expect(fx.records.writeAttempts == recordWrites)

        await fx.keychain.plant(Data(BorrowFixture.credential(
            access: "donor-acc-N", refresh: "donor-ref-N", expiresAt: (BorrowFixture.epoch + 40_000) * 1000).utf8),
                                in: fx.donorSlot)
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.publish))
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == BorrowPhase.none)
    }

    enum ForeignCase: String, CaseIterable, Sendable {
        case otherAccount, emptyUuid, documentMissing, documentUnparsable, documentMovesBetweenReads
    }

    /// U3 — 홈 문서를 증명하지 못하면 회전된 grant 도 분쟁이고, 단계·슬롯·파킹 사본이 그대로다.
    @Test(arguments: ForeignCase.allCases)
    func foreignGrantAfterReturnIsADisputeWritingNothing(_ kind: ForeignCase) async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        _ = try await fx.run(.unborrow(lane: .cc))
        let url = fx.documentURL
        switch kind {
        case .otherAccount:
            Self.pointDocument(url, to: "uuid-other")
            await fx.keychain.plant(Self.stranger, in: fx.liveSlot)
        case .emptyUuid:
            Self.pointDocument(url, to: "")
            await fx.keychain.plant(Self.rotated(), in: fx.liveSlot)
        case .documentMissing:
            try FileManager.default.removeItem(at: url)
            await fx.keychain.plant(Self.rotated(), in: fx.liveSlot)
        case .documentUnparsable:
            try Data("{".utf8).write(to: url)
            await fx.keychain.plant(Self.rotated(), in: fx.liveSlot)
        case .documentMovesBetweenReads:
            await fx.keychain.plant(Self.rotated(), in: fx.liveSlot)
            let seen = await fx.keychain.reads(of: fx.liveSlot)
            await fx.keychain.onRead(fx.liveSlot, occurrence: seen + 1,
                                     .init(run: { Self.pointDocument(url, to: "uuid-other") }))
        }
        fx.clock.advance(BorrowRecovery.settleSeconds)
        let parked = await fx.keychain.peek(fx.parkingSlot)
        let keychainWrites = await fx.keychain.totalWriteAttempts
        let recordWrites = fx.records.writeAttempts

        await #expect(throws: Self.disputed(.returning(.settle))) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }
        #expect(fx.phase == .returning(.settle))
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites)
        #expect(fx.records.writeAttempts == recordWrites)
        #expect(await fx.keychain.peek(fx.parkingSlot) == parked)
    }

    /// U4(나) — 기록 시각에 여유 안에 만료되던 기증자 뒤의 기증자 계보 grant 는 분쟁이고, 하루가 지나도 그렇다.
    @Test func donorLineageGrantStaysADisputeHoweverLongItWaits() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        fx.clock.advance(3_300)
        _ = try await fx.run(.unborrow(lane: .cc))
        #expect(try fx.documentUuid() == "uuid-home")
        await fx.keychain.plant(Self.donorRotated, in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.settleSeconds)
        await #expect(throws: Self.disputed(.returning(.settle))) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }
        fx.clock.advance(86_400)
        await #expect(throws: Self.disputed(.returning(.settle))) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }
        #expect(fx.phase == .returning(.settle))
    }

    /// 기증자 정숙으로 막힌 기증자 계보 grant 는 기증자 레인이 같은 리프레시 토큰으로 갱신해 기증자 슬롯이
    /// 바뀌어도 홈으로 풀리지 않는다 — 새 기증자 슬롯과 같은 grant 라 되쓰기로 가고 볼트 홈 슬롯은 그대로다.
    @Test func donorLineageGrantIsNotReleasedByADonorLaneRefresh() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        fx.clock.advance(3_300)
        _ = try await fx.run(.unborrow(lane: .cc))
        await fx.keychain.plant(Self.donorRotated, in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.settleSeconds)
        await #expect(throws: Self.disputed(.returning(.settle))) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }

        await fx.keychain.plant(Data(BorrowFixture.credential(
            access: "donor-acc-10", refresh: "donor-ref-9", expiresAt: (BorrowFixture.epoch + 40_000) * 1000).utf8),
                                in: fx.donorSlot)
        let parked = await fx.keychain.peek(fx.parkingSlot)
        let settled = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(settled.after == .returning(.writeback))
        #expect(await fx.keychain.peek(fx.parkingSlot) == parked)
        #expect(fx.publisher.publishCount == 0)
    }

    /// U5(가) — 홈 문서 뒤의 회전된 홈은 기증자 슬롯에 되쓰지 않는다.
    @Test func writeBackRefusesARotatedHomeBehindAHomeDocument() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        Self.pointDocument(fx.documentURL, to: "uuid-home")
        await fx.keychain.plant(Self.rotated(), in: fx.liveSlot)
        let donorBytes = await fx.keychain.peek(fx.donorSlot)
        let keychainWrites = await fx.keychain.totalWriteAttempts
        await #expect(throws: Self.disputed(.borrowed(.settle))) { _ = try await fx.run(.unborrow(lane: .cc)) }
        #expect(await fx.keychain.peek(fx.donorSlot) == donorBytes)
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites)
    }

    /// U5(나) — 다른 계정 문서와 낯선 grant 도 되쓰지 않는다.
    @Test func writeBackRefusesAStrangerBehindAnotherAccount() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        Self.pointDocument(fx.documentURL, to: "uuid-other")
        await fx.keychain.plant(Self.stranger, in: fx.liveSlot)
        let donorBytes = await fx.keychain.peek(fx.donorSlot)
        await #expect(throws: Self.disputed(.borrowed(.settle))) { _ = try await fx.run(.unborrow(lane: .cc)) }
        #expect(await fx.keychain.peek(fx.donorSlot) == donorBytes)
    }

    /// U5(라) — 정착이 부른 재시도는 문서가 홈이고 cc 가 기증자 슬롯과 같은 grant 라 되쓴다. (다) 는
    /// 위 `unborrowWithDonorGrantRefreshedDuringBorrowStillWritesBack` 이 고정한다.
    @Test func settleRetryWritesBackBehindAHomeDocument() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await returned(fx, planting: Data(BorrowFixture.donorBlob.utf8))
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.writeback))
        #expect(try fx.documentUuid() == "uuid-home")
        fx.clock.advance(BorrowRecovery.quietSeconds)
        let keychainWrites = await fx.keychain.totalWriteAttempts
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.settle))
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites + 2)
        #expect(try await fx.access(fx.donorSlot) == "donor-acc")
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
    }

    /// U6(가) — 문서가 홈인 `returning/reinject` 에 멈춘 뒤 회전된 홈이면 정착 → 발행 → `none`.
    @Test func resumedReinjectWithARotatedHomeSettles() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        fx.records.failWrite(attempt: 8)
        await #expect(throws: BorrowMechanismError.recordWriteFailed) { _ = try await fx.run(.unborrow(lane: .cc)) }
        #expect(fx.phase == .returning(.reinject))
        #expect(try fx.documentUuid() == "uuid-home")
        await fx.keychain.plant(Self.rotated(), in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.quietSeconds)
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.settle))
        #expect(try fx.binding()?.slug == "work")
        fx.clock.advance(BorrowRecovery.settleSeconds)
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.publish))
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == BorrowPhase.none)
    }

    /// U6(나) — 문서가 아직 기증자인 `returning/reinject` 에서 회전된 홈은 분쟁이다.
    @Test func resumedReinjectBehindADonorDocumentIsADispute() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        let base = await fx.keychain.totalWriteAttempts
        await fx.keychain.failWrite(attempt: base + 2)
        await #expect(throws: BorrowMechanismError.self) { _ = try await fx.run(.unborrow(lane: .cc)) }
        #expect(fx.phase == .returning(.reinject))
        #expect(try fx.documentUuid() == "uuid-donor")
        await fx.keychain.plant(Self.rotated(), in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.quietSeconds)
        let keychainWrites = await fx.keychain.totalWriteAttempts
        let recordWrites = fx.records.writeAttempts
        await #expect(throws: Self.disputed(.returning(.reinject))) {
            _ = try await fx.run(.reconcileBorrow(lane: .cc))
        }
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites)
        #expect(fx.records.writeAttempts == recordWrites)
    }

    /// U6(다) — 중단 `intent/inject` 는 회전을 인정하지 않는다. 회전된 홈도, 기증자 grant 뒤의 회전된
    /// 기증자 갱신본도 분쟁이고 쓰지 않는다.
    @Test func abortedInjectWithARotatedGrantIsADispute() async throws {
        let fx = try BorrowFixture(trash: trash)
        await fx.keychain.failWrite(attempt: 2)
        await #expect(throws: (any Error).self) { try await fx.borrow() }
        #expect(fx.phase == .intent(.inject))
        fx.clock.advance(BorrowRecovery.quietSeconds)
        let keychainWrites = await fx.keychain.totalWriteAttempts
        let recordWrites = fx.records.writeAttempts

        await fx.keychain.plant(Self.rotated(), in: fx.liveSlot)
        await #expect(throws: Self.disputed(.intent(.inject))) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }

        await fx.keychain.plant(Data(BorrowFixture.donorBlob.utf8), in: fx.liveSlot)
        await fx.keychain.plant(Self.donorRotated, in: fx.donorSlot)
        await #expect(throws: Self.disputed(.intent(.inject))) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites)
        #expect(fx.records.writeAttempts == recordWrites)
        #expect(fx.phase == .intent(.inject))
    }

    /// U7 — 홈 문서 뒤의 회전된 cc 는 분쟁이다.
    @Test func borrowedSettleWithARotatedHomeBehindAHomeDocumentIsADispute() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        Self.pointDocument(fx.documentURL, to: "uuid-home")
        await fx.keychain.plant(Self.rotated(), in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.settleSeconds)
        await #expect(throws: Self.disputed(.borrowed(.settle))) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }
        #expect(fx.phase == .borrowed(.settle))
    }

    /// U7 — 기증자 문서 뒤의 갱신된 기증자 grant 는 `steady` 이고, 판정은 키체인 세 번을 읽는다.
    @Test func borrowedSettleWithARefreshedDonorSteadies() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        await fx.keychain.plant(Data(BorrowFixture.credential(
            access: "donor-acc-2", refresh: "donor-ref", expiresAt: (BorrowFixture.epoch + 7_200) * 1000).utf8),
                                in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.settleSeconds)
        await fx.keychain.resetSpawnCount()
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .borrowed(.steady))
        #expect(await fx.keychain.spawnCount == 3)
    }

    /// U7 — 홈과 기증자가 같은 계정이면 문서가 계보를 말하지 못하므로, cc 가 홈 사본과 같은 grant 가
    /// 아닌 한 `steady` 다.
    @Test func borrowedSettleWithAliasedAccountsSteadies() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        try fx.store.captureAndSave(from: RebindFixture.object(
            #"{"oauthAccount":{"accountUuid":"uuid-home","emailAddress":"h@example.test"},"userID":"user-h"}"#),
            slug: RebindFixture.slug("u1"))
        Self.pointDocument(fx.documentURL, to: "uuid-home")
        fx.clock.advance(BorrowRecovery.settleSeconds)
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .borrowed(.steady))
    }

    /// U8(가) — 발행 기록 쓰기가 실패하면 볼트는 이미 갱신됐으므로 다음 판정은 두 번째 볼트 쓰기 없이
    /// 키체인 세 번만 읽고 발행한다.
    @Test func publishRecordFailureRetriesWithoutASecondParkingWrite() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await returned(fx)
        fx.records.failWrite(attempt: 9)
        await #expect(throws: BorrowMechanismError.recordWriteFailed) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }
        #expect(fx.phase == .returning(.settle))
        #expect(try await fx.access(fx.parkingSlot) == "home-acc-R")

        let keychainWrites = await fx.keychain.totalWriteAttempts
        await fx.keychain.resetSpawnCount()
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.publish))
        #expect(await fx.keychain.spawnCount == 3)
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites)
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == BorrowPhase.none)
    }

    /// U8(나) — 볼트 쓰기 직후 cc 가 다시 회전하면 단계를 유지하는 단계 실패이고, 다음 판정은 갱신된 홈
    /// 사본을 기준으로 수렴한다.
    @Test func rotationDuringTheParkingWriteKeepsThePhaseThenConverges() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await returned(fx)
        let seen = await fx.keychain.reads(of: fx.liveSlot)
        await fx.keychain.onRead(fx.liveSlot, occurrence: seen + 2,
                                 .init(plant: [fx.liveSlot: Self.rotated("home-acc-S", "home-ref-S", in: 30_000)]))
        await #expect(throws: MutationFault.borrowStepFailed(.recheckMismatch)) {
            _ = try await fx.run(.reconcileBorrow(lane: .cc))
        }
        #expect(fx.phase == .returning(.settle))
        #expect(try await fx.access(fx.parkingSlot) == "home-acc-R")

        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.publish))
        #expect(try await fx.access(fx.parkingSlot) == "home-acc-S")
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == BorrowPhase.none)
    }

    // MARK: - 재주입의 갱신 잠금

    private static let lockHeld = MutationFault.borrowStepFailed(.step(.other("레인 CLI 갱신 잠금이 쥐어져 있다")))

    enum HeldLock: String, CaseIterable, Sendable { case fresh, legacy }

    /// 레인 CLI 갱신 잠금의 두 자리 — 레인 설정 디렉터리 안의 새 잠금과, 그 실경로 뒤에 `.lock` 을 붙인
    /// 옛 잠금. 옛 잠금은 픽스처 루트 안, 레인 디렉터리 옆에 생긴다.
    private static func refreshLocks(_ fx: BorrowFixture) -> (fresh: URL, legacy: URL) {
        let fresh = URL(fileURLWithPath: fx.laneDirectory, isDirectory: true).appendingPathComponent(".oauth_refresh.lock")
        let real = realpath(fx.laneDirectory, nil).map { pointer -> String in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? fx.laneDirectory
        return (fresh, URL(fileURLWithPath: real + ".lock"))
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// 재주입이 갱신 잠금을 쥐려는 네 진입.
    enum LockedEntry: String, CaseIterable, Sendable {
        /// `borrowed/settle` 에서 시작하는 반환.
        case returnStart
        /// 레인 쓰기가 실패해 `returning/reinject` 에 남은 반환의 재개.
        case resume
        /// 기증자 슬롯을 비우기 전에 멈춘 `intent/inject` — 중단 표의 `reinjectHome`.
        case abortInject
        /// 기증자 슬롯을 비운 뒤 멈춘 `intent/empty` — 중단 표의 `writeBackThenReinject`.
        case abortEmpty
    }

    /// 진입의 기록을 만든다. 반환 시작이 아니면 정숙 창을 넘겨 다음 진행이 판독하게 한다.
    private func enter(_ entry: LockedEntry, _ fx: BorrowFixture) async throws {
        switch entry {
        case .returnStart:
            try await fx.borrow()
        case .resume:
            try await fx.borrow()
            let base = await fx.keychain.totalWriteAttempts
            await fx.keychain.failWrite(attempt: base + 2)
            await #expect(throws: BorrowMechanismError.self) { _ = try await fx.run(.unborrow(lane: .cc)) }
            #expect(fx.phase == .returning(.reinject))
        case .abortInject:
            fx.records.failWrite(attempt: 4)
            await #expect(throws: BorrowMechanismError.recordWriteFailed) { try await fx.borrow() }
            #expect(fx.phase == .intent(.inject))
        case .abortEmpty:
            fx.records.failWrite(attempt: 5)
            await #expect(throws: BorrowMechanismError.recordWriteFailed) { try await fx.borrow() }
            #expect(fx.phase == .intent(.empty))
        }
        if entry != .returnStart { fx.clock.advance(BorrowRecovery.quietSeconds) }
    }

    /// 진입을 한 번 진행한다 — 반환 시작은 `unborrow`, 나머지는 `reconcileBorrow` 다.
    private func advance(_ entry: LockedEntry, _ fx: BorrowFixture) async throws -> BorrowTransition {
        try await fx.run(entry == .returnStart ? .unborrow(lane: .cc) : .reconcileBorrow(lane: .cc))
    }

    private static func writtenAt(_ fx: BorrowFixture) -> Int64? {
        guard case .valid(let record) = fx.records.read() else { return nil }
        return record.writtenAtEpoch
    }

    /// U12(가)(나) — 잠금 하나가 이미 쥐어져 있으면 네 진입 모두 키체인에 아무것도 쓰지 않고 단계 실패로
    /// 끝나며, 기록은 `returning/writeback` 에 놓인다. 미리 있던 잠금은 그대로이고 이 쪽이 잡은 잠금은
    /// 풀려 있다. 이미 그 단계인 기록에서 다시 막히면 기록을 쓰지 않아 기록 시각이 그대로다. 잠금이
    /// 치워지면 다음 진행이 되쓰기부터 다시 해 재주입을 마치고 정착으로 간다.
    @Test(arguments: LockedEntry.allCases, HeldLock.allCases)
    func heldRefreshLockLeavesTheRecordAtWritebackWithoutWriting(_ entry: LockedEntry,
                                                                 _ held: HeldLock) async throws {
        let fx = try BorrowFixture(trash: trash)
        try await enter(entry, fx)
        let locks = Self.refreshLocks(fx)
        let planted = held == .fresh ? locks.fresh : locks.legacy
        try FileManager.default.createDirectory(at: planted, withIntermediateDirectories: false)
        let laneBytes = await fx.keychain.peek(fx.liveSlot)
        let donorBytes = await fx.keychain.peek(fx.donorSlot)
        let keychainWrites = await fx.keychain.totalWriteAttempts

        await #expect(throws: Self.lockHeld) { _ = try await advance(entry, fx) }
        #expect(fx.phase == .returning(.writeback))
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites)
        #expect(await fx.keychain.peek(fx.liveSlot) == laneBytes)
        #expect(await fx.keychain.peek(fx.donorSlot) == donorBytes)
        #expect(try fx.documentUuid() == "uuid-donor")
        #expect(Self.exists(planted))
        #expect(held == .fresh || !Self.exists(locks.fresh))

        fx.clock.advance(BorrowRecovery.quietSeconds)
        let recordWrites = fx.records.writeAttempts
        let stamped = Self.writtenAt(fx)
        await #expect(throws: Self.lockHeld) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }
        #expect(fx.records.writeAttempts == recordWrites)
        #expect(Self.writtenAt(fx) == stamped)
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites)

        try FileManager.default.removeItem(at: planted)
        fx.clock.advance(BorrowRecovery.quietSeconds)
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.settle))
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        #expect(try await fx.access(fx.donorSlot) == "donor-acc")
        #expect(try fx.documentUuid() == "uuid-home")
        #expect(!Self.exists(locks.fresh) && !Self.exists(locks.legacy))
    }

    /// U12(바) — 잠금이 쥐어진 동안 레인 CLI 가 회전된 기증자 grant 를 레인 슬롯에 저장해도, 잠금이
    /// 치워진 뒤의 진행은 그것을 기증자 슬롯에 되쓰고 홈을 다시 넣어 분쟁 없이 `none` 까지 간다.
    @Test(arguments: LockedEntry.allCases)
    func donorRotationWhileTheLockIsHeldIsWrittenBackThenSettles(_ entry: LockedEntry) async throws {
        let fx = try BorrowFixture(trash: trash)
        try await enter(entry, fx)
        let locks = Self.refreshLocks(fx)
        try FileManager.default.createDirectory(at: locks.fresh, withIntermediateDirectories: false)
        await #expect(throws: Self.lockHeld) { _ = try await advance(entry, fx) }
        #expect(fx.phase == .returning(.writeback))

        await fx.keychain.plant(Self.donorRotated, in: fx.liveSlot)
        try FileManager.default.removeItem(at: locks.fresh)
        fx.clock.advance(BorrowRecovery.quietSeconds)
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.settle))
        #expect(try await fx.access(fx.donorSlot) == "donor-acc-9")
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        fx.clock.advance(BorrowRecovery.settleSeconds)
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.publish))
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == BorrowPhase.none)
        #expect(try await fx.access(fx.donorSlot) == "donor-acc-9")
        #expect(!Self.exists(locks.fresh) && !Self.exists(locks.legacy))
    }

    /// U12(바) — 레인 문서가 아직 홈인 `intent/inject`(차용 정방향이 레인 슬롯만 쓰고 멈춘 경우)에서 같은
    /// 순서는 되쓰기 가드를 지나지 못해 분쟁이고, 기증자 슬롯에 쓰지 않는다.
    @Test func donorRotationBehindAHomeDocumentAfterAHeldLockIsADispute() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await enter(.abortInject, fx)
        Self.pointDocument(fx.documentURL, to: "uuid-home")
        let locks = Self.refreshLocks(fx)
        try FileManager.default.createDirectory(at: locks.fresh, withIntermediateDirectories: false)
        await #expect(throws: Self.lockHeld) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }
        #expect(fx.phase == .returning(.writeback))

        await fx.keychain.plant(Self.donorRotated, in: fx.liveSlot)
        try FileManager.default.removeItem(at: locks.fresh)
        fx.clock.advance(BorrowRecovery.quietSeconds)
        let donorBytes = await fx.keychain.peek(fx.donorSlot)
        let donorWrites = await fx.keychain.writtenSlots.filter { $0 == fx.donorSlot }.count
        await #expect(throws: Self.disputed(.returning(.writeback))) {
            _ = try await fx.run(.reconcileBorrow(lane: .cc))
        }
        #expect(await fx.keychain.writtenSlots.filter { $0 == fx.donorSlot }.count == donorWrites)
        #expect(await fx.keychain.peek(fx.donorSlot) == donorBytes)
        #expect(!Self.exists(locks.fresh) && !Self.exists(locks.legacy))
    }

    /// U12(다) — 성공한 재주입 뒤에도, 레인 쓰기가 실패한 재주입 뒤에도, 잠금 안의 분쟁 뒤에도 잠금 두
    /// 디렉터리가 남지 않는다.
    @Test func refreshLocksAreReleasedAfterSuccessAndAfterAFailedLaneWrite() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        #expect(try await fx.run(.unborrow(lane: .cc)).after == .returning(.settle))
        let locks = Self.refreshLocks(fx)
        #expect(!Self.exists(locks.fresh) && !Self.exists(locks.legacy))

        let failing = try BorrowFixture(trash: trash)
        try await failing.borrow()
        let base = await failing.keychain.totalWriteAttempts
        await failing.keychain.failWrite(attempt: base + 2)
        await #expect(throws: BorrowMechanismError.self) { _ = try await failing.run(.unborrow(lane: .cc)) }
        #expect(failing.phase == .returning(.reinject))
        let failingLocks = Self.refreshLocks(failing)
        #expect(!Self.exists(failingLocks.fresh) && !Self.exists(failingLocks.legacy))

        let disputed = try BorrowFixture(trash: trash)
        try await disputed.borrow()
        await disputed.keychain.plant(try #require(await disputed.keychain.peek(disputed.parkingSlot)),
                                      in: disputed.liveSlot)
        await #expect(throws: Self.disputed(.borrowed(.settle))) { _ = try await disputed.run(.unborrow(lane: .cc)) }
        let disputedLocks = Self.refreshLocks(disputed)
        #expect(!Self.exists(disputedLocks.fresh) && !Self.exists(disputedLocks.legacy))
    }

    /// U12(마) — 잠금은 파일 연산이라 `security` 실행을 더하지 않는다. 잠금에 막힌 반환은 홈 사본 판독
    /// 하나만 띄운다 — 되쓰기의 판독과 쓰기부터 잠금 안이다.
    @Test func refreshLockAddsNoKeychainSpawn() async throws {
        let open = try BorrowFixture(trash: trash)
        try await open.borrow()
        await open.keychain.resetSpawnCount()
        _ = try await open.run(.unborrow(lane: .cc))
        #expect(await open.keychain.spawnCount == 8)

        let locked = try BorrowFixture(trash: trash)
        try await locked.borrow()
        try FileManager.default.createDirectory(at: Self.refreshLocks(locked).fresh, withIntermediateDirectories: false)
        await locked.keychain.resetSpawnCount()
        await #expect(throws: Self.lockHeld) { _ = try await locked.run(.unborrow(lane: .cc)) }
        #expect(await locked.keychain.spawnCount == 1)
    }

    /// 차용의 주입부터 기증자 슬롯 비우기까지는 레인 갱신 잠금 안이다. 잠금 하나가 이미 쥐어져 있으면 레인과
    /// 기증자 슬롯에 쓰지 않고 단계 실패로 끝나며, 기록은 주입 전 자리(`intent/park`)에 남는다.
    @Test(arguments: HeldLock.allCases)
    func borrowStopsBeforeInjectingWhenTheLaneRefreshLockIsHeld(_ held: HeldLock) async throws {
        let fx = try BorrowFixture(trash: trash)
        let locks = Self.refreshLocks(fx)
        let planted = held == .fresh ? locks.fresh : locks.legacy
        try FileManager.default.createDirectory(at: planted, withIntermediateDirectories: false)
        let laneBytes = await fx.keychain.peek(fx.liveSlot)
        let donorBytes = await fx.keychain.peek(fx.donorSlot)

        await #expect(throws: Self.lockHeld) { try await fx.borrow() }
        #expect(fx.phase == .intent(.park))
        #expect(await fx.keychain.peek(fx.liveSlot) == laneBytes)
        #expect(await fx.keychain.peek(fx.donorSlot) == donorBytes)
        #expect(Self.exists(planted))
        #expect(held == .fresh || !Self.exists(locks.fresh))
    }

    // MARK: - 갱신 잠금의 보유자 표지와 회수

    /// 잠금 안의 판독 훅이 읽은 표지들.
    private final class MarkLog: @unchecked Sendable {
        private let lock = NSLock()
        private var marks: [String?] = []
        func append(_ mark: String?) { lock.lock(); marks.append(mark); lock.unlock() }
        var all: [String?] { lock.lock(); defer { lock.unlock() }; return marks }
    }

    private static func holderMark(_ url: URL) -> String? {
        var buffer = [UInt8](repeating: 0, count: 64)
        let size = getxattr(url.path, ConfigDirRefreshLock.lockHolderAttribute, &buffer, buffer.count, 0,
                            XATTR_NOFOLLOW)
        guard size > 0 else { return nil }
        return String(decoding: buffer.prefix(size), as: UTF8.self)
    }

    /// 표지를 단 잠금 디렉터리를 미리 만든다 — 그 보유자가 쥔 채 남긴 잠금이다.
    private static func plantLock(_ url: URL, holder: String) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let value = Array(holder.utf8)
        #expect(setxattr(url.path, ConfigDirRefreshLock.lockHolderAttribute, value, value.count, 0,
                         XATTR_NOFOLLOW) == 0)
    }

    private static func ownStart() throws -> Int64 {
        try #require(SystemProcessProbe().startEpochSecond(of: getpid()))
    }

    /// 쥔 동안 두 잠금 디렉터리 모두 이 프로세스의 pid 와 시작 시각을 표지로 지닌다.
    @Test func heldRefreshLocksCarryThisProcessAsHolder() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        let locks = Self.refreshLocks(fx)
        let log = MarkLog()
        let seen = await fx.keychain.reads(of: fx.liveSlot)
        await fx.keychain.onRead(fx.liveSlot, occurrence: seen + 1, .init(run: {
            log.append(Self.holderMark(locks.fresh))
            log.append(Self.holderMark(locks.legacy))
        }))
        #expect(try await fx.run(.unborrow(lane: .cc)).after == .returning(.settle))
        let own = "\(getpid()) \(try Self.ownStart())"
        #expect(log.all == [own, own])
        #expect(!Self.exists(locks.fresh) && !Self.exists(locks.legacy))
    }

    /// 보유자가 죽은 cc-lane 의 잠금(같은 pid 지만 시작 시각이 다른 재사용)은 다음 보유 직전에 회수되고
    /// 반환이 끝난다.
    @Test(arguments: HeldLock.allCases)
    func aDeadHoldersRefreshLockIsReclaimed(_ held: HeldLock) async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        let locks = Self.refreshLocks(fx)
        try Self.plantLock(held == .fresh ? locks.fresh : locks.legacy,
                           holder: "\(getpid()) \(try Self.ownStart() - 1)")

        #expect(try await fx.run(.unborrow(lane: .cc)).after == .returning(.settle))
        #expect(try fx.binding()?.slug == "work")
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        #expect(!Self.exists(locks.fresh) && !Self.exists(locks.legacy))
    }

    /// 보유자가 살아 있는 잠금은 회수하지 않는다 — 키체인에 쓰지 않고 기록은 되쓰기 단계에 놓인다.
    @Test(arguments: HeldLock.allCases)
    func aLiveHoldersRefreshLockIsNotReclaimed(_ held: HeldLock) async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        let locks = Self.refreshLocks(fx)
        let planted = held == .fresh ? locks.fresh : locks.legacy
        try Self.plantLock(planted, holder: "\(getpid()) \(try Self.ownStart())")
        let keychainWrites = await fx.keychain.totalWriteAttempts

        await #expect(throws: Self.lockHeld) { _ = try await fx.run(.unborrow(lane: .cc)) }
        #expect(fx.phase == .returning(.writeback))
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites)
        #expect(Self.exists(planted))
        #expect(held == .fresh || !Self.exists(locks.fresh))
    }

    /// 보유자 생존 판정은 죽음이 증명될 때만 거짓이다.
    @Test func lockHolderLivenessNeedsProofOfDeath() {
        let probe = FakeProcessProbe(alive: [41, 42], starts: [41: 1_000])
        #expect(!ConfigDirRefreshLock.lockHolderIsLive("40 1000", probe: probe))
        #expect(ConfigDirRefreshLock.lockHolderIsLive("41 1000", probe: probe))
        #expect(!ConfigDirRefreshLock.lockHolderIsLive("41 999", probe: probe))
        #expect(ConfigDirRefreshLock.lockHolderIsLive("42 1000", probe: probe))
        for unparsable in ["", "41", "x 1000", "41 x", "41 1000 7", "41  1000", "0 1000", "-3 1000"] {
            #expect(ConfigDirRefreshLock.lockHolderIsLive(unparsable, probe: probe), "\(unparsable)")
        }
    }

    /// U10 — 기록 인코딩과 전이에 심은 토큰의 부분 문자열·만료 숫자·계정 uuid·이메일이 없다.
    @Test func rotatedSettleLeavesNoCredentialTraceInRecordsOrTransitions() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await returned(fx)
        let transitions = [try await fx.run(.reconcileBorrow(lane: .cc)), try await fx.run(.reconcileBorrow(lane: .cc))]
        let texts = fx.records.writes.map { String(decoding: BorrowRecordCodec.encode($0), as: UTF8.self) }
            + transitions.map { String(describing: $0) }
        let planted = ["home-acc-R", "home-ref-R", "acc-R", "ref-R", "lane-mcp-2",
                       String((BorrowFixture.epoch + 28_800) * 1000), String((BorrowFixture.epoch + 3_600) * 1000),
                       "uuid-home", "uuid-donor", "h@example.test", "d@example.test"]
        for text in texts {
            for needle in planted { #expect(!text.contains(needle), "\(needle)") }
        }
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

/// 차용 메커니즘 시험의 센서스. 모든 디렉터리에 같은 판정을 내고, 시험이 도중에 바꾼다.
final class FixtureBorrowCensus: BorrowCensusSource, @unchecked Sendable {
    private let lock = NSLock()
    private var value: DirLiveness?

    func set(_ liveness: DirLiveness) { lock.lock(); value = liveness; lock.unlock() }

    func liveness(of configDir: String) -> DirLiveness {
        lock.lock(); defer { lock.unlock() }
        return value ?? .undeterminable(resolvedPath: configDir, counted: .empty, causes: [])
    }
}

/// 공유 차용 — 기증자 슬롯을 비우지 않는 차용, 공유 점검의 동기화·종료·전환, 공유 반환의 되쓰기.
@Suite(.offPool) struct KeychainBorrowShareTests {
    private let trash = FixtureTrash()

    private static func shareDonor(_ fx: BorrowFixture) -> BorrowDonor {
        BorrowDonor(id: "u1", configDir: fx.donorDirectory, triggerWindow: .fiveHour, homeWindows: .unknown,
                    share: true)
    }

    /// 기준 시각에서 `seconds` 뒤 만료되는 grant. 레인 고유 키나 기증자 고유 키를 `extra` 로 싣는다.
    private static func grant(_ access: String, in seconds: Int64, extra: String = "") -> Data {
        Data(BorrowFixture.credential(access: access, refresh: access + "-ref",
                                      expiresAt: (BorrowFixture.epoch + seconds) * 1000, extra: extra).utf8)
    }

    private static let laneKeys = #","mcpOAuth":{"srv":{"token":"lane-mcp"}}"#
    private static let donorKeys = #","mcpOAuth":{"donor":"stays"}"#

    @discardableResult
    private func shared(_ fx: BorrowFixture) async throws -> BorrowTransition {
        try await fx.run(.borrow(lane: .cc, donor: Self.shareDonor(fx)))
    }

    private func slotObject(_ fx: BorrowFixture, _ slot: KeychainSlot) async throws -> JSONObject {
        try RebindFixture.object(String(decoding: try #require(await fx.keychain.peek(slot)), as: UTF8.self))
    }

    // MARK: - 공유 차용

    /// 공유 차용은 `intent/empty` 를 건너뛰고 기증자 슬롯의 바이트를 그대로 둔 채 `borrowed/shared` 에 선다.
    /// cc 는 기증자와 같은 grant 를 받고, 키체인 spawn 은 옮기는 차용보다 적다.
    @Test func sharedBorrowKeepsTheDonorSlot() async throws {
        let fx = try BorrowFixture(trash: trash)
        let donorBytes = await fx.keychain.peek(fx.donorSlot)
        let transition = try await shared(fx)

        #expect(transition == BorrowTransition(lane: .cc, before: .none, after: .borrowed(.shared), donorID: "u1",
                                               notBeforeEpoch: nil))
        #expect(fx.records.writes.map(\.phase) == [.intent(.admit), .intent(.park), .intent(.inject),
                                                   .borrowed(.shared)])
        guard case .valid(let record) = fx.records.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(record.share)
        #expect(await fx.keychain.peek(fx.donorSlot) == donorBytes)
        #expect(try await fx.access(fx.liveSlot) == "donor-acc")
        #expect(try await fx.access(fx.parkingSlot) == "home-acc")
        #expect(RebindFixture.string(try await slotObject(fx, fx.liveSlot), "mcpOAuth", "srv", "token") == "lane-mcp")
        #expect(try fx.documentUuid() == "uuid-donor")
        #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "u1", generation: 4))
        try await fx.mechanism().verify(.borrow(lane: .cc, donor: Self.shareDonor(fx)), spawn: fx.spawn)

        let moving = try BorrowFixture(trash: trash)
        try await moving.borrow()
        #expect(await fx.keychain.spawnCount < moving.keychain.spawnCount)
    }

    /// 기증자 grant 가 공유 시작 여유보다 짧게 남으면 첫 쓰기 전에 타입 있는 거부로 철회한다.
    @Test func expiringDonorGrantIsRefusedBeforeTheFirstWrite() async throws {
        let fx = try BorrowFixture(trash: trash)
        let margin = BorrowPolicyConfig.shareStartMarginSeconds
        await fx.keychain.plant(Self.grant("donor-acc", in: margin - 1, extra: Self.donorKeys), in: fx.donorSlot)
        await #expect(throws: MutationFault.borrowRefused(.shareGrantExpiring)) { try await shared(fx) }
        #expect(fx.records.writes.map(\.phase) == [.intent(.admit), BorrowPhase.none])
        #expect(await fx.keychain.totalWriteAttempts == 0)
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
    }

    // MARK: - 공유 점검

    /// cc 사본이 더 새것이면 기증자 슬롯에, 기증자 사본이 더 새것이면 cc 에 쓴다. 각 슬롯의 고유 키는 그대로다.
    @Test func checkWritesTheNewerCopyOverTheOlder() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await shared(fx)

        await fx.keychain.plant(Self.grant("donor-acc-2", in: 7_200, extra: Self.laneKeys), in: fx.liveSlot)
        let toDonor = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(toDonor.after == .borrowed(.shared) && toDonor.shareSync == .laneToDonor)
        #expect(try await fx.access(fx.donorSlot) == "donor-acc-2")
        #expect(RebindFixture.string(try await slotObject(fx, fx.donorSlot), "mcpOAuth", "donor") == "stays")

        await fx.keychain.plant(Self.grant("donor-acc-3", in: 10_800, extra: Self.donorKeys), in: fx.donorSlot)
        let toLane = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(toLane.after == .borrowed(.shared) && toLane.shareSync == .donorToLane)
        #expect(try await fx.access(fx.liveSlot) == "donor-acc-3")
        #expect(RebindFixture.string(try await slotObject(fx, fx.liveSlot), "mcpOAuth", "srv", "token") == "lane-mcp")

        // 같은 만료면 어느 쪽에도 쓰지 않는다.
        let writes = await fx.keychain.totalWriteAttempts
        let even = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(even.before == .borrowed(.shared) && even.after == .borrowed(.shared) && even.shareSync == nil)
        #expect(await fx.keychain.totalWriteAttempts == writes)
        #expect(fx.phase == .borrowed(.shared))
    }

    /// cc 사본의 남은 수명이 공유 종료 여유 아래로 내려간 점검은 같은 변형 안에서 반환을 시작한다. 기증자
    /// 사본이 더 새것이 아니므로 되쓰지 않는다.
    @Test func checkStartsTheReturnBelowTheEndMargin() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await shared(fx)
        let donorBytes = await fx.keychain.peek(fx.donorSlot)
        let end = BorrowPolicyConfig.shareEndMarginSeconds

        fx.clock.advance(3_600 - end)
        let kept = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(kept.after == .borrowed(.shared))

        fx.clock.advance(1)
        let ended = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(ended.before == .borrowed(.shared) && ended.after == .returning(.settle))
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        #expect(try fx.documentUuid() == "uuid-home")
        #expect(await fx.keychain.peek(fx.donorSlot) == donorBytes)
    }

    /// 기증자 디렉터리가 idle 이면 기증자 슬롯을 비우고 `share` 없는 `borrowed/settle` 로 옮김으로 전환한다.
    @Test func idleDonorConvertsToAMovingBorrow() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await shared(fx)
        fx.census.set(.idle(resolvedPath: fx.donorDirectory))
        let writes = fx.records.writes.count

        let converted = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(converted == BorrowTransition(lane: .cc, before: .borrowed(.shared), after: .borrowed(.settle),
                                              donorID: "u1",
                                              notBeforeEpoch: BorrowFixture.epoch + BorrowRecovery.settleSeconds))
        #expect(fx.records.writes.dropFirst(writes).map(\.phase) == [.borrowed(.convert), .borrowed(.settle)])
        guard case .valid(let record) = fx.records.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(!record.share)
        #expect(try await !fx.hasOAuth(fx.donorSlot))
        #expect(RebindFixture.string(try await slotObject(fx, fx.donorSlot), "mcpOAuth", "donor") == "stays")
        #expect(try await fx.access(fx.liveSlot) == "donor-acc")
    }

    /// 전환 때 기증자 사본이 더 새것이면 먼저 cc 에 넣고 비운다.
    @Test func conversionCarriesANewerDonorCopyIntoTheLane() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await shared(fx)
        await fx.keychain.plant(Self.grant("donor-acc-6", in: 7_200, extra: Self.donorKeys), in: fx.donorSlot)
        fx.census.set(.idle(resolvedPath: fx.donorDirectory))

        let converted = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(converted.after == .borrowed(.settle) && converted.shareSync == .donorToLane)
        #expect(try await fx.access(fx.liveSlot) == "donor-acc-6")
        #expect(try await !fx.hasOAuth(fx.donorSlot))
    }

    private static let deadGrant = Data(BorrowFixture.credential(access: "", refresh: "", expiresAt: 0,
                                                                 extra: laneKeys).utf8)

    /// 갱신 경합에서 진 cc 에 죽은 grant 가 남은 채 기증자가 idle 이 되면, 전환은 기증자의 살아 있는 사본을 먼저
    /// cc 에 넣은 뒤에만 기증자 슬롯을 비운다. 그 계정의 살아 있는 grant 는 cc 에 남는다.
    @Test func conversionOverADeadLaneCopyCarriesTheDonorGrantFirst() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await shared(fx)
        await fx.keychain.plant(Self.deadGrant, in: fx.liveSlot)
        await fx.keychain.plant(Self.grant("donor-acc-7", in: 7_200, extra: Self.donorKeys), in: fx.donorSlot)
        fx.census.set(.idle(resolvedPath: fx.donorDirectory))

        let converted = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(converted.after == .borrowed(.settle) && converted.shareSync == .donorToLane)
        #expect(try await fx.access(fx.liveSlot) == "donor-acc-7")
        #expect(RebindFixture.string(try await slotObject(fx, fx.liveSlot), "mcpOAuth", "srv", "token") == "lane-mcp")
        #expect(try await !fx.hasOAuth(fx.donorSlot))
    }

    /// 레인 문서가 기증자 계정이 아니거나 읽히지 않으면 cc 가 기증자 grant 를 쥐었다고 증명할 수 없다 — idle
    /// 기증자라도 기록도 키체인도 쓰지 않는다. 다른 계정의 문서는 레인 분쟁이고, 읽히지 않는 문서는 공유에
    /// 머문다. 기증자 슬롯의 바이트는 그대로다.
    @Test(arguments: [true, false])
    func conversionWithoutProofLeavesTheDonorSlot(anotherAccount: Bool) async throws {
        let fx = try BorrowFixture(trash: trash)
        try await shared(fx)
        let donorBytes = await fx.keychain.peek(fx.donorSlot)
        let document = anotherAccount
            ? #"{"oauthAccount":{"accountUuid":"uuid-alt","emailAddress":"x@example.test"},"userID":"user-x"}"#
            : "not json"
        try Data(document.utf8).write(to: fx.documentURL)
        fx.census.set(.idle(resolvedPath: fx.donorDirectory))
        let records = fx.records.writes.count
        let writes = await fx.keychain.totalWriteAttempts

        if anotherAccount {
            await #expect(throws: MutationFault.borrowSlotDisputed(BorrowDisputeReport(
                lane: .cc, phase: .borrowed(.shared), slot: .lane))) {
                _ = try await fx.run(.reconcileBorrow(lane: .cc))
            }
        } else {
            let kept = try await fx.run(.reconcileBorrow(lane: .cc))
            #expect(kept.before == .borrowed(.shared) && kept.after == .borrowed(.shared) && kept.shareSync == nil)
        }
        #expect(fx.records.writes.count == records)
        #expect(await fx.keychain.totalWriteAttempts == writes)
        #expect(await fx.keychain.peek(fx.donorSlot) == donorBytes)
        #expect(fx.phase == .borrowed(.shared))
    }

    /// cc 와 기증자 사본이 모두 죽었으면 전환하지 않고, 종료 판정이 공유를 반환으로 끝낸다. 죽은 기증자 슬롯은
    /// 살아 있지 않은 cc 로 덮지 않는다.
    @Test func idleDonorWithBothCopiesDeadEndsTheShare() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await shared(fx)
        await fx.keychain.plant(Self.deadGrant, in: fx.liveSlot)
        let deadDonor = Data(BorrowFixture.credential(access: "", refresh: "", expiresAt: 0,
                                                      extra: Self.donorKeys).utf8)
        await fx.keychain.plant(deadDonor, in: fx.donorSlot)
        fx.census.set(.idle(resolvedPath: fx.donorDirectory))

        let ended = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(ended.before == .borrowed(.shared) && ended.after == .returning(.settle))
        #expect(!fx.records.writes.map(\.phase).contains(.borrowed(.convert)))
        #expect(await fx.keychain.peek(fx.donorSlot) == deadDonor)
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
    }

    /// `borrowed/convert` 에 남은 전환은 키체인을 쓰지 않고 기증자 슬롯으로 판정한다 — 빈 봉투면
    /// `borrowed/settle`, 아니면 `borrowed/shared`.
    @Test(arguments: [true, false])
    func leftoverConversionResolvesBySlot(emptied: Bool) async throws {
        let fx = try BorrowFixture(trash: trash)
        try await shared(fx)
        guard case .valid(var record) = fx.records.read() else { Issue.record("기록이 있어야 한다"); return }
        record.phase = .borrowed(.convert)
        fx.records.set(.valid(record))
        if emptied {
            await fx.keychain.plant(Data(#"{"mcpOAuth":{"donor":"stays"}}"#.utf8), in: fx.donorSlot)
        }
        fx.clock.advance(BorrowRecovery.quietSeconds)
        let writes = await fx.keychain.totalWriteAttempts

        let resolved = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(resolved.before == .borrowed(.convert))
        #expect(resolved.after == (emptied ? .borrowed(.settle) : .borrowed(.shared)))
        guard case .valid(let left) = fx.records.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(left.share == !emptied)
        #expect(await fx.keychain.totalWriteAttempts == writes)
    }

    /// 전환 중인 기록의 반환은 기록이 바쁘다는 거부다.
    @Test func unborrowDuringConversionIsRecordBusy() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await shared(fx)
        guard case .valid(var record) = fx.records.read() else { Issue.record("기록이 있어야 한다"); return }
        record.phase = .borrowed(.convert)
        fx.records.set(.valid(record))
        await #expect(throws: MutationFault.borrowRefused(.recordBusy)) { _ = try await fx.run(.unborrow(lane: .cc)) }
    }

    // MARK: - 공유 반환

    /// 공유 반환은 기증자 사본이 더 새것이면 되쓰지 않고, cc 사본이 더 새것이면 되쓴다.
    @Test(arguments: [true, false])
    func sharedReturnWritesBackOnlyANewerLaneCopy(donorNewer: Bool) async throws {
        let fx = try BorrowFixture(trash: trash)
        try await shared(fx)
        if donorNewer {
            await fx.keychain.plant(Self.grant("donor-acc-4", in: 7_200, extra: Self.donorKeys), in: fx.donorSlot)
        } else {
            await fx.keychain.plant(Self.grant("donor-acc-5", in: 7_200, extra: Self.laneKeys), in: fx.liveSlot)
        }

        let returned = try await fx.run(.unborrow(lane: .cc))
        #expect(returned.before == .borrowed(.shared) && returned.after == .returning(.settle))
        #expect(try await fx.access(fx.donorSlot) == (donorNewer ? "donor-acc-4" : "donor-acc-5"))
        #expect(RebindFixture.string(try await slotObject(fx, fx.donorSlot), "mcpOAuth", "donor") == "stays")
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "work", generation: 5))
    }

    /// 기증자 CLI 의 갱신이 져 기증자 슬롯에 죽은 grant 가 남으면, 공유 반환은 그 슬롯을 빈 봉투처럼 보고 cc 의
    /// 살아 있는 사본을 되쓴 뒤 홈을 다시 넣는다. 기증자 디렉터리는 센서스에서 여전히 live 다.
    @Test func sharedReturnRestoresTheLaneCopyOverADeadDonorSlot() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await shared(fx)
        fx.census.set(.live(resolvedPath: fx.donorDirectory, counted: .empty))
        await fx.keychain.plant(Self.grant("donor-acc-8", in: 7_200, extra: Self.laneKeys), in: fx.liveSlot)
        await fx.keychain.plant(Data(BorrowFixture.credential(access: "", refresh: "", expiresAt: 0,
                                                              extra: Self.donorKeys).utf8), in: fx.donorSlot)

        let returned = try await fx.run(.unborrow(lane: .cc))
        #expect(returned.before == .borrowed(.shared) && returned.after == .returning(.settle))
        #expect(try await fx.access(fx.donorSlot) == "donor-acc-8")
        #expect(RebindFixture.string(try await slotObject(fx, fx.donorSlot), "mcpOAuth", "donor") == "stays")
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
    }

    /// `intent/inject` 에서 끊긴 공유 차용은 같은 변형 안의 롤백이 홈을 다시 넣는다. 기증자 슬롯은 그대로다.
    @Test func sharedBorrowInterruptedAtInjectReinjectsHome() async throws {
        let fx = try BorrowFixture(trash: trash)
        fx.records.failWrite(attempt: 4)
        let mechanism = fx.mechanism()
        do {
            _ = try await mechanism.apply(.borrow(lane: .cc, donor: Self.shareDonor(fx)), spawn: fx.spawn)
            Issue.record("공유 정상 기록 쓰기 실패가 전파되어야 한다")
        } catch {
            #expect(!(error is MutationFault))
        }
        #expect(fx.phase == .intent(.inject))

        _ = try await mechanism.rollback(.cc, spawn: fx.spawn)
        #expect(fx.phase == .returning(.settle))
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        #expect(try fx.documentUuid() == "uuid-home")
        #expect(try await fx.access(fx.donorSlot) == "donor-acc")
        #expect(RebindFixture.string(try await slotObject(fx, fx.donorSlot), "mcpOAuth", "donor") == "stays")
    }
}

/// 차용과 반환 도중에 끼어든 사용량 수집이 보는 자격.
@Suite(.offPool) struct KeychainBorrowCollectionTests {
    private let trash = FixtureTrash()

    /// 차용과 반환의 키체인 호출 앞뒤 어디에 수집이 끼어도, 홈 계정과 기증자는 자기 토큰으로 묻거나 묻지 않는다.
    @Test func collectionBetweenTheStepsNeverUsesAnotherAccountsToken() async throws {
        let fx = try BorrowFixture(trash: trash)
        let lane = try #require(BorrowAssembly.slot(configDir: fx.laneDirectory, account: "tester"))
        let donor = try #require(BorrowAssembly.slot(configDir: fx.donorDirectory, account: "tester"))
        let probe = UsageBearerProbe(
            owners: UsageSlotOwnerReader(borrowRecord: fx.records, layout: fx.env.vault,
                                         laneConfigRoots: fx.env.laneConfigRoots),
            keychain: ObservedKeychain(fx.keychain, aliases: [lane: fx.liveSlot, donor: fx.donorSlot]),
            keychainAccount: "tester", now: Date(timeIntervalSince1970: TimeInterval(BorrowFixture.epoch)))
        let accounts = fx.inventory
        let work = try #require(accounts.first { $0.id == "work" })
        let u1 = try #require(accounts.first { $0.id == "u1" })
        let sightings = UsageBearerSightings(probe: probe, accounts: [work, u1])
        let keychain = ObservedKeychain(fx.keychain) { await sightings.look(at: $0) }

        try await fx.borrow(keychain: keychain)
        #expect(await probe.bearer(for: work) == "home-acc")
        #expect(await probe.bearer(for: u1) == "donor-acc")
        let forward = await sightings.all
        #expect(forward.contains { $0.moment == .afterWrite(fx.liveSlot) })
        #expect(forward.contains { $0.moment == .afterWrite(fx.donorSlot) })

        try await fx.run(.unborrow(lane: .cc), keychain: keychain)
        fx.clock.advance(BorrowRecovery.settleSeconds)
        for _ in 0..<2 where fx.phase != BorrowPhase.none {
            try await fx.run(.reconcileBorrow(lane: .cc), keychain: keychain)
        }
        #expect(await probe.bearer(for: work) == "home-acc")
        #expect(await probe.bearer(for: u1) == "donor-acc")
        let all = await sightings.all
        #expect(all.dropFirst(forward.count).contains { $0.moment == .afterWrite(fx.liveSlot) })
        #expect(all.dropFirst(forward.count).contains { $0.moment == .afterWrite(fx.donorSlot) })
        let strays = await sightings.strays(allowed: ["work": ["home-acc"], "u1": ["donor-acc"]])
        #expect(strays.isEmpty, "\(strays)")
    }
}
