import Foundation
import Testing
@testable import CCLaneKit

/// 차용 조립. 발행 증인의 술어, 볼트의 홈 조직 해시, 팩토리의 강등 사유, 증인을 거친 반환의 시간.
@Suite struct BorrowAssemblyTests {
    private typealias F = BorrowPolicyFixture

    private let trash = FixtureTrash()

    private static let homeUUID = "org-home-uuid"
    private static var homeOrg: String { OrgHash(organizationUUID: homeUUID).value }
    private static let donorOrg = OrgHash(organizationUUID: "org-donor-uuid").value

    // MARK: 반환 발행 단계까지

    /// 메커니즘 시험 픽스처의 조각으로 만든 메커니즘. 발행 자리에 시험이 고른 증인을 넣는다. `usage` 가 없으면
    /// 픽스처의 사용량 파일이다.
    private static func mechanism(_ fx: BorrowFixture, publisher: any BorrowPublishing,
                                  usage: URL? = nil) -> KeychainBorrowMechanism {
        let donorSlot = fx.donorSlot
        let donorDirectory = fx.donorDirectory
        let laneDirectory = fx.laneDirectory
        let inventory = fx.inventory
        let clock = fx.clock
        return KeychainBorrowMechanism(
            env: fx.env, keychain: fx.keychain, liveSlots: [.cc: fx.liveSlot],
            donorSlot: { _ in donorSlot }, records: fx.records,
            leases: RouterLeaseTable(leasesDirectory: fx.root.appendingPathComponent("leases", isDirectory: true),
                                     probe: FakeProcessProbe(alive: [], starts: [:]), bootEpoch: { nil }),
            usageFile: usage ?? usageFile(fx), inventory: { inventory },
            identity: { dir in
                dir == donorDirectory ? QuotaGroupMapTests.orgA
                    : dir == laneDirectory ? QuotaGroupMapTests.orgHome : nil
            },
            publisher: publisher, now: { clock.now }, nonce: { "0123456789abcdef0123456789abcdef" })
    }

    private static func usageFile(_ fx: BorrowFixture) -> URL { fx.root.appendingPathComponent("usage.json") }

    private static func witness(_ fx: BorrowFixture, usage: URL? = nil) -> PublishedHomeWitness {
        PublishedHomeWitness(usage: BorrowUsageFile(url: usage ?? usageFile(fx)), records: fx.records)
    }

    /// cc 행 하나를 실은 발행을 쓴다.
    private static func publish(_ fx: BorrowFixture, writtenAt: Int64, org: String) throws {
        let snapshot = F.snapshot(writtenAt: writtenAt, [
            F.row("cc", org: org, five: nil, seven: nil, configDir: fx.laneDirectory),
        ])
        try F.encode(snapshot).write(to: usageFile(fx), options: .atomic)
    }

    /// 차용 → 반환 → 정착 기한 뒤 진행으로 `returning/publish` 에 닿는다. 홈 스냅숏에는 조직 uuid 를 싣는다.
    private static func publishStage(_ fx: BorrowFixture) async throws -> BorrowRecord {
        try await fx.borrow()
        _ = try await fx.run(.unborrow(lane: .cc))
        fx.clock.advance(BorrowRecovery.settleSeconds + 7)
        let stamp = fx.clock.now
        _ = try await fx.run(.reconcileBorrow(lane: .cc))
        guard case .valid(let record) = fx.records.read() else { throw RebindFixture.FixtureError.notAnObject }
        #expect(record.phase == .returning(.publish))
        // 단계 쓰기의 도장은 메커니즘 시계다.
        #expect(record.writtenAtEpoch == stamp)
        try fx.store.captureAndSave(from: RebindFixture.object(
            #"{"oauthAccount":{"accountUuid":"uuid-home","emailAddress":"h@example.test","organizationUuid":"\#(homeUUID)"},"userID":"user-h"}"#),
            slug: RebindFixture.slug("work"))
        return record
    }

    private static func date(_ epoch: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(epoch)) }

    // MARK: 증인

    /// 증인은 도장과 신선도로만 가른다. cc 행에 기증자 조직이 실려 있어도 도장 뒤의 신선한 발행이면 끝낸다.
    @Test func witnessSplitsOnStampAndFreshness() async throws {
        let fx = try BorrowFixture(trash: trash)
        let record = try await Self.publishStage(fx)
        let stamp = record.writtenAtEpoch
        let witness = Self.witness(fx)

        for org in [Self.homeOrg, Self.donorOrg] {
            for early in [stamp - 1, stamp] {
                try Self.publish(fx, writtenAt: early, org: org)
                #expect(throws: PublishedHomeWitness.Waiting.notYetPublished) {
                    try witness.publishOnce(now: Self.date(stamp + 5))
                }
            }
            try Self.publish(fx, writtenAt: stamp + 1, org: org)
            try witness.publishOnce(now: Self.date(stamp + 5))
            // 같은 발행도 지평을 넘기면 낡았다.
            #expect(throws: PublishedHomeWitness.Waiting.notYetPublished) {
                try witness.publishOnce(now: Self.date(stamp + 182))
            }
        }

        fx.records.set(.corrupt)
        #expect(throws: PublishedHomeWitness.Waiting.recordUnavailable) { try witness.publishOnce(now: Self.date(stamp + 5)) }
    }

    @Test func vaultHomeOrgReadsTheSnapshotOrganization() async throws {
        let fx = try BorrowFixture(trash: trash)
        let source = BorrowVaultHomeOrg(layout: fx.env.vault)
        // 픽스처의 홈 스냅숏에는 조직 uuid 가 없다.
        #expect(source.orgHash(homeSlug: "work") == nil)
        _ = try await Self.publishStage(fx)
        #expect(source.orgHash(homeSlug: "work") == Self.homeOrg)
        #expect(source.orgHash(homeSlug: "missing") == nil)
        #expect(source.orgHash(homeSlug: "../work") == nil)
    }

    private struct FixedInventory: BorrowInventorySource {
        let list: [InventoryAccount]
        func accounts() -> [InventoryAccount]? { list }
    }

    /// 수집 관측의 조직은 발행 행과 같은 규칙을 따른다. 레인에 걸린 계정이 파킹됐으면 금고 스냅숏의 조직이고,
    /// 자기 자격이 레인에 들었으면 설정 디렉터리의 조직, 위치를 모르면 비운다. 두 레인이 같다.
    @Test(arguments: [LaneID.cc, .cci])
    func collectionObservationsCarryTheAccountsOwnOrganization(lane: LaneID) throws {
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-collection-\(UUID().uuidString)", isDirectory: true)
        trash.track(root)
        let laneDirectory = root.appendingPathComponent("lane", isDirectory: true)
        try FileManager.default.createDirectory(at: laneDirectory, withIntermediateDirectories: true)
        try Data(#"{"oauthAccount":{"organizationUuid":"org-occupant"}}"#.utf8)
            .write(to: AccountIdentity.file(configDir: laneDirectory.path))
        let roots = [lane.rawValue: laneDirectory]
        let env = EngineEnv(vaultRoot: root.appendingPathComponent("vault", isDirectory: true), runStateRoot: root,
                            laneConfigRoots: roots)
        try VaultBootstrap.ensure(env.vault)
        try AccountSnapshotStore(layout: env.vault).captureAndSave(from: RebindFixture.object(
            #"{"oauthAccount":{"accountUuid":"uuid-home","emailAddress":"h@example.test","organizationUuid":"\#(Self.homeUUID)"},"userID":"user-h"}"#),
            slug: RebindFixture.slug("home"))

        let account = F.account("home", configDir: laneDirectory.path)
        var state = UsageCollectionState()
        let success = UsageCollectionSuccess(fiveHour: nil, sevenDay: nil, observedAtEpoch: 100)
        state.accounts["home"] = UsageCollectionEntry(configDir: account.configDir, lastSuccess: success,
                                                      lastAttemptAtEpoch: 100, lastReason: nil)
        let file = root.appendingPathComponent("usage-collection.json")
        try UsageCollectionStore.write(state, to: file)
        let source = BorrowCollectionFile(
            file: file, inventory: FixedInventory(list: [account]),
            owners: UsageSlotOwnerReader(borrowRecord: InMemoryBorrowRecordStore(), layout: env.vault,
                                         laneConfigRoots: roots))
        func bind(_ slug: String) throws {
            try PoolFile(bindings: [PoolFile.Binding(lane: lane.rawValue, slug: slug, generation: 2)]).encoded()
                .write(to: env.vault.poolFile)
        }
        try bind("r1")
        #expect(source.observations() == [BorrowHomeObservation(orgHash: Self.homeOrg, success: success)])
        try bind("home")
        #expect(source.observations().map(\.orgHash) == [OrgHash(organizationUUID: "org-occupant").value])
        try Data("{".utf8).write(to: env.vault.poolFile)
        #expect(source.observations().map(\.orgHash) == [nil])
    }

    // MARK: 증인을 거친 반환

    /// 메커니즘에 그대로 제출한다. 시험 시계가 실시간과 무관하게 흐르므로 조정자의 데드라인을 거치지 않는다.
    private final class MechanismSubmitter: BorrowSubmitting, @unchecked Sendable {
        private let mechanism: KeychainBorrowMechanism
        private let spawn: BoundChildSpawner
        private let lock = NSLock()
        private var count = 0

        init(_ mechanism: KeychainBorrowMechanism, spawn: BoundChildSpawner) {
            self.mechanism = mechanism
            self.spawn = spawn
        }

        var submissions: Int { lock.withLock { count } }

        func submit(_ request: MutationRequest) async -> MutationOutcome {
            lock.withLock { count += 1 }
            do {
                guard case .borrowTransitioned(let transition) = try await mechanism.apply(request.intent, spawn: spawn)
                else {
                    Issue.record("차용 결과가 아니다")
                    return .fault(.borrowStepFailed(.publishFailed))
                }
                return .borrowTransitioned(transition)
            } catch let fault as MutationFault {
                return .fault(fault)
            } catch {
                Issue.record("타입 없는 오류: \(error)")
                return .fault(.borrowStepFailed(.publishFailed))
            }
        }
    }

    private struct ReturnRig {
        let controller: BorrowController
        let submitter: MechanismSubmitter
        let audit: InMemoryAuditLog
    }

    private static func returnRig(_ fx: BorrowFixture, usage: URL? = nil) -> ReturnRig {
        let rig = BorrowControllerRig()
        let base = rig.wiring()
        let submitter = MechanismSubmitter(mechanism(fx, publisher: witness(fx, usage: usage), usage: usage),
                                           spawn: fx.spawn)
        let clock = fx.clock
        let wiring = BorrowControllerWiring(
            usage: BorrowUsageFile(url: usage ?? usageFile(fx)), inventory: base.inventory, flag: base.flag,
            records: fx.records, pool: base.pool, collection: base.collection, census: base.census, leases: base.leases,
            homeOrg: BorrowVaultHomeOrg(layout: fx.env.vault), lock: base.lock, submitter: submitter,
            audit: rig.audit, clock: { clock.now })
        return ReturnRig(controller: BorrowController(wiring: wiring), submitter: submitter, audit: rig.audit)
    }

    private var phase: (BorrowFixture) -> BorrowPhase? {
        { fx in
            guard case .valid(let record) = fx.records.read() else { return nil }
            return record.phase
        }
    }

    /// 단계 도장 `T` 뒤 `T + offset + 주기·k` 마다 발행하고, `T + tickPhase` 부터 컨트롤러 주기마다 틱한다.
    /// 단계 → `none` 까지의 초를 돌려준다. 닿지 못하면 `nil`.
    private func returnLatency(_ fx: BorrowFixture, record: BorrowRecord, offset: Int64, tickPhase: Int64) async throws
        -> Int64? {
        fx.records.set(.valid(record))
        let stamp = record.writtenAtEpoch
        let interval = PublishSchedule.intervalSeconds
        let rig = Self.returnRig(fx)
        var published: Int64?
        var tick = stamp + tickPhase
        while tick <= stamp + 5 * interval {
            // 틱 시각까지의 마지막 발행. 첫 발행 앞의 발행은 도장보다 이르다.
            let k = (tick - stamp - offset).floorDivided(by: interval)
            let latest = stamp + offset + interval * k
            if latest != published {
                try Self.publish(fx, writtenAt: latest, org: Self.homeOrg)
                published = latest
            }
            fx.clock.set(tick)
            await rig.controller.tick(now: tick)
            if phase(fx) == BorrowPhase.none { return tick - stamp }
            tick += BorrowPolicyConfig.tickPeriodSeconds
        }
        return nil
    }

    @Test func witnessedReturnReachesNoneWithinOnePublishAndOneTick() async throws {
        let fx = try BorrowFixture(trash: trash)
        let record = try await Self.publishStage(fx)
        let interval = PublishSchedule.intervalSeconds
        let bound = interval + 1 + BorrowPolicyConfig.tickPeriodSeconds
        var worst: Int64 = 0
        for offset in stride(from: Int64(0), to: interval, by: 7) {
            for tickPhase in stride(from: Int64(0), to: BorrowPolicyConfig.tickPeriodSeconds, by: 6) {
                let latency = try #require(try await returnLatency(fx, record: record, offset: offset,
                                                                   tickPhase: tickPhase))
                worst = max(worst, latency)
            }
        }
        #expect(worst <= bound, "단계 → none 최악 \(worst)초")
    }

    /// 단계 도장과 같은 초의 발행은 엄격 비교로 버려지고, 다음 발행이 한 주기 안에 든다.
    @Test func sameSecondPublishIsSkippedButTheNextOneLands() async throws {
        let fx = try BorrowFixture(trash: trash)
        let record = try await Self.publishStage(fx)
        let bound = PublishSchedule.intervalSeconds + 1 + BorrowPolicyConfig.tickPeriodSeconds
        let latency = try #require(try await returnLatency(fx, record: record, offset: 0, tickPhase: 0))
        #expect(latency > 0 && latency <= bound, "같은 초 발행 경우 \(latency)초")
    }

    /// 발행이 멈추면 사전 거름이 제출을 막고, 대기 감사는 단계 나이가 지평을 넘은 뒤 한 번만 쓰인다.
    @Test func stalledPublisherSubmitsNothingAndAuditsOnceAfterHorizon() async throws {
        let fx = try BorrowFixture(trash: trash)
        let record = try await Self.publishStage(fx)
        let stamp = record.writtenAtEpoch
        try Self.publish(fx, writtenAt: stamp - 20, org: Self.homeOrg)
        let rig = Self.returnRig(fx)
        let horizon = try #require(BorrowPolicyConfig.horizon(interval: PublishSchedule.intervalSeconds))
        var tick = stamp + 5
        while tick <= stamp + 2 * horizon {
            fx.clock.set(tick)
            await rig.controller.tick(now: tick)
            let audited = rig.audit.recorded().filter { $0.event == BorrowController.Event.returnWaitingPublish }
            #expect(audited.count == (tick - stamp > horizon ? 1 : 0), "단계 나이 \(tick - stamp)초")
            tick += BorrowPolicyConfig.tickPeriodSeconds
        }
        #expect(rig.submitter.submissions == 0)
        #expect(phase(fx) == .returning(.publish))
    }

    /// 거름을 우회해 진행을 내면 증인이 던지고 메커니즘은 발행 실패로 접어 단계를 그대로 둔다. 되풀이해도 같다.
    @Test func bypassingThePrefilterRepeatsPublishFailed() async throws {
        let fx = try BorrowFixture(trash: trash)
        let record = try await Self.publishStage(fx)
        try Self.publish(fx, writtenAt: record.writtenAtEpoch - 20, org: Self.homeOrg)
        let mechanism = Self.mechanism(fx, publisher: Self.witness(fx))
        for _ in 0..<2 {
            fx.clock.advance(BorrowPolicyConfig.tickPeriodSeconds)
            await #expect(throws: MutationFault.borrowStepFailed(.publishFailed)) {
                _ = try await mechanism.apply(.reconcileBorrow(lane: .cc), spawn: fx.spawn)
            }
            #expect(fx.records.read() == .valid(record))
        }
    }

    // MARK: 발행기가 쓴 문서로 끝나는 반환

    /// 발행기가 실제로 쓴 `usage.json` 으로 반환의 마지막 단계가 끝난다. 레인에 걸린 계정의 행은 조직이 비거나
    /// 홈과 다를 수 있고, 어느 쪽이든 도장 뒤의 발행이 반환을 끝낸다.
    @Suite(.offPool) struct PublishedReturnTests {
        private typealias Outer = BorrowAssemblyTests

        private let trash = FixtureTrash()

        struct LaneCase: Sendable, CustomTestStringConvertible {
            let testDescription: String
            /// 레인 디렉터리에 걸린 인벤토리 계정. 차용 기록의 홈은 늘 `work` 다.
            let laneAccount: String
            /// 레인에 걸린 계정의 금고 스냅숏에 실을 조직 uuid. `nil` 이면 스냅숏을 두지 않는다.
            let laneAccountOrg: String?
            /// 차용 전 재결속의 백업이 남아 있는가. 차용과 반환이 generation 을 올려, 남은 백업은 끝나지 않은
            /// 재결속으로 읽힌다.
            let backupLeft: Bool
            /// 도장 뒤 발행에서 레인에 걸린 계정의 행에 실릴 조직 uuid.
            let publishedOrg: String?
        }

        static let laneCases = [
            LaneCase(testDescription: "홈이 다른 계정, 백업 남음, 조직 같음", laneAccount: "cc",
                     laneAccountOrg: homeUUID, backupLeft: true, publishedOrg: nil),
            LaneCase(testDescription: "홈이 다른 계정, 백업 남음, 조직 다름", laneAccount: "cc",
                     laneAccountOrg: UsageFixture.orgB, backupLeft: true, publishedOrg: nil),
            LaneCase(testDescription: "홈이 다른 계정, 백업 없음, 조직 다름", laneAccount: "cc",
                     laneAccountOrg: UsageFixture.orgB, backupLeft: false, publishedOrg: UsageFixture.orgB),
            LaneCase(testDescription: "홈이 레인에 걸린 계정, 백업 남음", laneAccount: "work",
                     laneAccountOrg: nil, backupLeft: true, publishedOrg: nil),
        ]

        /// 차용 전에 끝난 `work` 로의 재결속이 남긴 백업을 쓴다.
        private static func leaveBackup(_ fx: BorrowFixture) throws {
            let bound = try #require(try fx.binding())
            #expect(bound.slug == "work")
            let backup = RebindBackup(lane: .cc, previousSlug: RebindFixture.slug("alt"),
                                      targetSlug: RebindFixture.slug("work"), generationBefore: bound.generation - 1,
                                      generationAfter: bound.generation, snapshot: AccountSnapshot(),
                                      restoredGeneration: nil)
            #expect(backup.isSettled(binding: bound))
            try backup.encoded().write(to: RebindBackup.file(in: fx.env.vault, lane: .cc))
        }

        private static func publishedOrg(_ usage: UsageFixture, _ id: String) throws -> String? {
            let row = try #require(try usage.publishedRow(id))
            guard case .present(.string(let org)) = row.get("org_hash") else { return nil }
            return org.value
        }

        @Test(arguments: laneCases) func returnEndsOnThePublishersOwnDocument(_ lane: LaneCase) async throws {
            let fx = try BorrowFixture(trash: trash)
            if let org = lane.laneAccountOrg {
                try fx.store.captureAndSave(from: RebindFixture.object(
                    #"{"oauthAccount":{"accountUuid":"uuid-lane","emailAddress":"l@example.test","organizationUuid":"\#(org)"},"userID":"user-l"}"#),
                    slug: RebindFixture.slug(lane.laneAccount))
            }
            if lane.backupLeft { try Self.leaveBackup(fx) }
            let stamp = try await Outer.publishStage(fx).writtenAtEpoch

            // 반환된 레인의 설정 디렉터리에는 홈 신원이 적혀 있다.
            let usage = try UsageFixture(trash: trash)
            let directory = try usage.account(lane.laneAccount, org: homeUUID)
            try usage.inventory.write(InventoryFixture.document([
                InventoryFixture.account(lane.laneAccount, directory, reserved: true),
            ]))
            let owners = UsageSlotOwnerReader(borrowRecord: fx.records, layout: fx.env.vault,
                                              laneConfigRoots: ["cc": URL(fileURLWithPath: directory, isDirectory: true)])
            let publisher = usage.publisher(sources: usage.lendingSources(positions: { owners.positions() }))
            let rig = Outer.returnRig(fx, usage: usage.usageFile)

            try publisher.publishOnce(now: Outer.date(stamp - 1), login: .claudeJSON)
            fx.clock.set(stamp + 5)
            await rig.controller.tick(now: stamp + 5)
            #expect(rig.submitter.submissions == 0)
            guard case .valid(let waiting) = fx.records.read() else {
                Issue.record("차용 기록을 읽지 못했다")
                return
            }
            #expect(waiting.phase == .returning(.publish))

            try publisher.publishOnce(now: Outer.date(stamp + 30), login: .claudeJSON)
            let org = try Self.publishedOrg(usage, lane.laneAccount)
            #expect(org == lane.publishedOrg.map { OrgHash(organizationUUID: $0).value })
            #expect(org != Outer.homeOrg)
            fx.clock.set(stamp + 35)
            await rig.controller.tick(now: stamp + 35)
            #expect(rig.submitter.submissions == 1)
            guard case .valid(let ended) = fx.records.read() else {
                Issue.record("차용 기록을 읽지 못했다")
                return
            }
            #expect(ended.phase == .none)
        }
    }

    // MARK: 팩토리

    private struct Inputs {
        let env: EngineEnv
        let home: URL
        let usage: UsageEnvironment
        let vault: URL
        let policy: URL
    }

    private func inputs() throws -> Inputs {
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-assembly-\(UUID().uuidString)", isDirectory: true)
        trash.track(root)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let vault = root.appendingPathComponent("lane-cc/vault", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let env = EngineEnv(vaultRoot: vault, runStateRoot: root.appendingPathComponent("run", isDirectory: true),
                            laneConfigRoots: ["cc": root.appendingPathComponent("lane-cc", isDirectory: true),
                                              "cci": root.appendingPathComponent("lane-cci", isDirectory: true)])
        let usage = try UsageEnvironment.resolve(home: home.path, xdgConfigHome: nil, xdgStateHome: nil)
        return Inputs(env: env, home: home, usage: usage, vault: vault,
                      policy: home.appendingPathComponent(".config/cc-lane/policy.json"))
    }

    /// 레인 핵심. 실패하면 앱이 넘기는 것과 같은 사유 값이다.
    private func core(_ inputs: Inputs, env: EngineEnv? = nil,
                      audit: InMemoryAuditLog) -> Result<InteractiveLaneCore, LaneCoreUnavailable> {
        do {
            return .success(try InteractiveLaneCore(env: env ?? inputs.env, usage: inputs.usage, audit: audit,
                                                    keychain: InMemoryKeychain()))
        } catch {
            return .failure(.core(error))
        }
    }

    private func build(_ inputs: Inputs, audit: InMemoryAuditLog,
                       core: Result<InteractiveLaneCore, LaneCoreUnavailable>? = nil, accountHome: String? = nil,
                       menubar: URL?? = nil) -> BorrowController {
        BorrowController.production(
            core: core ?? self.core(inputs, audit: audit), gate: nil, audit: audit,
            accountHome: accountHome ?? inputs.home.path, menubarUsageFile: menubar ?? inputs.usage.usageFile,
            policyConfigFile: inputs.policy)
    }

    @Test func factoryBuildsWithInMemoryKeychain() async throws {
        let inputs = try inputs()
        let audit = InMemoryAuditLog()
        let controller = build(inputs, audit: audit)
        #expect(await controller.state == .ready)
        #expect(audit.recorded().isEmpty)
        // 운영 판독기로 한 틱 — 스위치 파일이 없어 꺼짐이고 아무것도 제출하지 않는다.
        await controller.tick()
        #expect(audit.recorded().allSatisfy { $0.event != BorrowController.Event.submitted })
    }

    /// 운영 배선의 보호 판독기는 기본값(보호 없음)이 아니라 인벤토리 경로에서 계산한 보호 디렉터리를 읽는다.
    @Test func factoryWiresHaltHoldsFromTheInventoryEnvironment() async throws {
        let inputs = try inputs()
        let controller = build(inputs, audit: InMemoryAuditLog())
        let source = try #require(controller.haltHoldSourceForTesting as? BorrowHaltHolds)
        #expect(source.table.directory == inputs.usage.inventory.haltHoldsDirectory)
        #expect(source.table.directory == inputs.usage.inventory.leasesDirectory.deletingLastPathComponent()
            .appendingPathComponent("holds", isDirectory: true))
        // 강등 컨트롤러에는 배선이 없다.
        let degraded = build(inputs, audit: InMemoryAuditLog(), core: .failure(.usageEnvironmentUnresolved))
        #expect(degraded.haltHoldSourceForTesting == nil)
    }

    /// 운영 배선의 시각 고정 판독기는 기본값(고정 없음)이 아니라 인벤토리 경로에서 계산한 고정 디렉터리를 읽는다.
    @Test func factoryWiresVisualPinsFromTheInventoryEnvironment() async throws {
        let inputs = try inputs()
        let controller = build(inputs, audit: InMemoryAuditLog())
        let source = try #require(controller.visualPinSourceForTesting as? BorrowVisualPins)
        #expect(source.table.directory == inputs.usage.inventory.visualPinsDirectory)
        #expect(source.table.directory == inputs.usage.inventory.leasesDirectory.deletingLastPathComponent()
            .appendingPathComponent("visual-pins", isDirectory: true))
        // 강등 컨트롤러에는 배선이 없다.
        let degraded = build(inputs, audit: InMemoryAuditLog(), core: .failure(.usageEnvironmentUnresolved))
        #expect(degraded.visualPinSourceForTesting == nil)
    }

    /// 운영 컨트롤러는 마친 틱의 시각을 사용량 디렉터리의 `borrow-controller.json` 에 쓴다. 강등 컨트롤러는 쓰지
    /// 않는다.
    @Test func factoryWiresTheHeartbeatBesideTheUsageFile() async throws {
        let inputs = try inputs()
        try FileManager.default.createDirectory(at: inputs.usage.usageDirectory, withIntermediateDirectories: true)
        let heartbeat = BorrowControllerHeartbeatFile(
            url: inputs.usage.usageDirectory.appendingPathComponent("borrow-controller.json"))

        let degraded = build(inputs, audit: InMemoryAuditLog(), menubar: .some(nil))
        await degraded.tick(now: F.now)
        #expect(heartbeat.read() == .absent)

        let controller = build(inputs, audit: InMemoryAuditLog())
        await controller.tick(now: F.now)
        #expect(heartbeat.read() == .valid(tickedAt: F.now))
    }

    @Test func factoryDegradesOnEachUnusableInput() async throws {
        let inputs = try inputs()
        typealias Reason = BorrowController.WiringFailure
        let cases: [(String, (InMemoryAuditLog) -> BorrowController)] = [
            ("usage_environment_unresolved", { build(inputs, audit: $0, core: .failure(.usageEnvironmentUnresolved)) }),
            ("lane_lock_unavailable", { build(inputs, audit: $0, core: .failure(.core(.laneLockUnavailable))) }),
            (Reason.menubarUsagePathMissing.rawValue, { build(inputs, audit: $0, menubar: .some(nil)) }),
            (Reason.usagePathMismatch.rawValue, {
                build(inputs, audit: $0, menubar: inputs.home.appendingPathComponent("elsewhere/usage.json"))
            }),
            (Reason.accountHomeInvalid.rawValue, { build(inputs, audit: $0, accountHome: "") }),
            (Reason.accountHomeInvalid.rawValue, { build(inputs, audit: $0, accountHome: "relative/home") }),
        ]
        for (reason, make) in cases {
            let audit = InMemoryAuditLog()
            let controller = make(audit)
            #expect(await controller.state == .wiringUnavailable(reason: reason))
            await controller.tick()
            let events = audit.recorded()
            #expect(events.count == 1, "\(reason)")
            #expect(events.first?.event == BorrowController.Event.wiringUnavailable)
            #expect(events.first?.fields["reason"] == .string(reason))
        }
    }

    @Test func factoryDegradesWithoutTheLaneDirectory() async throws {
        let inputs = try inputs()
        let env = EngineEnv(vaultRoot: inputs.env.vaultRoot, runStateRoot: inputs.env.runStateRoot, laneConfigRoots: [:])
        let audit = InMemoryAuditLog()
        let controller = build(inputs, audit: audit, core: core(inputs, env: env, audit: audit))
        #expect(await controller.state == .wiringUnavailable(reason: LaneCoreUnavailable.core(.liveSlotUnderivable).reason))
        #expect(await controller.state == .wiringUnavailable(reason: "lane_slot_unavailable"))
        #expect(audit.recorded().count == 1)
    }

    /// 앱 팩토리는 계정 홈의 디렉터리 센서스를 레인 핵심의 센서스 자리에 채운다 — 메커니즘의 공유 점검이 그
    /// 자리를 본다. 채우기 전의 자리는 원인 없는 판정불가다.
    @Test(.offPool) func appFactoryInstallsTheDirectoryCensus() async throws {
        let inputs = try inputs()
        let audit = InMemoryAuditLog()
        let core = try InteractiveLaneCore(env: inputs.env, usage: inputs.usage, audit: audit,
                                           keychain: InMemoryKeychain())
        let missing = inputs.home.appendingPathComponent("missing-config-dir").path
        let causes: @Sendable () async -> [UndeterminedReason]? = {
            await OffPool.runNonThrowing {
                guard case .undeterminable(_, _, let causes) = core.borrowCensus.liveness(of: missing) else {
                    return nil
                }
                return causes
            }
        }
        #expect(await causes() == [])
        _ = build(inputs, audit: audit, core: .success(core))
        #expect(await causes()?.contains(.queryNonexistent) == true)
    }

    // MARK: 자격 파일 신호

    /// 레인 핵심의 조정자로 낸 재결속은 레인 라이브 슬롯을 쓴 뒤 자격 파일 수정 시각을 올리고, 요청자와 무관하게
    /// 스케줄러 행위자로 남긴다. 두 레인 모두 같은 신호를 쓴다.
    @Test(.offPool, arguments: [LaneID.cc, .cci])
    func appCoreSignalsLaneSwapsAsTheScheduler(lane: LaneID) async throws {
        let fixture = try RebindFixture(trash: trash, cci: true)
        let account = LoginKeychainAccount(environmentUser: nil, systemUserName: NSUserName()).name
        let slots = try InteractiveLaneCore.liveSlots(env: fixture.env, account: account)
        let keychain = InMemoryKeychain(seed: [
            try #require(slots[.cc]): Data(RebindFixture.liveBlob.utf8),
            try #require(slots[.cci]): Data(RebindFixture.liveBlob.utf8),
            VaultSlotNaming.accountSlot(slug: RebindFixture.slug("a"), account: account): Data(RebindFixture.parkingA.utf8),
            VaultSlotNaming.accountSlot(slug: RebindFixture.slug("b"), account: account): Data(RebindFixture.parkingB.utf8),
        ])
        let inventory = InventoryEnvironment(home: fixture.root.path,
                                             inventoryFile: fixture.root.appendingPathComponent("accounts.json"),
                                             leasesDirectory: fixture.root.appendingPathComponent("leases", isDirectory: true))
        let usage = UsageEnvironment(inventory: inventory, usageFile: fixture.root.appendingPathComponent("usage.json"))
        let credentials = URL(fileURLWithPath: loginCredentialsPath(forConfigDir: fixture.laneDirectory(lane).path))
        let past = Date(timeIntervalSince1970: 1_000_000_000)
        try Data("{}".utf8).write(to: credentials)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: credentials.path)
        let audit = InMemoryAuditLog()
        let core = try InteractiveLaneCore(env: fixture.env, usage: usage, audit: audit, keychain: keychain)

        let handle = core.coordinator.submit(MutationRequest(
            intent: .rebind(lane: lane, targetSlug: "b"), precondition: .expect(slug: "a", generation: 3),
            actor: .menubar, coalescingKey: .rebind(lane)))
        let sink = OutcomeSink()
        OffPool.observe { sink.set(await handle.outcome) }
        let outcome = await sink.wait(upTo: 30)
        guard case .applied? = outcome else {
            Issue.record("재결속이 끝나야 한다: \(String(describing: outcome))")
            return
        }

        let touches = audit.recorded().filter { $0.event == LaneCredentialsSignal.event }
        #expect(touches == [AuditEvent(event: LaneCredentialsSignal.event, actor: .scheduler, fields: [
            "lane": .string(lane.rawValue), "outcome": .string("touched"), "live_session_signal": .bool(true)])])
        let modified = try FileManager.default.attributesOfItem(atPath: credentials.path)[.modificationDate] as? Date
        #expect(modified != past)
    }

    /// CLI 팩토리의 차용 배선은 CLI 행위자의 신호를 받는다. 그 배선은 로그인 키체인 파일을 여는 저장소를 쓰므로
    /// 시험은 조립 원문으로 확인한다. 앱 핵심은 스케줄러 행위자의 신호를 두 기전에 함께 넘긴다.
    @Test func factoriesFixTheSignalActor() throws {
        let root = packageRootDirectory()
        let assembly = try String(contentsOf: root
            .appendingPathComponent("Sources/CCLaneKit/Borrow/BorrowAssembly.swift"), encoding: .utf8)
        let cli = try #require(assembly.range(of: "extension BorrowCommandCore {"))
        let signal = #"credentialsSignal: LaneCredentialsSignal\(touching: LaneCredentialsUtimesTouch\(\), audit: audit,\s+actor: \.(\w+)\)"#
        let cliFactory = String(assembly[cli.upperBound...])
        let cliMatch = try #require(cliFactory.firstMatch(of: try Regex(signal)))
        #expect(cliMatch.output[1].substring == "cli")
        #expect(String(assembly[..<cli.lowerBound]).firstMatch(of: try Regex(signal)) == nil)

        let core = try String(contentsOf: root
            .appendingPathComponent("Sources/CCLaneKit/Scheduler/InteractiveLaneRuntime.swift"), encoding: .utf8)
        #expect(core.firstMatch(of: try Regex(
            #"let credentialsSignal = LaneCredentialsSignal\(touching: LaneCredentialsUtimesTouch\(\), audit: audit,\s+actor: \.scheduler\)"#)) != nil)
        #expect(core.firstMatch(of: try Regex(
            #"clock: clock, census: borrowCensus, credentialsSignal: credentialsSignal,\s+approvalSignal: approvalSignal\)"#)) != nil)
        #expect(core.contains("liveSlots: liveSlots,\n                                               credentialsSignal: credentialsSignal)"))
    }

    /// 계정 이동 승인 신호도 행위자를 고정한다. CLI 는 알림 자리 없이 `.cli`, 앱 핵심은 알림 자리를 쥔 `.scheduler`
    /// 이며, 두 쪽 모두 볼트 사본 목록에서 승인 열쇠를 만든다.
    @Test func factoriesFixTheApprovalSignalActor() throws {
        let root = packageRootDirectory()
        let assembly = try String(contentsOf: root
            .appendingPathComponent("Sources/CCLaneKit/Borrow/BorrowAssembly.swift"), encoding: .utf8)
        let cli = try #require(assembly.range(of: "extension BorrowCommandCore {"))
        let signal = #"AccountMoveApprovalSignal\(\s+snapshots: \{ \(\) throws\(VaultError\) in try AccountSnapshotStore\(layout: (?:env\.)?vault\)\.listSnapshots\(\) \},\s+audit: audit, actor: \.(\w+), home: (\w+(?:\(\))?), notices: (\w+)\)"#
        let cliMatch = try #require(String(assembly[cli.upperBound...]).firstMatch(of: try Regex(signal)))
        #expect(cliMatch.output[1].substring == "cli")
        #expect(cliMatch.output[3].substring == "nil")
        #expect(String(assembly[..<cli.lowerBound]).firstMatch(of: try Regex(signal)) == nil)

        let core = try String(contentsOf: root
            .appendingPathComponent("Sources/CCLaneKit/Scheduler/InteractiveLaneRuntime.swift"), encoding: .utf8)
        let coreMatch = try #require(core.firstMatch(of: try Regex(signal)))
        #expect(coreMatch.output[1].substring == "scheduler")
        #expect(coreMatch.output[2].substring == "accountMoveHome")
        #expect(coreMatch.output[3].substring == "accountMoveNotices")
    }

    // MARK: CLI 팩토리

    private func cliCore(_ inputs: Inputs, audit: InMemoryAuditLog) -> BorrowCommandCore {
        BorrowCommandCore.production(env: inputs.env, usageEnvironment: inputs.usage, audit: audit,
                                     accountHome: inputs.home.path, policyConfigFile: inputs.policy)
    }

    /// CLI 조정자의 주 슬롯은 `.migrate` 를 홈 결합 기구로 보낸다 — 예약 행이 없는 인벤토리에서 그 기구의 0단계
    /// 거부가 나오고, 플래그는 켜지지 않는다. 고지 흐름은 받은 정책 설정 파일에 동의를 먼저 기록한다.
    @Test func cliFactoryMainSlotTakesMigrate() async throws {
        let inputs = try inputs()
        let report = await cliCore(inputs, audit: InMemoryAuditLog())
            .enable(input: ConfirmationInput(flagGiven: true))
        #expect(report.err == ["cc-lane: 거부: home_not_reserved"])
        #expect(report.exit == 1)
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: inputs.policy))
                                    as? [String: Any])
        let entry = (root["consent"] as? [String: Any])?["borrow-enable"] as? [String: Any]
        #expect(entry?["version"] as? Int == 1)
        #expect(root["borrow"] == nil)
        #expect(FeatureConsent(file: inputs.policy).hasCurrent(.borrowEnable))
    }

    /// 생산 조립의 고지 흐름은 같은 정책 설정 파일의 동의를 본다 — 동의가 없고 확인 수단이 없으면 아무것도 쓰지
    /// 않고 거절한다.
    @Test func cliFactoryRefusesWithoutConsent() async throws {
        let inputs = try inputs()
        let enable = await cliCore(inputs, audit: InMemoryAuditLog()).enable()
        #expect(enable == BorrowCommandReport(exit: 1, out: [], err: ["cc-lane: 거부: consent_required"]))
        #expect(!FileManager.default.fileExists(atPath: inputs.policy.path))
    }

    /// CLI 팩토리는 앱 컨트롤러가 쓰는 같은 생존 신호 파일을 읽고, 인벤토리 환경의 라우터 임대 표로 분류하며,
    /// 받은 감사 기록기에 행을 쓴다.
    @Test func cliFactoryReadsTheHeartbeatAndTheLeaseTable() throws {
        let inputs = try inputs()
        let audit = InMemoryAuditLog()
        let core = cliCore(inputs, audit: audit)
        let signal = try #require(core.controllerSignal as? BorrowControllerHeartbeatFile)
        #expect(BorrowAssembly.samePath(signal.url, BorrowControllerHeartbeatFile.file(
            usageDirectory: inputs.usage.usageDirectory)))
        #expect(BorrowAssembly.samePath(signal.url, inputs.usage.usageDirectory
            .appendingPathComponent("borrow-controller.json")))
        let leases = try #require(core.leases as? BorrowRouterLeases)
        #expect(BorrowAssembly.samePath(leases.table.leasesDirectory, inputs.usage.inventory.leasesDirectory))
        #expect((core.audit as? InMemoryAuditLog) === audit)
    }

    /// 앱 팩토리는 조정자도 레인 잠금도 만들지 않고 레인 핵심의 것을 쓴다. 홈 결합 기구는 CLI 팩토리에만 있고,
    /// 레인 핵심도 그것을 쓰지 않는다.
    @Test func appFactoryBuildsNoCoordinatorOrLock() throws {
        let root = packageRootDirectory()
        let text = try String(contentsOf: root
            .appendingPathComponent("Sources/CCLaneKit/Borrow/BorrowAssembly.swift"), encoding: .utf8)
        let app = try #require(text.range(of: "extension BorrowController {"))
        let cli = try #require(text.range(of: "extension BorrowCommandCore {"))
        let appFactory = String(text[app.upperBound..<cli.lowerBound])
        #expect(!appFactory.contains("MutationCoordinator.production("))
        #expect(appFactory.range(of: #"\bLaneLock\("#, options: .regularExpression) == nil)
        #expect(!appFactory.contains("HomeBindingMechanism"))
        #expect(text[cli.upperBound...].contains("HomeBindingMechanism("))
        let core = try String(contentsOf: root
            .appendingPathComponent("Sources/CCLaneKit/Scheduler/InteractiveLaneRuntime.swift"), encoding: .utf8)
        #expect(!core.contains("HomeBindingMechanism"))
    }

    /// `status` 는 잠금 파일도 열지 않고, 조정자를 만들지 않는다.
    @Test func cliStatusOpensNoLock() throws {
        let inputs = try inputs()
        let audit = InMemoryAuditLog()
        let report = cliCore(inputs, audit: audit).status()
        #expect(report.exit == 0)
        #expect(report.out.first == "단계: none")
        #expect(!FileManager.default.fileExists(atPath: inputs.vault.appendingPathComponent("cc-lane.lock").path))
        #expect(audit.recorded().isEmpty)
    }

    /// 앱이 결합 능력이 있는 조정자를 만들 길을 막는다 — 앱의 어느 파일도 CLI 코어나 홈 결합 기구를 쓰지 않는다.
    @Test func appSourcesNeverUseTheCLICoreOrHomeBinding() throws {
        let root = packageRootDirectory().appendingPathComponent("Sources/CCLaneApp", isDirectory: true)
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("BorrowCommandCore"), "\(file.lastPathComponent)")
            #expect(!text.contains("HomeBindingMechanism"), "\(file.lastPathComponent)")
        }
    }

    @Test func samePathComparesStandardizedPaths() {
        let a = URL(fileURLWithPath: "/tmp/x/../state/cc-lane/usage.json")
        let b = URL(fileURLWithPath: "/tmp/state/cc-lane/usage.json")
        #expect(BorrowAssembly.samePath(a, b))
        #expect(!BorrowAssembly.samePath(b, URL(fileURLWithPath: "/tmp/state/cc-lane/other.json")))
    }
}

private extension Int64 {
    /// 음수 쪽으로 내리는 나눗셈.
    func floorDivided(by divisor: Int64) -> Int64 {
        let quotient = self / divisor
        return (self % divisor != 0 && (self < 0) != (divisor < 0)) ? quotient - 1 : quotient
    }
}
