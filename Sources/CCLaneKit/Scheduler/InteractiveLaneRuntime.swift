import Foundation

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

/// 대화형 레인의 하나뿐인 조립.
///
/// 키체인 저장소, 리바인드·차용 메커니즘, 차용 배선, 래치, watchdog, 스케줄러를 여기서 만든다.
/// 조정자는 직접 만들지 않고 운영 팩토리 `MutationCoordinator.production` 으로 만든다 — `Sources/` 에서
/// 조정자를 만드는 자리는 `BorrowAssembly.swift` 하나다. 합성 루트는 배선할지 정하고 바깥 입력(경로·
/// 환경·락·감사·알림 싱크)을 모두 대며, 앱 프로세스마다 이것을 정확히 하나 만든다. 같은 프로세스의
/// 모든 정문은 `coordinator` 를 쓴다.
///
/// 앱에 배선되면 차용 컨트롤러 팩토리가 만드는 차용 전용 조정자와 한 프로세스에 조정자가 둘이 된다.
/// 둘을 하나로 합치는 일은 이 조립이 정하지 않는다.
///
/// 키체인 저장소와 생성기를 만드는 파일은 이 하나뿐이다. 나머지 스케줄러 파일은 파일·sysctl·
/// `kill(pid, 0)` 만 읽는다.
package final class InteractiveLaneRuntime: Sendable {
    /// 메뉴바를 포함한 모든 정문이 쓰는 하나뿐인 조정자.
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

    /// 제품 조립. `daemonLock` 은 이 프로세스가 볼트의 유일한 쓰는 쪽이라는 증명으로만 받는다.
    package convenience init(env: EngineEnv, inventory: InventoryEnvironment, usage: UsageEnvironment,
                             keychainPath: String, keychainAccount: String,
                             borrowRecordFile: URL, borrowPoolFile: URL,
                             accountHome: String, legacyGenerationField: String,
                             daemonLock: DaemonLock, audit: any AuditLogWriting,
                             notices: any InteractiveNoticeSink,
                             clocks: any SchedulerClocks = SystemSchedulerClocks()) throws(RuntimeAssemblyError) {
        let keychain = SecurityCLIKeychain(environment: RuntimeKeychainPath(keychainPath: keychainPath),
                                           runner: SecuritySpawn())
        let publisher = Self.productionPublisher(env: env, usage: usage, borrowRecordFile: borrowRecordFile)
        try self.init(env: env, inventory: inventory, usage: usage, keychainAccount: keychainAccount,
                      borrowRecordFile: borrowRecordFile, borrowPoolFile: borrowPoolFile,
                      accountHome: accountHome, legacyGenerationField: legacyGenerationField,
                      daemonLock: daemonLock, audit: audit, notices: notices, clocks: clocks,
                      keychain: keychain, publisher: publisher)
    }

    /// 지정 조립. 시험이 키체인과 발행자를 바꿔 끼운다.
    init(env: EngineEnv, inventory: InventoryEnvironment, usage: UsageEnvironment, keychainAccount: String,
         borrowRecordFile: URL, borrowPoolFile: URL, accountHome: String, legacyGenerationField: String,
         daemonLock: DaemonLock, audit: any AuditLogWriting, notices: any InteractiveNoticeSink,
         clocks: any SchedulerClocks = SystemSchedulerClocks(),
         keychain: any KeychainStore, publisher: any BorrowPublishing) throws(RuntimeAssemblyError) {
        let config = CoordinatorConfig()
        let liveSlots = try Self.liveSlots(env: env, account: keychainAccount)
        guard let field = LegacyGenerationField(legacyGenerationField) else { throw .legacyFieldRejected }
        let paths = SchedulerPaths(vaultRoot: env.vaultRoot)
        do {
            try paths.ensureDirectory()
        } catch {
            throw .schedulerDirectoryUnavailable
        }
        let laneLock: LaneLock
        do {
            laneLock = try LaneLock(vaultDirectory: env.vaultRoot)
        } catch {
            throw .laneLockUnavailable
        }

        let leases = RouterLeaseTable(leasesDirectory: inventory.leasesDirectory, probe: SystemProcessProbe(),
                                      bootEpoch: { BootClock.epochSecond() })
        let inventoryStore = InventoryStore(file: inventory.inventoryFile, prefix: inventory.configDirPrefix)
        let records = BorrowRecordFile(url: borrowRecordFile)
        let borrowMechanism = KeychainBorrowMechanism(
            env: env, keychain: keychain, liveSlots: liveSlots,
            donorSlot: { configDir in Self.donorSlot(configDir: configDir, account: keychainAccount) },
            records: records, leases: leases, usageFile: usage.usageFile,
            inventory: { Self.inventoryAccounts(inventoryStore) },
            publisher: publisher,
            now: { Int64(Date().timeIntervalSince1970.rounded(.down)) },
            nonce: { UUID().uuidString })
        let wiring = BorrowWiring(mechanism: borrowMechanism, recordStore: records,
                                  exclusion: BorrowExclusion(poolFile: borrowPoolFile),
                                  recordFile: borrowRecordFile, usageFile: usage.usageFile,
                                  leasesDirectory: inventory.leasesDirectory, publisher: publisher)
        let coordinator = MutationCoordinator.production(
            env: env, laneLock: laneLock,
            mechanism: KeychainRebindMechanism(env: env, keychain: keychain, liveSlots: liveSlots),
            audit: audit, borrow: wiring)

        // 래치를 스케줄러보다 먼저 load 한다. 첫 틱이 래치를 모른 채 제출하지 않게 하기 위해서다.
        let noticeGate = NoticeGate(sink: notices)
        let gate = SafeIdleGate.load(paths: paths, audit: audit, notices: noticeGate)

        let interlock = LegacyCoexistenceInterlock(field: field)
        let facts = SchedulerFactsGatherer(
            laneRoot: (try? env.laneConfigRoot(LaneID.cc.rawValue).path) ?? "",
            inventory: inventoryStore, lanes: LaneBindingReader(env: env, interlock: interlock),
            usage: ReservedUsageReader(usageFile: usage.usageFile), leases: leases,
            census: DirLivenessCensus(accountHome: accountHome))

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
            config: config, laneRoot: facts.laneRoot, envelope: envelope, envelopeOnDisk: onDisk)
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

    /// 선택 힌트. 다음 틱의 입력을 무효로 할 뿐이다.
    package func noteWake() {
        scheduler.noteWake()
    }

    // MARK: - 재료

    /// 차용 반환의 마지막 단계가 부르는 운영 발행자. `usage.json` 을 쓰지 않는 증인이다 — LaunchAgent 가
    /// 그 파일의 유일한 기록자이므로 앱은 발행하지 않고, 발행이 반환 단계보다 나중에 났는지만 확인한다.
    static func productionPublisher(env: EngineEnv, usage: UsageEnvironment,
                                    borrowRecordFile: URL) -> PublishedHomeWitness {
        PublishedHomeWitness(usage: BorrowUsageFile(url: usage.usageFile),
                             records: BorrowRecordFile(url: borrowRecordFile),
                             homeOrg: BorrowVaultHomeOrg(layout: env.vault))
    }

    /// 레인마다 라이브 슬롯 하나. 하나뿐인 조정자가 두 레인의 변형을 모두 받으므로 둘 다 싣는다.
    static func liveSlots(env: EngineEnv, account: String) throws(RuntimeAssemblyError) -> [LaneID: KeychainSlot] {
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

    /// 기증자 설정 디렉터리(축자)의 자격 증명 슬롯. 파생할 수 없는 경로는 빈 service 가 되어 키체인
    /// 어댑터의 이름 가드가 거부한다.
    static func donorSlot(configDir: String, account: String) -> KeychainSlot {
        switch LoginSlotNaming.service(forConfigDir: configDir) {
        case .service(let service): return KeychainSlot(service: service, account: account)
        case .invalid: return KeychainSlot(service: "", account: account)
        }
    }

    static func inventoryAccounts(_ store: InventoryStore) -> [InventoryAccount] {
        guard case .present(let root) = store.read(), let draft = InventoryDraft(root) else { return [] }
        return draft.accounts.compactMap { InventoryAccount($0) }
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
