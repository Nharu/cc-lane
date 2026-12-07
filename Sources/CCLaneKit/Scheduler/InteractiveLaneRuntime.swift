import Foundation
import os

/// 조립 실패.
package enum RuntimeAssemblyError: Error, Equatable {
    /// 레거시 도구에 양보한 필드 이름으로 받아들일 수 없는 이름이다.
    case legacyFieldRejected
    /// 스케줄러 상태 디렉터리를 만들지 못했다.
    case schedulerDirectoryUnavailable
    /// 레인 락 파일을 열지 못했다.
    case laneLockUnavailable
    /// 레인 설정 루트를 얻지 못했거나 그 경로에서 라이브 슬롯 이름을 만들 수 없다.
    case liveSlotUnderivable
}

/// 레인 핵심의 조립 실패.
package enum CoreAssemblyError: Error, Equatable, Sendable {
    /// 레인 락 파일을 열지 못했다.
    case laneLockUnavailable
    /// 레인 설정 루트를 얻지 못했거나 그 경로에서 라이브 슬롯 이름을 만들 수 없다.
    case liveSlotUnderivable
}

/// 레인 핵심이 없는 이유. 앱의 레인 칸과 차용 강등이 같은 값을 싣는다.
///
/// 사용량 환경 미해석은 핵심 조립보다 먼저 앱이 판정하므로 `CoreAssemblyError` 의 사례가 아니다.
package enum LaneCoreUnavailable: Error, Equatable, Sendable {
    case core(CoreAssemblyError)
    case usageEnvironmentUnresolved

    /// 감사 행과 차용 강등 사유의 안정 문자열.
    package var reason: String {
        switch self {
        case .core(.laneLockUnavailable): return "lane_lock_unavailable"
        case .core(.liveSlotUnderivable): return "lane_slot_unavailable"
        case .usageEnvironmentUnresolved: return "usage_environment_unresolved"
        }
    }
}

/// 대화형 레인의 핵심. 앱 프로세스의 레인 잠금 하나와 조정자 하나를 여기서 만든다.
///
/// 키체인 저장소, 레인 잠금, 그 잠금의 차용 탐침, 차용 배선, 운영 팩토리로 만든 조정자를 담는다.
/// 런타임과 차용 컨트롤러가 이것을 나눠 쓴다 — 레인 잠금은 이 조립에서 정확히 한 번 열리고, 조정자도
/// 정확히 하나다. 런타임 조립(스케줄러 디렉터리·래치·스케줄러·watchdog)이 실패해도 핵심은 남아 차용이
/// 그 위에서 돈다.
///
/// 키체인 저장소와 생성기를 만드는 파일은 이 하나뿐이다. 나머지 스케줄러 파일은 파일·sysctl·
/// `kill(pid, 0)` 만 읽는다.
package final class InteractiveLaneCore: Sendable {
    /// 앱 프로세스의 하나뿐인 조정자. 스케줄러와 차용이 모두 이것으로 제출한다.
    package let coordinator: MutationCoordinator
    let env: EngineEnv
    let usage: UsageEnvironment
    /// 스왑 메커니즘과 차용 메커니즘이 함께 쓰는 키체인 계정.
    let account: String
    /// 조정자가 쥔 레인 잠금의 탐침. 매번 새 기술자로 보므로 조정자의 보유가 보인다.
    let lockProbe: any BorrowLockProbing
    let borrowRecords: BorrowRecordFile
    let borrowUsage: BorrowUsageFile
    let borrowInventory: BorrowInventoryFile
    let homeOrg: BorrowVaultHomeOrg
    let leaseTable: RouterLeaseTable
    /// 벽시계(epoch 초).
    let clock: @Sendable () -> Int64
    /// 차용 메커니즘이 공유 점검에서 기증자 디렉터리를 다시 잴 센서스 자리.
    let borrowCensus: BorrowCensusSlot
    /// 계정 이동 승인 알림 자리. 앱이 알림 큐로 채운다.
    let accountMoveNotices: AccountMoveNoticeSlot
    /// 계약 검사가 실행 파일 후보를 찾을 계정 홈 자리.
    let accountMoveHome: AccountMoveHomeSlot
    /// 차용 기전과 시작 진입점이 함께 쓰는 계정 이동 승인 신호.
    let approvalSignal: AccountMoveApprovalSignal

    /// 제품 조립. 로그인 키체인 파일을 `security` 로 다루는 저장소를 만든다.
    ///
    /// `accountHome` 은 공유 차용의 기구가 기증자 디렉터리를 다시 잴 센서스의 홈 — 사용자 데이터베이스의 절대
    /// 홈 — 이다. 이 타깃은 그 값을 스스로 조회하지 않는다. 절대 경로가 아니면 센서스 자리를 비워 두고, 계정
    /// 홈을 받는 앱 컨트롤러 팩토리가 채운다 — 조립은 실패하지 않는다.
    package static func production(env: EngineEnv, usage: UsageEnvironment, keychainPath: String,
                                   audit: any AuditLogWriting,
                                   accountHome: String = "") throws(CoreAssemblyError) -> InteractiveLaneCore {
        let keychain = SecurityCLIKeychain(environment: RuntimeKeychainPath(keychainPath: keychainPath),
                                           runner: SecuritySpawn())
        return try InteractiveLaneCore(env: env, usage: usage, audit: audit, keychain: keychain,
                                       accountHome: accountHome)
    }

    /// 지정 조립. 시험이 키체인을 바꿔 끼운다.
    init(env: EngineEnv, usage: UsageEnvironment, audit: any AuditLogWriting,
         keychain: any KeychainStore, accountHome: String = "") throws(CoreAssemblyError) {
        let account = LoginKeychainAccount(environmentUser: nil, systemUserName: NSUserName()).name
        let liveSlots = try Self.liveSlots(env: env, account: account)
        guard let ccSlot = liveSlots[.cc] else { throw .liveSlotUnderivable }
        let laneLock: LaneLock
        do {
            laneLock = try LaneLock(vaultDirectory: env.vaultRoot)
        } catch {
            throw .laneLockUnavailable
        }

        let clock: @Sendable () -> Int64 = { BorrowAssembly.epochSeconds(Date()) }
        let records = BorrowRecordFile(url: usage.usageDirectory.appendingPathComponent("borrow.json"))
        let borrowUsage = BorrowUsageFile(url: usage.usageFile)
        let inventory = BorrowInventoryFile(environment: usage.inventory)
        let homeOrg = BorrowVaultHomeOrg(layout: env.vault)
        let leaseTable = BorrowAssembly.leaseTable(usage)
        // 홈 없는 센서스는 `HOME` 없는 CLI 가 쓰는 디렉터리를 거짓 `idle` 로 읽어 공유 기증자의 슬롯을 비울 수
        // 있다. 그래서 절대 홈이 없으면 자리를 비워 두고(판정불가), 홈을 받는 쪽이 채운다.
        let borrowCensus = BorrowCensusSlot()
        if accountHome.hasPrefix("/") {
            borrowCensus.install(BorrowProcessCensus(census: DirLivenessCensus(accountHome: accountHome)))
        }
        // 레인 라이브 슬롯을 쓰는 두 기전이 같은 자격 파일 신호를 쓴다. 앱 핵심의 변형은 스케줄러 행위자로 남긴다.
        let credentialsSignal = LaneCredentialsSignal(touching: LaneCredentialsUtimesTouch(), audit: audit,
                                                      actor: .scheduler)
        // 차용 기전의 라이브 슬롯 쓰기와 앱 시작이 같은 승인 신호를 쓴다. 알림과 계정 홈은 앱이 나중에 채운다.
        let accountMoveNotices = AccountMoveNoticeSlot()
        let accountMoveHome = AccountMoveHomeSlot()
        let vault = env.vault
        let approvalSignal = AccountMoveApprovalSignal(
            snapshots: { () throws(VaultError) in try AccountSnapshotStore(layout: vault).listSnapshots() },
            audit: audit, actor: .scheduler, home: accountMoveHome, notices: accountMoveNotices)
        let wiring = BorrowAssembly.wiring(env: env, store: keychain, liveSlot: ccSlot, account: account,
                                           usageEnvironment: usage, records: records, usage: borrowUsage,
                                           inventory: inventory, homeOrg: homeOrg, leaseTable: leaseTable,
                                           clock: clock, census: borrowCensus, credentialsSignal: credentialsSignal,
                                           approvalSignal: approvalSignal)
        // 탐침 포장은 조정자에 넘기기 전에 만든다. 포장이 부르는 것은 새 기술자를 여는 탐침뿐이라, 같은
        // 인스턴스를 조정자가 쥐어도 두 쪽이 가변 상태를 나누지 않는다.
        let probe = BorrowLaneLockProbe(laneLock)
        self.coordinator = MutationCoordinator.production(
            env: env, laneLock: laneLock,
            mechanism: KeychainRebindMechanism(env: env, keychain: keychain, liveSlots: liveSlots,
                                               credentialsSignal: credentialsSignal),
            audit: audit, borrow: wiring)
        self.env = env
        self.usage = usage
        self.account = account
        self.lockProbe = probe
        self.borrowRecords = records
        self.borrowUsage = borrowUsage
        self.borrowInventory = inventory
        self.homeOrg = homeOrg
        self.leaseTable = leaseTable
        self.clock = clock
        self.borrowCensus = borrowCensus
        self.accountMoveNotices = accountMoveNotices
        self.accountMoveHome = accountMoveHome
        self.approvalSignal = approvalSignal
    }

    /// 계정 이동 승인을 받는 레인. 차용 기전에 라이브 슬롯이 배선된 레인이다.
    static let accountMoveLanes: [LaneID] = [.cc]

    /// 계정 이동 승인 알림을 받을 곳을 채운다. 시작 진입점보다 먼저 부른다.
    package func installAccountMoveNotices(_ sink: any InteractiveNoticeSink) {
        accountMoveNotices.install(sink)
    }

    /// 앱 시작에서 한 번. 계정 홈 자리를 채우고, 승인 레인마다 레인 잠금이 비어 있으면 승인을 쓰고, 계약 검사를
    /// 요청한다.
    ///
    /// 다른 쪽이 잠금을 쥐고 있으면 그 레인은 건너뛰고 기록도 남기지 않는다 — 진행 중인 변형이 라이브 슬롯을 쓸
    /// 때 승인을 쓴다. 잠금을 잡지 않고 쓰므로 런타임 조립과 무관하게 돈다. 홈이 절대 경로가 아니면 자리를 비워
    /// 두고, 계약 검사는 `unreadable` 행만 남긴다.
    package func startAccountMoveApprovals(home: String) {
        if home.hasPrefix("/") { accountMoveHome.install(home) }
        for lane in Self.accountMoveLanes where lockProbe.probe() == .free {
            guard let root = try? env.laneConfigRoot(lane.rawValue) else { continue }
            approvalSignal.ensure(lane: lane, documentURL: LaneConfigLayout(root: root).documentFile)
        }
        approvalSignal.requestContractCheck()
    }

    /// 레인마다 라이브 슬롯 하나. 하나뿐인 조정자가 두 레인의 변형을 모두 받으므로 둘 다 싣는다.
    static func liveSlots(env: EngineEnv, account: String) throws(CoreAssemblyError) -> [LaneID: KeychainSlot] {
        var slots: [LaneID: KeychainSlot] = [:]
        for lane in [LaneID.cc, LaneID.cci] {
            let root: URL
            do {
                root = try env.laneConfigRoot(lane.rawValue)
            } catch {
                throw .liveSlotUnderivable
            }
            guard case .service(let service) = LoginSlotNaming.service(forConfigDir: root.path) else {
                throw .liveSlotUnderivable
            }
            slots[lane] = KeychainSlot(service: service, account: account)
        }
        return slots
    }
}

/// 대화형 레인의 런타임. 레인 핵심 위에 래치·watchdog·스케줄러를 만든다.
///
/// 조정자는 만들지 않고 핵심의 것을 쓴다 — 핵심이 잠금과 조정자를 하나로 만들고, 차용 컨트롤러도 같은
/// 핵심 위에서 제출한다. 합성 루트는 배선할지 정하고 바깥 입력(경로·환경·감사·알림 싱크)을 모두 대며,
/// 앱 프로세스마다 이것을 많아야 하나 만든다.
package final class InteractiveLaneRuntime: Sendable {
    /// 메뉴바를 포함한 모든 정문이 쓰는 하나뿐인 조정자. `core.coordinator` 와 같은 객체다.
    package let coordinator: MutationCoordinator
    /// 스케줄러보다 먼저 load 한 래치.
    package let gate: SafeIdleGate
    /// watchdog 과 스케줄러가 쓰는 설정. 운영 팩토리는 설정을 받지 않아 조정자도 같은 기본값으로 돈다.
    let config: CoordinatorConfig
    /// watchdog 임계. `config` 에서 유도한다.
    let thresholds: WatchdogThresholds
    let watchdog: InteractiveWatchdog
    let scheduler: InteractiveScheduler
    /// 시작할 때 봉투에 남은 `attempting` 의 분류. 행이 없었으면 `nil`.
    let interruptedAttempt: InterruptedAttempt?
    let heartbeat: TickHeartbeat
    private let clocks: any SchedulerClocks
    /// 조립을 마친 시각(`SchedulerClocks.suspending`).
    private let assembledAt: Duration
    /// 마지막 깨어남 힌트의 시각(`SchedulerClocks.suspending`).
    private let wakeMark = OSAllocatedUnfairLock<Duration?>(initialState: nil)

    /// 제품 조립. 핵심까지 함께 만든다. `daemonLock` 은 이 프로세스가 볼트의 유일한 쓰는 쪽이라는
    /// 증명으로만 받는다.
    package convenience init(env: EngineEnv, inventory: InventoryEnvironment, usage: UsageEnvironment,
                             keychainPath: String, accountHome: String, legacyGenerationField: String,
                             policyConfigFile: URL, daemonLock: DaemonLock, audit: any AuditLogWriting,
                             notices: any InteractiveNoticeSink,
                             clocks: any SchedulerClocks = SystemSchedulerClocks()) throws(RuntimeAssemblyError) {
        let core: InteractiveLaneCore
        do {
            core = try InteractiveLaneCore.production(env: env, usage: usage, keychainPath: keychainPath, audit: audit,
                                                      accountHome: accountHome)
        } catch {
            throw Self.assemblyError(error)
        }
        try self.init(core: core, inventory: inventory, accountHome: accountHome,
                      legacyGenerationField: legacyGenerationField, policyConfigFile: policyConfigFile,
                      daemonLock: daemonLock, audit: audit, notices: notices, clocks: clocks)
    }

    /// 핵심까지 함께 만드는 시험용 조립. 시험이 키체인을 바꿔 끼운다.
    convenience init(env: EngineEnv, inventory: InventoryEnvironment, usage: UsageEnvironment,
                     accountHome: String, legacyGenerationField: String, policyConfigFile: URL,
                     daemonLock: DaemonLock, audit: any AuditLogWriting, notices: any InteractiveNoticeSink,
                     clocks: any SchedulerClocks = SystemSchedulerClocks(),
                     keychain: any KeychainStore) throws(RuntimeAssemblyError) {
        let core: InteractiveLaneCore
        do {
            core = try InteractiveLaneCore(env: env, usage: usage, audit: audit, keychain: keychain,
                                           accountHome: accountHome)
        } catch {
            throw Self.assemblyError(error)
        }
        try self.init(core: core, inventory: inventory, accountHome: accountHome,
                      legacyGenerationField: legacyGenerationField, policyConfigFile: policyConfigFile,
                      daemonLock: daemonLock, audit: audit, notices: notices, clocks: clocks)
    }

    /// 런타임 조립. 핵심 위에서 스케줄러 디렉터리·래치·분류기·스케줄러·watchdog 을 만든다. 실패하면 핵심은
    /// 그대로 남는다.
    package init(core: InteractiveLaneCore, inventory: InventoryEnvironment, accountHome: String,
                 legacyGenerationField: String, policyConfigFile: URL, daemonLock: DaemonLock,
                 audit: any AuditLogWriting, notices: any InteractiveNoticeSink,
                 clocks: any SchedulerClocks = SystemSchedulerClocks()) throws(RuntimeAssemblyError) {
        let env = core.env
        let config = CoordinatorConfig()
        guard let field = LegacyGenerationField(legacyGenerationField) else { throw .legacyFieldRejected }
        let paths = SchedulerPaths(vaultRoot: env.vaultRoot)
        do {
            try paths.ensureDirectory()
        } catch {
            throw .schedulerDirectoryUnavailable
        }
        let coordinator = core.coordinator

        let leases = RouterLeaseTable(leasesDirectory: inventory.leasesDirectory, probe: SystemProcessProbe(),
                                      bootEpoch: { BootClock.epochSecond() })
        let inventoryStore = InventoryStore(file: inventory.inventoryFile, prefix: inventory.configDirPrefix)

        // 래치를 스케줄러보다 먼저 load 한다. 첫 틱이 래치를 모른 채 제출하지 않게 하기 위해서다.
        let noticeGate = NoticeGate(sink: notices)
        let gate = SafeIdleGate.load(paths: paths, audit: audit, notices: noticeGate)

        // 차용 팩토리와 같은 술어로 거른다. 걸린 입력은 홈 없이 센서스에 넘긴다 — 조립은 실패하지 않는다.
        let censusHome = accountHome.hasPrefix("/") ? accountHome : ""
        let interlock = LegacyCoexistenceInterlock(field: field)
        let facts = SchedulerFactsGatherer(
            laneRoot: (try? env.laneConfigRoot(LaneID.cc.rawValue).path) ?? "",
            inventory: inventoryStore, lanes: LaneBindingReader(env: env, interlock: interlock),
            usage: ReservedUsageReader(usageFile: core.usage.usageFile), leases: leases,
            census: DirLivenessCensus(accountHome: censusHome))

        let store = SchedulerEnvelopeStore(paths: paths)
        let now = Int64(clocks.wall().timeIntervalSince1970.rounded(.down))
        let inventoryIDs: [String]
        if case .valid(let accounts) = facts.readInventory() {
            inventoryIDs = accounts.map(\.id)
        } else {
            inventoryIDs = []
        }
        let load = store.load(now: now, inventoryIDs: inventoryIDs)
        var envelope = load.envelope
        var dirty = load.needsWrite
        let interrupted: InterruptedAttempt?
        if let row = envelope.attempting {
            let verdict = InterruptedAttemptClassifier(env: env).classify(row)
            interrupted = verdict
            audit.append(event: "scheduler_interrupted_attempt", actor: .scheduler,
                         fields: ["target": .string(row.target), "from": .string(row.fromSlug),
                                  "lane_generation": .int(row.laneGeneration),
                                  "verdict": .string(Self.code(verdict))])
            if case .undetermined(let reason) = verdict {
                // 행은 봉투에 남는다. 스케줄러는 래치가 풀릴 때까지 그것을 지우지 않는다.
                gate.engage(.interruptedMutation, evidenceKey: InterruptedAttemptClassifier.evidenceKey(row),
                            detail: LatchDetail(faultCode: reason, pendingTarget: row.target))
                gate.drainIO()
            } else {
                InterruptedAttemptClassifier.apply(verdict, of: row, to: &envelope)
                dirty = true
            }
        } else {
            interrupted = nil
        }
        var onDisk = !dirty
        if dirty {
            do {
                try store.write(envelope)
                onDisk = true
            } catch {
                audit.append(event: "scheduler_envelope_write_failed", actor: .scheduler,
                             fields: ["error": .string(String(describing: error))])
            }
        }

        let wakeHint = WakeHint()
        let submitter = GatedRebindSubmitter(gate: gate, interlock: interlock, store: store, clocks: clocks,
                                             audit: audit, wakeHint: wakeHint,
                                             submitRequest: { coordinator.submit($0) })
        let heartbeat = TickHeartbeat()
        self.coordinator = coordinator
        self.gate = gate
        self.config = config
        self.interruptedAttempt = interrupted
        let thresholds = WatchdogThresholds(config: config, schedulerPeriod: InteractiveScheduler.period)
        self.thresholds = thresholds
        self.watchdog = InteractiveWatchdog(
            clock: coordinator.clock, thresholds: thresholds, gate: gate, heartbeat: heartbeat, notices: noticeGate, audit: audit, clocks: clocks)
        self.scheduler = InteractiveScheduler(
            gate: gate, facts: facts, submitter: submitter, store: store, notices: noticeGate, audit: audit,
            heartbeat: heartbeat, clocks: clocks, mutationClock: coordinator.clock, wakeHint: wakeHint,
            config: config, laneRoot: facts.laneRoot, envelope: envelope, envelopeOnDisk: onDisk,
            autoSwap: AutoSwapSwitch(file: policyConfigFile))
        self.heartbeat = heartbeat
        self.clocks = clocks
        self.assembledAt = clocks.suspending()
    }

    /// watchdog 먼저, 그다음 스케줄러. 첫 틱이 멈춰도 지켜보는 쪽이 이미 돌고 있다.
    package func start() {
        watchdog.start()
        scheduler.start()
    }

    /// 멈출 때도 같은 순서다.
    package func stop() {
        watchdog.stop()
        scheduler.stop()
    }

    /// 선택 힌트. 다음 틱의 입력을 무효로 하고, 틱 미시작 판정의 기준 시각을 깨어난 때로 민다.
    package func noteWake() {
        let now = clocks.suspending()
        wakeMark.withLock { $0 = now }
        scheduler.noteWake()
    }

    /// 틱이 시작되지 않은 시간. 조립·마지막 틱 시작·깨어남 가운데 가장 늦은 때부터 일시 중지 시계로
    /// `thresholds.tick` 이상 지났고 지금 도는 틱이 없으면 그 경과를, 아니면 `nil` 을 돌려준다. 도는 틱이
    /// 멈춘 것은 watchdog 이 잰다. 일시 중지 시계는 잠자는 동안 멈추므로 잠자기를 건너 보고하지 않는다.
    package func tickStartOverdue() -> Duration? {
        guard heartbeat.current() == nil else { return nil }
        let since = [assembledAt, heartbeat.lastBegan, wakeMark.withLock { $0 }].compactMap { $0 }.max()
            ?? assembledAt
        let elapsed = clocks.suspending() - since
        return elapsed >= thresholds.tick ? elapsed : nil
    }

    /// 종료 직전에 래치 io 큐를 비운다. 진행 중 변형은 기다리지 않는다 — 걸린 래치가 디스크에 남게 할
    /// 뿐이다.
    package func drainForTermination() {
        gate.drainIO()
    }

    // MARK: - 재료

    /// 핵심 조립 오류를 같은 이름의 런타임 조립 오류로 옮긴다.
    static func assemblyError(_ error: CoreAssemblyError) -> RuntimeAssemblyError {
        switch error {
        case .laneLockUnavailable: return .laneLockUnavailable
        case .liveSlotUnderivable: return .liveSlotUnderivable
        }
    }

    static func code(_ verdict: InterruptedAttempt) -> String {
        switch verdict {
        case .unwritten: return "unwritten"
        case .landed: return "landed"
        case .rolledBack: return "rolled_back"
        case .undetermined(let reason): return "undetermined:\(reason)"
        }
    }
}

/// 주입받은 키체인 파일 경로.
private struct RuntimeKeychainPath: KeychainEnvironment {
    let keychainPath: String
}
