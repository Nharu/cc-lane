import Testing
import Foundation
@testable import CCLaneKit

/// 조립. 핵심의 지정 init 에 차용 키체인 가짜를 넣는다 — 로그인 키체인과 실제 상태 디렉터리에 닿는 경로가
/// 없다.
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

        /// 핵심이 읽는 차용 기록. 사용량 파일과 같은 디렉터리에 있다.
        var borrowRecordFile: URL { usage.usageDirectory.appendingPathComponent("borrow.json") }
        var policyConfigFile: URL { fixture.root.appendingPathComponent("cc-swap.config.json") }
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

    private func daemonLock(_ rig: Rig) -> DaemonLock {
        do {
            return try DaemonLock.acquireHeld(vaultDirectory: rig.daemonDir)
        } catch {
            fatalError("데몬 락을 잡지 못했다: \(error)")
        }
    }

    private func assemble(_ rig: Rig, env: EngineEnv? = nil, legacyField: String = legacyName,
                          clocks: SteppedSchedulerClocks = SteppedSchedulerClocks())
        throws(RuntimeAssemblyError) -> InteractiveLaneRuntime {
        try InteractiveLaneRuntime(
            env: env ?? rig.env, inventory: rig.inventory, usage: rig.usage, accountHome: rig.home.path,
            legacyGenerationField: legacyField, policyConfigFile: rig.policyConfigFile, daemonLock: daemonLock(rig),
            audit: rig.audit, notices: RecordingNoticeSink(), clocks: clocks,
            keychain: ScriptedBorrowKeychain(seed: [:]))
    }

    private func makeCore(_ rig: Rig) throws(CoreAssemblyError) -> InteractiveLaneCore {
        try InteractiveLaneCore(env: rig.env, usage: rig.usage, audit: rig.audit,
                                keychain: ScriptedBorrowKeychain(seed: [:]))
    }

    private func assemble(_ rig: Rig, core: InteractiveLaneCore,
                          legacyField: String = legacyName) throws(RuntimeAssemblyError) -> InteractiveLaneRuntime {
        try InteractiveLaneRuntime(
            core: core, inventory: rig.inventory, accountHome: rig.home.path, legacyGenerationField: legacyField,
            policyConfigFile: rig.policyConfigFile, daemonLock: daemonLock(rig), audit: rig.audit,
            notices: RecordingNoticeSink(), clocks: SteppedSchedulerClocks())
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
                env: rig.env, inventory: rig.inventory, usage: rig.usage, accountHome: rig.home.path,
                legacyGenerationField: "notALegacyField", policyConfigFile: rig.policyConfigFile,
                daemonLock: daemonLock, audit: rig.audit, notices: RecordingNoticeSink(),
                clocks: SteppedSchedulerClocks(), keychain: ScriptedBorrowKeychain(seed: [:]))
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
                env: rig.env, inventory: rig.inventory, usage: rig.usage, accountHome: rig.home.path,
                legacyGenerationField: "notALegacyField", policyConfigFile: rig.policyConfigFile,
                daemonLock: daemonLock, audit: rig.audit, notices: RecordingNoticeSink(),
                clocks: SteppedSchedulerClocks(), keychain: ScriptedBorrowKeychain(seed: [:]))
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
        let slots = try InteractiveLaneCore.liveSlots(env: rig.env, account: "tester")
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

    /// 핵심의 키체인 계정은 차용 팩토리가 쓰던 규칙과 같다 — 환경 변수가 아니라 시스템 사용자 이름이다.
    @Test func coreAccountFollowsTheLoginKeychainRule() throws {
        let rig = try makeRig()
        let core = try makeCore(rig)
        #expect(core.account == LoginKeychainAccount(environmentUser: nil, systemUserName: NSUserName()).name)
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

    // MARK: - 두 단계

    /// 런타임 조립이 성공하면 런타임의 조정자는 핵심의 조정자 그 객체다.
    @Test func runtimeSharesTheCoreCoordinator() throws {
        let rig = try makeRig()
        let core = try makeCore(rig)
        let runtime = try assemble(rig, core: core)
        #expect(runtime.coordinator === core.coordinator)
    }

    /// 런타임 조립만 실패해도 차용 컨트롤러는 핵심 위에서 만들어지고, 핵심의 조정자로 제출한다. 게이트가
    /// 없으므로 보고하지 않는다.
    @Test func borrowTicksOnTheCoreWhenRuntimeAssemblyFails() async throws {
        let rig = try makeRig()
        let core = try makeCore(rig)
        do throws(RuntimeAssemblyError) {
            _ = try assemble(rig, core: core, legacyField: "")
            Issue.record("빈 이름은 거부된다")
        } catch {
            #expect(error == .legacyFieldRejected)
        }
        try BorrowRecordCodec.encode(BorrowRecordTests.record(.intent(.admit))).write(to: rig.borrowRecordFile)

        let controller = BorrowController.production(
            core: .success(core), gate: nil, audit: rig.audit, accountHome: rig.home.path,
            menubarUsageFile: rig.usage.usageFile, policyConfigFile: rig.policyConfigFile)
        #expect(await controller.state == .ready)
        await controller.tick(now: BorrowPolicyFixture.now)
        let report = try #require(await controller.takeTickReport())
        let submitted = try #require(report.submitted)
        #expect(submitted.intent == .reconcileBorrow(lane: .cc))
        #expect(!report.lockBusySkipped)
        #expect(rig.audit.last(event: "scheduler_safe_idle_latched") == nil)
    }

    /// 핵심이 없으면 차용은 그 사유로 강등한다.
    @Test func missingCoreDegradesBorrowWithItsReason() async throws {
        let rig = try makeRig()
        for (unavailable, reason) in [(LaneCoreUnavailable.core(.laneLockUnavailable), "lane_lock_unavailable"),
                                      (.core(.liveSlotUnderivable), "lane_slot_unavailable"),
                                      (.usageEnvironmentUnresolved, "usage_environment_unresolved")] {
            let controller = BorrowController.production(
                core: .failure(unavailable), gate: nil, audit: rig.audit, accountHome: rig.home.path,
                menubarUsageFile: rig.usage.usageFile, policyConfigFile: rig.policyConfigFile)
            #expect(await controller.state == .wiringUnavailable(reason: reason))
        }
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

    /// 조립 런타임의 스케줄러는 받은 정책 설정 파일로 자동 스왑 스위치를 읽는다. 키 없는 설치(파일 없음)에서 첫
    /// 틱은 사실을 모으지 않고 `auto_swap_disabled` 로 보류한다.
    @Test func missingPolicyConfigHoldsTheFirstTick() throws {
        let rig = try makeRig()
        #expect(!FileManager.default.fileExists(atPath: rig.policyConfigFile.path))
        let runtime = try assemble(rig)
        runtime.scheduler.runTick()
        let hold = try #require(rig.audit.last(event: "scheduler_hold"))
        #expect(hold.fields["reason"] == .string("auto_swap_disabled"))
        #expect(rig.audit.last(event: "scheduler_submitted") == nil)
    }

    /// 스위치만 `true` 이고 동의가 없는 설정 파일도 같은 보류다.
    @Test func switchWithoutConsentHoldsTheFirstTick() throws {
        let rig = try makeRig()
        try Data(#"{"autoSwap":{"enabled":true}}"#.utf8).write(to: rig.policyConfigFile)
        let runtime = try assemble(rig)
        runtime.scheduler.runTick()
        let hold = try #require(rig.audit.last(event: "scheduler_hold"))
        #expect(hold.fields["reason"] == .string("auto_swap_disabled"))
    }

    // MARK: - 틱 미시작

    /// 시작하지 않은 런타임은 조립 시각부터 잰다.
    @Test func overdueCountsFromAssemblyWithoutATick() throws {
        let rig = try makeRig()
        let clocks = SteppedSchedulerClocks()
        let runtime = try assemble(rig, clocks: clocks)
        clocks.awake(119)
        #expect(runtime.tickStartOverdue() == nil)
        clocks.awake(1)
        #expect(runtime.tickStartOverdue() == .seconds(120))
    }

    /// 마지막 틱 시작부터 잰다.
    @Test func overdueCountsFromTheLastTickStart() throws {
        let rig = try makeRig()
        let clocks = SteppedSchedulerClocks()
        let runtime = try assemble(rig, clocks: clocks)
        clocks.awake(60)
        runtime.scheduler.runTick()
        clocks.awake(119)
        #expect(runtime.tickStartOverdue() == nil)
        clocks.awake(1)
        #expect(runtime.tickStartOverdue() == .seconds(120))
    }

    /// 도는 틱이 있으면 묻지 않는다 — 멈춘 틱은 watchdog 의 몫이다.
    @Test func runningTickIsNotOverdue() throws {
        let rig = try makeRig()
        let clocks = SteppedSchedulerClocks()
        let runtime = try assemble(rig, clocks: clocks)
        let seq = runtime.heartbeat.begin(at: clocks.suspending())
        clocks.awake(600)
        #expect(runtime.tickStartOverdue() == nil)
        runtime.heartbeat.end(seq)
        #expect(runtime.tickStartOverdue() == .seconds(600))
    }

    /// 깨어남 힌트는 기준 시각을 깨어난 때로 민다.
    @Test func wakeMovesTheOverdueMark() throws {
        let rig = try makeRig()
        let clocks = SteppedSchedulerClocks()
        let runtime = try assemble(rig, clocks: clocks)
        clocks.awake(100)
        runtime.noteWake()
        clocks.awake(119)
        #expect(runtime.tickStartOverdue() == nil)
        clocks.awake(1)
        #expect(runtime.tickStartOverdue() == .seconds(120))
    }

    /// 잠자기는 일시 중지 시계를 세우지 않으므로 그것을 건너 보고하지 않는다.
    @Test func sleepIsNotOverdue() throws {
        let rig = try makeRig()
        let clocks = SteppedSchedulerClocks()
        let runtime = try assemble(rig, clocks: clocks)
        clocks.advance(wall: 3600, suspending: 0, continuous: 3600)
        #expect(runtime.tickStartOverdue() == nil)
    }

    // MARK: - 종료

    /// 보고 경로로 건 래치는 종료 비우기 뒤 디스크에 있다.
    @Test func terminationDrainLeavesTheLatchOnDisk() throws {
        let rig = try makeRig()
        let runtime = try assemble(rig)
        runtime.gate.report(.fault(.rollbackFailedStateUnknown(
            RollbackFailure(lane: .cc, stage: "restore", cause: .other("injected")))), from: .scheduler)
        runtime.drainForTermination()

        guard case .engaged(let incident, _, _) = runtime.gate.state else {
            Issue.record("보고가 래치를 걸어야 한다")
            return
        }
        let reloaded = SafeIdleGate.load(paths: SchedulerPaths(vaultRoot: rig.env.vaultRoot), audit: InMemoryAuditLog(),
                                         notices: NoticeGate(sink: RecordingNoticeSink()))
        guard case .engaged(let onDisk, _, _) = reloaded.state else {
            Issue.record("종료 비우기 뒤 래치 파일이 디스크에 있어야 한다")
            return
        }
        #expect(onDisk.id == incident.id)
        #expect(onDisk.kind == .rollbackStateUnknown)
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
