import Foundation

// 차용 경로의 조립. 운영 판독기·메커니즘·조정자·컨트롤러를 만드는 I/O 는 이 파일에만 있다 — 컨트롤러와
// 정책은 이음매만 보고, 위임자는 팩토리 한 번만 부른다.

// MARK: - 조정자

extension MutationCoordinator {
    /// 운영 조정자. `Sources/` 에서 조정자를 만드는 자리는 여기 하나다.
    ///
    /// 차용 배선은 필수 인자다 — 배선 없는 조정자는 차용 의도를 모두 거부하므로, 차용 컨트롤러가 받는 조정자가
    /// 배선 없이 만들어질 자리를 두지 않는다. 잠금은 `Sendable` 이 아니므로 호출자가 넘겨주고 더 쓰지 않는다.
    package static func production(env: EngineEnv, laneLock: sending LaneLock, mechanism: any MutationMechanism,
                                   audit: any AuditLogWriting, borrow: BorrowWiring) -> MutationCoordinator {
        MutationCoordinator(vaultDirectory: env.vaultRoot, laneLock: laneLock, mechanism: mechanism,
                            childSpawner: ProcessGroupSpawner(), audit: audit,
                            sidecarWriter: FileSystemAtomicWriter(), borrow: borrow)
    }
}

/// 차용 조립의 조정자가 주 메커니즘 자리에 두는 대역. 차용 밖의 의도는 모두 거부한다 — 차용 컨트롤러는 차용
/// 의도 셋만 내므로, 이 조정자에 재결속 능력을 줄 이유가 없다.
struct BorrowOnlyMechanism: MutationMechanism {
    enum Refusal: Error, Equatable, Sendable {
        case notWired
    }

    func observe(_ lane: LaneID) throws -> LaneObservation { throw Refusal.notWired }

    func apply(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws -> MutationApplyResult {
        throw Refusal.notWired
    }

    func rollback(_ lane: LaneID, spawn: BoundChildSpawner) async throws -> RollbackEffect { throw Refusal.notWired }

    func verify(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws { throw Refusal.notWired }
}

// MARK: - 증인

/// 반환 마지막 단계의 증인. `usage.json` 을 쓰지 않는 증인이며 LaunchAgent 가 그 파일의 유일한 기록자다.
///
/// 파일과 기록을 직접 읽어, 발행이 단계 도장보다 엄격히 나중이고 cc 행이 홈 조직을 실었을 때만 반환한다. 그
/// 밖은 대기 오류를 던지고, 메커니즘은 그것을 발행 실패로 접어 단계를 유지한다. 넘겨받는 시각은 신선도에만
/// 쓴다 — 단계 도장이 아니다. 컨트롤러의 사전 거름과 같은 술어를 부른다.
struct PublishedHomeWitness: BorrowPublishing {
    enum Waiting: Error, Equatable, Sendable {
        /// 기록이 없거나 손상이다.
        case recordUnavailable
        /// 신선하고 도장보다 나중이며 홈 조직을 실은 발행이 아직 없다.
        case notYetPublished
    }

    let usage: any BorrowUsageSource
    let records: any BorrowRecordStoring
    let homeOrg: any BorrowHomeOrgSource

    func publishOnce(now: Date) throws {
        guard case .valid(let record) = records.read() else { throw Waiting.recordUnavailable }
        let snapshot = usage.read().flatMap(BorrowUsageSnapshot.decode)
        let homeOrg = record.home.flatMap { homeOrg.orgHash(homeSlug: $0) }
        guard BorrowPolicy.publishWitnessed(usage: snapshot, recordWrittenAt: record.writtenAtEpoch, homeOrg: homeOrg,
                                            now: BorrowAssembly.epochSeconds(now),
                                            laneConfigDir: record.laneConfigDir)
        else { throw Waiting.notYetPublished }
    }
}

// MARK: - 운영 판독기

enum BorrowAssembly {
    /// `usage.json` 판독 상한. 문서는 계정 몇 개의 창을 담을 뿐이라 이보다 크면 깨진 파일이다.
    static let usageReadLimit = 1024 * 1024

    static func epochSeconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970.rounded(.down)) }

    /// 레인 디렉터리의 라이브 자격 증명 슬롯. 유도할 수 없으면 `nil`.
    static func slot(configDir: String, account: String) -> KeychainSlot? {
        switch LoginSlotNaming.service(forConfigDir: configDir) {
        case .service(let service): return KeychainSlot(service: service, account: account)
        case .invalid: return nil
        }
    }

    /// 두 경로가 같은 파일을 가리키는가. 표준화한 경로로 비교한다.
    static func samePath(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL.path == rhs.standardizedFileURL.path
    }

    static func leaseTable(_ usageEnvironment: UsageEnvironment) -> RouterLeaseTable {
        RouterLeaseTable(leasesDirectory: usageEnvironment.inventory.leasesDirectory, probe: SystemProcessProbe(),
                         bootEpoch: { BootClock.epochSecond() })
    }

    /// 조정자에 넣는 차용 배선. 앱과 CLI 의 조정자가 같은 기구·기록·반환 증인을 쓴다 — 그래서 CLI 의 복구
    /// 경로도 증인 발행 뒤에만 `none` 을 쓴다.
    static func wiring(env: EngineEnv, store: any KeychainStore, liveSlot: KeychainSlot, account: String,
                       usageEnvironment: UsageEnvironment, records: BorrowRecordFile, usage: BorrowUsageFile,
                       inventory: BorrowInventoryFile, homeOrg: BorrowVaultHomeOrg, leaseTable: RouterLeaseTable,
                       clock: @escaping @Sendable () -> Int64) -> BorrowWiring {
        let witness = PublishedHomeWitness(usage: usage, records: records, homeOrg: homeOrg)
        let mechanism = KeychainBorrowMechanism(
            env: env, keychain: store, liveSlots: [.cc: liveSlot],
            // 인벤토리의 설정 디렉터리는 절대 경로라 유도가 실패하지 않는다. 실패하면 빈 서비스명이 키체인
            // 이름 가드에 걸려 그 차용이 첫 쓰기 전에 실패한다.
            donorSlot: { BorrowAssembly.slot(configDir: $0, account: account)
                ?? KeychainSlot(service: "", account: account) },
            records: records, leases: leaseTable, usageFile: usageEnvironment.usageFile,
            inventory: { inventory.accounts() ?? [] }, publisher: witness, now: clock,
            nonce: { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() })
        return BorrowWiring(mechanism: mechanism, recordStore: records,
                            exclusion: BorrowExclusion(poolFile: env.vault.poolFile), recordFile: records.url,
                            usageFile: usageEnvironment.usageFile,
                            leasesDirectory: usageEnvironment.inventory.leasesDirectory, publisher: witness)
    }
}

struct BorrowUsageFile: BorrowUsageSource {
    let url: URL

    func read() -> Data? {
        switch BoundedFileRead.read(url, limit: BorrowAssembly.usageReadLimit) {
        case .contents(let data): return data
        case .oversize, .unavailable: return nil
        }
    }
}

/// 인벤토리 판독. 파일이 없으면 빈 목록(라우팅이 꺼진 상태), 읽지 못했거나 불변식을 어기면 `nil` 이다.
struct BorrowInventoryFile: BorrowInventorySource {
    let environment: InventoryEnvironment

    func accounts() -> [InventoryAccount]? {
        let store = InventoryStore(file: environment.inventoryFile, prefix: environment.configDirPrefix)
        switch store.read() {
        case .absent:
            return []
        case .unreadable:
            return nil
        case .present(let root):
            guard InventoryValidator.violations(of: root, prefix: environment.configDirPrefix).isEmpty,
                  let draft = InventoryDraft(root)
            else { return nil }
            let accounts = draft.accounts.compactMap(InventoryAccount.init)
            // 위반이 없는데 타입으로 읽히지 않는 계정이 있으면 검사와 판독이 갈린 것이다.
            return accounts.count == draft.accounts.count ? accounts : nil
        }
    }
}

struct BorrowVaultPool: BorrowPoolSource {
    let layout: VaultLayout

    func read() -> PoolFile? { try? AccountSnapshotStore(layout: layout).loadPool() }
}

struct BorrowTrackerFile: BorrowTrackerSource {
    let plist: URL

    func rows(now: Int64) -> [TrackerRow] {
        let reading = TrackerIngest(plist: plist).read(nowSeconds: now)
        return reading.status == .ok ? reading.rows : []
    }
}

struct BorrowProcessCensus: BorrowCensusSource {
    let census: DirLivenessCensus

    func liveness(of configDir: String) -> DirLiveness {
        census.liveness(of: [configDir]).first
            ?? .undeterminable(resolvedPath: nil, counted: DirUsage(bySpelling: [:]), causes: [])
    }
}

/// 라우터 임대 표의 읽기 전용 판정. 표를 판정할 수 없으면 허락하지 않고 대기도 모른다.
struct BorrowRouterLeases: BorrowLeaseSource {
    let table: RouterLeaseTable

    func admits(group: [BorrowGroupMember]) -> Bool {
        switch table.admit(group: group) {
        case .allow: return true
        case .refusedLiveLease, .refusedUndecidable: return false
        }
    }

    func liveWaits() -> [BorrowLiveWait]? {
        switch table.read() {
        case .undecidable:
            return nil
        case .table(let leases):
            return leases.filter { $0.kind == "wait" && RouterLeaseTable.isLive($0, probe: table.probe) }
                .map { BorrowLiveWait(account: $0.account, configDir: $0.configDir) }
        }
    }
}

/// 기록의 홈 계정 조직 해시. 볼트 스냅숏의 `oauthAccount.organizationUuid` 에서 얻는다.
struct BorrowVaultHomeOrg: BorrowHomeOrgSource {
    let layout: VaultLayout

    func orgHash(homeSlug: String) -> String? {
        guard let slug = AccountSlug(homeSlug),
              let snapshot = try? AccountSnapshotStore(layout: layout).load(slug: slug),
              case .present(.object(let account)) = snapshot.present.get("oauthAccount"),
              case .present(.string(let uuid)) = account.get("organizationUuid"),
              !uuid.value.isEmpty
        else { return nil }
        return OrgHash(organizationUUID: uuid.value).value
    }
}

// MARK: - 컨트롤러 팩토리

extension BorrowController {
    /// 강등 사유.
    enum WiringFailure: String, Sendable {
        case usageEnvironmentUnresolved = "usage_environment_unresolved"
        case laneLockUnavailable = "lane_lock_unavailable"
        case menubarUsagePathMissing = "menubar_usage_path_missing"
        case usagePathMismatch = "usage_path_mismatch"
        case keychainNotAStore = "keychain_not_a_store"
        case accountHomeInvalid = "account_home_invalid"
        case laneSlotUnavailable = "lane_slot_unavailable"
    }

    /// 운영 컨트롤러. 던지지 않는다 — 어느 입력이든 쓸 수 없으면 강등 컨트롤러를 돌려주고, 강등 컨트롤러는
    /// 생성 때 감사 행을 한 번 쓴다.
    ///
    /// - Parameters:
    ///   - keychain: 위임자가 쥔 잠금 탐침 값. 저장소로 내리는 일은 여기서만 일어난다.
    ///   - accountHome: 사용자 데이터베이스의 절대 홈 디렉터리. `$HOME` 이 아니다.
    ///   - laneLock: 위임자가 연 레인 잠금. 조정자에 넘기므로 위임자는 더 쓰지 않는다.
    ///   - menubarUsageFile: 앱의 메뉴바가 읽는 사용량 경로. 컨트롤러가 읽는 경로와 같아야 한다.
    package static func production(env: EngineEnv, usageEnvironment: Result<UsageEnvironment, any Error>,
                                   laneLock: sending Result<LaneLock, any Error>, audit: any AuditLogWriting,
                                   keychain: any KeychainLockProbe, accountHome: String, menubarUsageFile: URL?,
                                   policyConfigFile: URL) -> BorrowController {
        func degraded(_ failure: WiringFailure) -> BorrowController {
            BorrowController(unavailable: failure.rawValue, audit: audit)
        }
        guard case .success(let usageEnvironment) = usageEnvironment else {
            return degraded(.usageEnvironmentUnresolved)
        }
        guard case .success(let laneLock) = laneLock else { return degraded(.laneLockUnavailable) }
        guard let menubarUsageFile else { return degraded(.menubarUsagePathMissing) }
        guard BorrowAssembly.samePath(usageEnvironment.usageFile, menubarUsageFile) else {
            return degraded(.usagePathMismatch)
        }
        guard let store = keychain as? any KeychainStore else { return degraded(.keychainNotAStore) }
        guard accountHome.hasPrefix("/") else { return degraded(.accountHomeInvalid) }
        let account = LoginKeychainAccount(environmentUser: nil, systemUserName: NSUserName()).name
        guard let laneRoot = env.laneConfigRoots[LaneID.cc.rawValue],
              let liveSlot = BorrowAssembly.slot(configDir: laneRoot.path, account: account)
        else { return degraded(.laneSlotUnavailable) }

        let clock: @Sendable () -> Int64 = { BorrowAssembly.epochSeconds(Date()) }
        let recordFile = usageEnvironment.usageDirectory.appendingPathComponent("borrow.json")
        let records = BorrowRecordFile(url: recordFile)
        let usage = BorrowUsageFile(url: usageEnvironment.usageFile)
        let inventory = BorrowInventoryFile(environment: usageEnvironment.inventory)
        let homeOrg = BorrowVaultHomeOrg(layout: env.vault)
        let leaseTable = BorrowAssembly.leaseTable(usageEnvironment)
        let wiring = BorrowAssembly.wiring(env: env, store: store, liveSlot: liveSlot, account: account,
                                           usageEnvironment: usageEnvironment, records: records, usage: usage,
                                           inventory: inventory, homeOrg: homeOrg, leaseTable: leaseTable, clock: clock)
        // 탐침 포장은 조정자에 넘기기 전에 만든다. 포장이 부르는 것은 새 기술자를 여는 탐침뿐이라, 같은
        // 인스턴스를 조정자가 쥐어도 두 쪽이 가변 상태를 나누지 않는다.
        let probe = BorrowLaneLockProbe(laneLock)
        let coordinator = MutationCoordinator.production(env: env, laneLock: laneLock, mechanism: BorrowOnlyMechanism(),
                                                         audit: audit, borrow: wiring)
        return BorrowController(wiring: BorrowControllerWiring(
            usage: usage, inventory: inventory, flag: BorrowSwitch(file: policyConfigFile), records: records,
            pool: BorrowVaultPool(layout: env.vault), tracker: BorrowTrackerFile(plist: usageEnvironment.trackerPlist),
            census: BorrowProcessCensus(census: DirLivenessCensus(accountHome: accountHome)),
            leases: BorrowRouterLeases(table: leaseTable), homeOrg: homeOrg, lock: probe,
            submitter: BorrowCoordinatorSubmitter(coordinator: coordinator), audit: audit, clock: clock))
    }
}

// MARK: - CLI 팩토리

/// CLI 동사의 제출 자리. 첫 제출에서 레인 잠금을 열고 조정자를 만든다 — `status` 와 제출 전에 끝나는 동사는
/// 잠금 파일도 키체인도 열지 않는다. 조정자를 만들 수 없으면 모든 제출이 그 사유의 결과다.
final class BorrowCLISubmitter: BorrowSubmitting, @unchecked Sendable {
    enum Built: Sendable {
        case coordinator(MutationCoordinator)
        case refused(MutationFault)
    }

    private let make: @Sendable () -> Built
    private let lock = NSLock()
    private var built: Built?

    init(make: @escaping @Sendable () -> Built) {
        self.make = make
    }

    func submit(_ request: MutationRequest) async -> MutationOutcome {
        switch resolved() {
        case .coordinator(let coordinator): return await coordinator.runBlocking(request)
        case .refused(let fault): return .fault(fault)
        }
    }

    private func resolved() -> Built {
        lock.withLock {
            if let built { return built }
            let made = make()
            built = made
            return made
        }
    }
}

extension BorrowCommandCore {
    /// CLI 의 운영 코어. 던지지 않는다.
    ///
    /// CLI 전용 조정자는 주 슬롯에 홈 결합 기구를 두어 `.migrate(lane: .cc)` 를 받고, 차용 배선은 앱 조정자와
    /// 같다. 앱 팩토리의 조정자는 그대로 재결속을 못 한다 — 이 팩토리는 CLI 만 부른다.
    ///
    /// - Parameters:
    ///   - accountHome: 사용자 데이터베이스의 절대 홈 디렉터리. 키체인 파일을 그 아래에서 찾는다.
    ///   - policyConfigFile: 차용 스위치가 든 정책 설정 파일.
    package static func production(env: EngineEnv, usageEnvironment: UsageEnvironment, audit: any AuditLogWriting,
                                   accountHome: String, policyConfigFile: URL) -> BorrowCommandCore {
        let clock: @Sendable () -> Int64 = { BorrowAssembly.epochSeconds(Date()) }
        let records = BorrowRecordFile(url: usageEnvironment.usageDirectory.appendingPathComponent("borrow.json"))
        let usage = BorrowUsageFile(url: usageEnvironment.usageFile)
        let inventory = BorrowInventoryFile(environment: usageEnvironment.inventory)
        let submitter = BorrowCLISubmitter {
            let keychainPath = URL(fileURLWithPath: accountHome, isDirectory: true)
                .appendingPathComponent("Library/Keychains/login.keychain-db").path
            let account = LoginKeychainAccount(environmentUser: nil, systemUserName: NSUserName()).name
            guard accountHome.hasPrefix("/"),
                  let store = KeychainStores.production(keychainPath: keychainPath)
                      as? any KeychainStore & KeychainItemCreating,
                  let laneRoot = env.laneConfigRoots[LaneID.cc.rawValue],
                  let liveSlot = BorrowAssembly.slot(configDir: laneRoot.path, account: account)
            else { return .refused(.borrowRefused(.wiringAbsent)) }
            let laneLock: LaneLock
            do {
                laneLock = try LaneLock(vaultDirectory: env.vaultRoot)
            } catch let error as LockError {
                return .refused(.laneLockUnavailable(error))
            } catch {
                // 잠금 생성은 `LockError` 만 던진다. 형 밖의 오류에 errno 를 지어내지 않는다.
                return .refused(.borrowRefused(.wiringAbsent))
            }
            let wiring = BorrowAssembly.wiring(
                env: env, store: store, liveSlot: liveSlot, account: account, usageEnvironment: usageEnvironment,
                records: records, usage: usage, inventory: inventory, homeOrg: BorrowVaultHomeOrg(layout: env.vault),
                leaseTable: BorrowAssembly.leaseTable(usageEnvironment), clock: clock)
            let mechanism = HomeBindingMechanism(env: env, keychain: store, liveSlot: liveSlot,
                                                 inventory: { inventory.accounts() })
            return .coordinator(MutationCoordinator.production(env: env, laneLock: laneLock, mechanism: mechanism,
                                                               audit: audit, borrow: wiring))
        }
        return BorrowCommandCore(submitter: submitter, records: records, flag: BorrowSwitch(file: policyConfigFile),
                                 inventory: inventory, usage: usage, clock: clock)
    }
}
