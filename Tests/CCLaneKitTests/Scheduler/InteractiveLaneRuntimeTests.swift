import Testing
import Foundation
@testable import CCLaneKit

/// 조립. 지정 init 에 차용 키체인 가짜와 발행자 가짜를 넣는다 — 로그인 키체인과 실제 상태 디렉터리에
/// 닿는 경로가 없다.
@Suite struct InteractiveLaneRuntimeTests {
    private let trash = FixtureTrash()
    private static let legacyName = "ccSwap" + "Generation"

    private struct Rig {
        let fixture: RebindFixture
        let env: EngineEnv
        let inventory: InventoryEnvironment
        let usage: UsageEnvironment
        let home: URL
        let daemonDir: URL
        let audit = InMemoryAuditLog()

        var borrowRecordFile: URL { fixture.root.appendingPathComponent("borrow.json") }
    }

    private func makeRig() throws -> Rig {
        let fixture = try RebindFixture(trash: trash)
        let fm = FileManager.default
        let cci = fixture.root.appendingPathComponent("lane-cci", isDirectory: true)
        try fm.createDirectory(at: cci, withIntermediateDirectories: true)
        let env = EngineEnv(vaultRoot: fixture.env.vaultRoot, runStateRoot: fixture.env.runStateRoot,
                            laneConfigRoots: ["cc": fixture.env.laneConfigRoots["cc"]!, "cci": cci])
        let home = fixture.root.appendingPathComponent("home", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        let inventory = InventoryEnvironment(home: home.path,
                                             inventoryFile: fixture.root.appendingPathComponent("accounts.json"),
                                             leasesDirectory: fixture.root.appendingPathComponent("leases", isDirectory: true))
        let usage = UsageEnvironment(inventory: inventory, usageFile: fixture.root.appendingPathComponent("usage.json"),
                                     trackerPlist: fixture.root.appendingPathComponent("tracker.plist"))
        let daemonDir = fixture.root.appendingPathComponent("daemon", isDirectory: true)
        try fm.createDirectory(at: daemonDir, withIntermediateDirectories: true)
        return Rig(fixture: fixture, env: env, inventory: inventory, usage: usage, home: home, daemonDir: daemonDir)
    }

    private func assemble(_ rig: Rig, env: EngineEnv? = nil,
                          legacyField: String = legacyName) throws(RuntimeAssemblyError) -> InteractiveLaneRuntime {
        let daemonLock: DaemonLock
        do {
            daemonLock = try DaemonLock.acquireHeld(vaultDirectory: rig.daemonDir)
        } catch {
            fatalError("데몬 락을 잡지 못했다: \(error)")
        }
        return try InteractiveLaneRuntime(
            env: env ?? rig.env, inventory: rig.inventory, usage: rig.usage, keychainAccount: "tester",
            borrowRecordFile: rig.borrowRecordFile, borrowPoolFile: rig.fixture.env.vault.poolFile,
            accountHome: rig.home.path, legacyGenerationField: legacyField, daemonLock: daemonLock,
            audit: rig.audit, notices: RecordingNoticeSink(), clocks: SteppedSchedulerClocks(),
            keychain: ScriptedBorrowKeychain(seed: [:]), publisher: FakeBorrowPublisher())
    }

    /// `error` 의 정적 타입을 잡는다. `type(of:)` 는 존재 상자를 연 동적 타입을 돌려주므로 쓸 수 없다.
    /// 인자를 맨 `T` 로 받으면 컴파일러가 존재 타입 인자를 암묵적으로 열어(SE-0352) 동적 타입이 `T` 가 되므로,
    /// 한 원소 배열로 감싸 받는다 — 배열 원소는 열리지 않는다.
    private func staticType<T>(of _: [T]) -> T.Type { T.self }

    /// `throws` 로만 선언된 단계. do 본문에 섞이면 `error` 의 정적 타입이 넓어진다.
    private func untypedStep() throws {}

    // MARK: - typed throws

    /// `throws(...)` 절 없는 do/catch 라도 본문이 조립 init 만 부르면 `error` 의 정적 타입은 조립 오류다.
    @Test func plainCatchOverAssemblyOnlyInfersAssemblyError() throws {
        let rig = try makeRig()
        let daemonLock = try DaemonLock.acquireHeld(vaultDirectory: rig.daemonDir)
        do {
            _ = try InteractiveLaneRuntime(
                env: rig.env, inventory: rig.inventory, usage: rig.usage, keychainAccount: "tester",
                borrowRecordFile: rig.borrowRecordFile, borrowPoolFile: rig.fixture.env.vault.poolFile,
                accountHome: rig.home.path, legacyGenerationField: "notALegacyField", daemonLock: daemonLock,
                audit: rig.audit, notices: RecordingNoticeSink(), clocks: SteppedSchedulerClocks(),
                keychain: ScriptedBorrowKeychain(seed: [:]), publisher: FakeBorrowPublisher())
            Issue.record("거부된 레거시 필드는 조립 실패여야 한다")
        } catch {
            #expect(ObjectIdentifier(staticType(of: [error])) == ObjectIdentifier(RuntimeAssemblyError.self))
            #expect(ObjectIdentifier(staticType(of: [error])) != ObjectIdentifier((any Error).self))
        }
    }

    /// 같은 본문 앞에 `any Error` 를 던지는 `try` 가 하나 더 있으면 `error` 의 정적 타입은 `any Error` 다.
    /// 조립 시험이 `throws(RuntimeAssemblyError)` 절을 붙이는 이유다.
    @Test func plainCatchWithUntypedTryWidensToAnyError() throws {
        let rig = try makeRig()
        let daemonLock = try DaemonLock.acquireHeld(vaultDirectory: rig.daemonDir)
        do {
            try untypedStep()
            _ = try InteractiveLaneRuntime(
                env: rig.env, inventory: rig.inventory, usage: rig.usage, keychainAccount: "tester",
                borrowRecordFile: rig.borrowRecordFile, borrowPoolFile: rig.fixture.env.vault.poolFile,
                accountHome: rig.home.path, legacyGenerationField: "notALegacyField", daemonLock: daemonLock,
                audit: rig.audit, notices: RecordingNoticeSink(), clocks: SteppedSchedulerClocks(),
                keychain: ScriptedBorrowKeychain(seed: [:]), publisher: FakeBorrowPublisher())
            Issue.record("거부된 레거시 필드는 조립 실패여야 한다")
        } catch {
            #expect(ObjectIdentifier(staticType(of: [error])) == ObjectIdentifier((any Error).self))
            #expect(String(reflecting: staticType(of: [error])) == String(reflecting: (any Error).self))
            #expect(ObjectIdentifier(type(of: error)) == ObjectIdentifier(RuntimeAssemblyError.self))
        }
    }

    @Test func typedCatchSeesAssemblyError() throws {
        let rig = try makeRig()
        do throws(RuntimeAssemblyError) {
            _ = try assemble(rig, legacyField: LaneGenerationWriter.laneKey)
            Issue.record("레인 generation 키는 레거시 필드가 아니다")
        } catch {
            #expect(ObjectIdentifier(staticType(of: [error])) == ObjectIdentifier(RuntimeAssemblyError.self))
            #expect(error == .legacyFieldRejected)
        }
    }

    // MARK: - 재료

    @Test func bothLanesGetLiveSlotsFromTheirConfigDirectories() throws {
        let rig = try makeRig()
        let slots = try InteractiveLaneRuntime.liveSlots(env: rig.env, account: "tester")
        #expect(Set(slots.keys) == [.cc, .cci])
        for lane in [LaneID.cc, LaneID.cci] {
            let root = try rig.env.laneConfigRoot(lane.rawValue)
            guard case .service(let service) = LoginSlotNaming.service(forConfigDir: root.path) else {
                Issue.record("픽스처 경로에서 슬롯 이름이 나와야 한다")
                continue
            }
            #expect(slots[lane] == KeychainSlot(service: service, account: "tester"))
        }
    }

    @Test func missingLaneIsLiveSlotUnderivable() throws {
        let rig = try makeRig()
        do throws(RuntimeAssemblyError) {
            _ = try assemble(rig, env: rig.fixture.env)
            Issue.record("레인 cci 가 없으면 조립 실패여야 한다")
        } catch {
            #expect(error == .liveSlotUnderivable)
        }
    }

    @Test func rejectedLegacyFieldIsAssemblyFailure() throws {
        let rig = try makeRig()
        do throws(RuntimeAssemblyError) {
            _ = try assemble(rig, legacyField: "")
            Issue.record("빈 이름은 거부된다")
        } catch {
            #expect(error == .legacyFieldRejected)
        }
    }

    /// 운영 팩토리는 설정을 받지 않아 조정자는 기본 설정으로 돈다. watchdog 임계도 같은 기본값에서 나온다.
    @Test func watchdogDerivesFromTheDefaultConfig() throws {
        let rig = try makeRig()
        let runtime = try assemble(rig)
        let config = CoordinatorConfig()
        #expect(runtime.config.stuckDeadline == config.stuckDeadline)
        #expect(runtime.config.rollbackBudget == config.rollbackBudget)
        #expect(runtime.thresholds == WatchdogThresholds(config: config, schedulerPeriod: InteractiveScheduler.period))
        #expect(runtime.thresholds.mutation == config.stuckDeadline + config.rollbackBudget + .seconds(30))
    }

    /// 운영 발행자는 `usage.json` 을 쓰지 않는 증인이다. 차용 기록이 없으면 대기 오류를 던지고 사용량 파일을
    /// 만들지 않는다.
    @Test func productionPublisherIsTheNonWritingWitness() throws {
        let rig = try makeRig()
        let witness = InteractiveLaneRuntime.productionPublisher(env: rig.env, usage: rig.usage,
                                                                 borrowRecordFile: rig.borrowRecordFile)
        #expect(throws: PublishedHomeWitness.Waiting.recordUnavailable) {
            try witness.publishOnce(now: Date())
        }
        #expect(!FileManager.default.fileExists(atPath: rig.usage.usageFile.path))
    }

    // MARK: - 배선

    /// 활성 차용 기록 아래에서 레인 `cc` 리바인드가 메커니즘에 닿기 전에 거부된다 — 배선이 실렸다.
    @Test func borrowWiringRefusesRebindWhileBorrowed() async throws {
        let rig = try makeRig()
        try BorrowRecordCodec.encode(BorrowRecordTests.record(.borrowed(.steady))).write(to: rig.borrowRecordFile)
        let runtime = try assemble(rig)

        let handle = runtime.coordinator.submit(MutationRequest(intent: .rebind(lane: .cc, targetSlug: "b"),
                                                                precondition: .expect(slug: "a", generation: 3),
                                                                actor: .scheduler, coalescingKey: .rebind(.cc)))
        #expect(await handle.outcome == .fault(.laneHeldByBorrow(.borrowed(.steady))))
        #expect(try rig.fixture.binding()?.slug == "a")
    }

    /// 래치는 스케줄러보다 먼저 load 된다. 첫 틱은 래치를 보고 아무것도 모으지 않는다.
    @Test func latchIsLoadedBeforeTheScheduler() throws {
        let rig = try makeRig()
        let earlier = SafeIdleGate.load(paths: SchedulerPaths(vaultRoot: rig.env.vaultRoot), audit: InMemoryAuditLog(),
                                        notices: NoticeGate(sink: RecordingNoticeSink()))
        earlier.engage(.rollbackStateUnknown, evidenceKey: "rollback_state_unknown:fixture", detail: LatchDetail())
        earlier.drainIO()

        let runtime = try assemble(rig)
        guard case .engaged(let incident, _, true) = runtime.gate.state else {
            Issue.record("디스크의 래치를 조립이 load 해야 한다")
            return
        }
        #expect(incident.kind == .rollbackStateUnknown)

        runtime.scheduler.runTick()
        let hold = try #require(rig.audit.last(event: "scheduler_hold"))
        #expect(hold.fields["reason"] == .string("latched"))
    }

    @Test func startAndStopRunWatchdogFirst() throws {
        let rig = try makeRig()
        let runtime = try assemble(rig)
        runtime.start()
        runtime.scheduler.drain()
        runtime.stop()
        runtime.stop()
        runtime.scheduler.drain()
        #expect(runtime.gate.state == .clear)
    }
}
