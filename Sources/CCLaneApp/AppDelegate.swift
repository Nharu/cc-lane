import AppKit
import CCLaneKit
import os

/// 드롭다운과 설정 창이 부르는 동작. 뷰는 이것과 `EngineState` 만 받고 아무것도 소유하지 않는다.
@MainActor
protocol MenuActions: AnyObject {
    func setShowInMenuBar(_ shown: Bool, slug: String)
    /// 드롭다운 계정 목록의 정렬 기준을 고르고 설정 파일에 저장한다.
    func setAccountSort(_ order: AccountSortOrder)
    func acceptNotificationPriming()
    func openNotificationSettings()
    /// 걸린 래치 하나를 사람이 확인하고 푼다. 확인 대화상자를 거친다.
    func releaseLatch(incident: UUID)
    /// 리셋권 메뉴를 쓸 수 있는가. 기록 경로를 풀지 못했으면 거짓이다.
    var resetPassMenuEnabled: Bool { get }
    /// 만료 시각과 종류를 묻는 대화상자를 거쳐 리셋권을 적는다.
    func addResetPass(account: String)
    func useResetPass(account: String, passID: String)
    func setResetPassKind(passID: String, kind: ResetPassKind)
    func removeResetPass(passID: String)
    /// 키체인 거부로 보류한 계정의 읽기를 보류가 끝나기 전에 한 번 다시 시도한다.
    func retryRead(account: String)
    func quit()
}

/// 대화형 레인 칸. 조립에 실패해도 칸은 남아 무엇이 왜 없는지 쥔다 — 재시도는 하지 않는다.
private enum LaneSlot {
    case running(InteractiveLaneRuntime)
    /// 핵심은 섰고 런타임 조립이 실패했다. 차용은 핵심 위에서 돈다.
    case coreOnly(InteractiveLaneCore, reason: String)
    case unavailable(reason: String)

    var runtime: InteractiveLaneRuntime? {
        if case .running(let runtime) = self { return runtime }
        return nil
    }

    /// 소유 감사 행의 칸 상태.
    var auditValue: String {
        switch self {
        case .running: return "running"
        case .coreOnly: return "core_only"
        case .unavailable: return "unavailable"
        }
    }
}

/// 리셋권 추가 대화상자의 종류 팝업 대상. 자리표시 항목(0번)이 골라져 있는 동안 「추가」 버튼을 끈다.
@MainActor
private final class KindSelection: NSObject {
    private let addButton: NSButton

    init(addButton: NSButton) {
        self.addButton = addButton
    }

    @objc func changed(_ sender: NSPopUpButton) {
        addButton.isEnabled = sender.indexOfSelectedItem > 0
    }
}

/// 엔진·타이머·`EngineState` 의 **유일한 생성 지점이자 소유자.**
///
/// 메뉴바 씬의 내용은 메뉴가 열릴 때만 만들어지고 닫힐 때 헐리므로, 거기서 만든 것은 수명이
/// 메뉴 표시에 묶인다. 그래서 틱 타이머와 그것이 먹이는 상태는 앱 수명과 같은 이 객체가 쥔다.
/// `Scripts/check-app-ownership.sh` 가 앱 소스에서 이 파일 밖의 생성을 막고, 기동 시
/// `OwnershipAssertion` 이 실제 보유를 단언한다.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, MenuActions {
    /// 틱 주기와 여유. 타이머는 전용 직렬 큐에서 돌아 UI 런루프와 그 모드에 묶이지 않는다.
    static let tickPeriod: DispatchTimeInterval = .seconds(30)
    static let tickLeeway: DispatchTimeInterval = .seconds(10)

    private static let log = Logger(subsystem: "cc-lane.app", category: "delegate")

    let engineState: EngineState
    /// 등록 창의 흐름. 로그인 자식 프로세스를 쥐므로 창 뷰가 아니라 여기 둔다. 인벤토리 경로를 풀지
    /// 못했으면 없다.
    let registrationFlow: AccountRegistrationFlow?

    private let paths: AppPaths
    private let configDocument: PolicyConfigDocument
    /// 틱 판독의 잠금 탐침. 레인 핵심은 자기 키체인 저장소를 따로 만든다.
    private let keychain: any KeychainLockProbe
    private let tickWork: TickWork
    private let tickQueue = DispatchQueue(label: "cc-lane.app.tick")
    private let borrowQueue = DispatchQueue(label: "cc-lane.app.borrow")
    private let configQueue = DispatchQueue(label: "cc-lane.app.config-watch")
    /// 리셋권 기록 쓰기. 잠금을 기다릴 수 있으므로 메인에서 하지 않는다.
    private let resetPassQueue = DispatchQueue(label: "cc-lane.app.reset-pass")
    /// 다시 읽기 요청 쓰기. 파일을 쓰므로 메인에서 하지 않고, 직렬이라 누른 순서대로 쓴다.
    private let readRetryQueue = DispatchQueue(label: "cc-lane.app.read-retry")
    /// 발행 에이전트 확인. 등록은 첫 실행 줄을 기다리며 스레드를 재우므로 메인과 협력 풀 밖에서 한다.
    private let publishAgentQueue = DispatchQueue(label: "cc-lane.app.publish-agent")

    private var daemonLock: DaemonLock?
    private var auditLog: AuditLog?
    private var stateStore: StateStore<AppDurableState, AppDerivedState>?
    private var tickTimer: DispatchSourceTimer?
    private var borrowController: BorrowController?
    private var borrowTimer: DispatchSourceTimer?
    private var borrowTickInFlight = false
    private var configWatcher: ConfigDirectoryWatcher?
    /// 대화형 레인 알림의 큐. 게이트·스케줄러가 게시하고 메인의 배출이 꺼낸다.
    private var noticeQueue: InteractiveNoticeQueue?
    private var laneSlot: LaneSlot?
    /// 핵심 조립 결과. `assembleLane()` 이 채우고 `startBorrow()` 가 차용 팩토리에 넘긴다.
    private var laneCore: Result<InteractiveLaneCore, LaneCoreUnavailable>?
    private var tickSilence = TickSilenceEpisode()
    private var durable: AppDurableState = .initial
    /// durable 을 되읽지 못했으면 상태 파일을 쓰지 않는다 — 판본이 다른 파일을 이 판본의
    /// 빈 durable 로 덮으면 그 파일이 지키던 상태가 사라진다.
    private var stateWritable = false
    private var tickInFlight = false
    /// 틱이 도는 사이에 다른 틱이 요청됐다. 지금 틱이 끝나면 한 번 더 돈다.
    private var tickPending = false
    /// 등록을 마친 계정의 카드가 사용량을 얻을 때까지의 후속 확인. 없으면 정규 틱만 돈다.
    private var registrationFollowUp: RegistrationFollowUp?
    /// 정규 틱 사이의 다음 확인 틱이 이미 예약돼 있다. 계정 등록 후속 확인과 새 발행을 기다리는 확인이 함께 쓴다.
    private var followUpCheckScheduled = false
    /// 다시 읽기를 누른 계정의 결과가 발행될 때까지의 후속 확인.
    private var readRetryFollowUp = ReadRetryFollowUp()
    /// 다시 읽기 후속 확인의 다음 틱이 이미 예약돼 있다.
    private var readRetryCheckScheduled = false
    private var workspaceObservers: [NSObjectProtocol] = []

    override init() {
        // 앱이 앞으로 `claude` 나 레거시 도구를 띄울 경우를 위한 위생이다. 그 둘은 이 변수를 읽는다.
        unsetenv("CLAUDECODE")
        unsetenv("CLAUDE_CODE_ENTRYPOINT")
        let paths = AppPaths.resolve(environment: ProcessInfo.processInfo.environment)
        self.paths = paths
        self.configDocument = PolicyConfigDocument(url: paths.configFile)
        let keychain = KeychainStores.production(keychainPath: paths.keychainPath)
        self.keychain = keychain
        self.tickWork = TickWork(
            reader: UsageSnapshotReader(path: paths.usageFile),
            keychain: keychain,
            keychainAccount: paths.keychainAccount,
            resetPassFile: paths.resetPassFile,
            ccCmdsStateDirectory: paths.ccCmdsStateDirectory,
            inventory: paths.inventory)
        self.engineState = EngineState(
            notifications: NotificationGate(authorizer: UserNotificationAuthorizer(),
                                            poster: UserNotificationPoster()))
        self.registrationFlow = Self.makeRegistrationFlow()
        super.init()
        registrationFlow?.onCompleted = { [weak self] account in self?.registrationCompleted(account) }
        ApplicationDelegateRegistry.shared.register(self)
    }

    // MARK: - 수명

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let vaultRoot = paths.env.vaultRoot
        do {
            try StoreIO.ensureDirectory(at: vaultRoot)
            daemonLock = try DaemonLock.acquireHeld(vaultDirectory: vaultRoot)
        } catch {
            Self.log.fault("daemon lock not acquired: \(String(describing: error), privacy: .public)")
            refuseToRun("cc-lane 이 이미 실행 중이거나 vault 를 열 수 없습니다.\n\(error)")
            return
        }

        auditLog = AuditLog(path: paths.auditLogFile)
        healCLILink()
        ensurePublishAgent()
        recordBorrowEnvironment()
        let store = StateStore<AppDurableState, AppDerivedState>(path: paths.env.vault.stateFile)
        stateStore = store
        do {
            durable = (try store.loadDurable() ?? .initial).launched(at: Date())
            stateWritable = true
        } catch {
            stateWritable = false
            engineState.applyStateProblem("상태 파일을 되읽지 못해 내보내기를 멈췄습니다: \(error)")
            auditLog?.append(event: "state_load_failed", actor: .menubar,
                             fields: ["error": .string(String(describing: error))])
        }

        reloadConfig()
        let watcher = ConfigDirectoryWatcher(file: paths.configFile, queue: configQueue) { [weak self] in
            Task { @MainActor in self?.reloadConfig() }
        }
        do {
            try watcher.start()
            configWatcher = watcher
        } catch {
            engineState.applyConfigProblem("설정 디렉터리를 감시하지 못합니다: \(error)")
        }

#if DEBUG
        // 디버그 빌드만 — `-ccLaneMenuFixture <장면>` 으로 띄우면 그 장면을 걸고 틱이 보이는 것을 바꾸지 않는다.
        if let fixture = MenuFixture.parse(CommandLine.arguments) {
            engineState.applyFixture(fixture, now: Date())
        }
#endif

        // 큐가 먼저다 — 런타임 조립이 래치를 load 하며 알림을 게시할 수 있다.
        noticeQueue = InteractiveNoticeQueue { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.drainLaneNotices() }
            }
        }
        laneCore = assembleLane()
        startBorrow()
        engineState.beginPublishGrace(at: Date())
        startTickTimer()
        observeWorkspace()
        guard assertOwnership() else { return }
        if let runtime = laneSlot?.runtime {
            runtime.start()
        }
        refreshLatch()

        Task {
            await engineState.notifications.checkAtLaunch()
            await tick()
        }
        Task { await borrowTick() }
    }

    /// 스케줄러를 먼저 멈추고, 타이머를 내리고, 걸린 래치를 디스크에 남긴 뒤 큐를 닫는다.
    func applicationWillTerminate(_ notification: Notification) {
        laneSlot?.runtime?.stop()
        borrowTimer?.cancel()
        borrowTimer = nil
        tickTimer?.cancel()
        tickTimer = nil
        laneSlot?.runtime?.drainForTermination()
        noticeQueue?.close()
        configWatcher?.cancel()
        exportState()
    }

    // MARK: - 소유 단언

    /// 통과하면 `true`. 위반이면 앱을 멈추고 `false` 다.
    private func assertOwnership() -> Bool {
        var held: Set<OwnedComponent> = [.engineState]
        if stateStore != nil { held.insert(.stateStore) }
        if auditLog != nil { held.insert(.auditLog) }
        if daemonLock != nil { held.insert(.daemonLock) }
        if tickTimer != nil { held.insert(.tickTimer) }
        if borrowTimer != nil { held.insert(.borrowTimer) }
        if configWatcher?.isWatching == true { held.insert(.configWatcher) }
        if laneSlot != nil { held.insert(.interactiveLane) }
        if noticeQueue != nil { held.insert(.noticeQueue) }
        let report = OwnershipReport(
            ownerType: String(describing: Self.self),
            ownerIsApplicationDelegate: ApplicationDelegateRegistry.shared.isSoleRegistrant(self),
            held: held, laneSlot: laneSlot?.auditValue)
        do {
            let event = try OwnershipAssertion.check(report)
            auditLog?.append(event)
            return true
        } catch {
            // 빠진 것이 없어도 정체성 판정만으로 위반이 될 수 있으므로, 둘 다 남겨야 원인이 보인다.
            let appDelegateType = NSApp.delegate.map { String(describing: type(of: $0)) } ?? "nil"
            Self.log.fault("ownership assertion failed: \(String(describing: error), privacy: .public) NSApp.delegate=\(appDelegateType, privacy: .public)")
            auditLog?.append(event: "app_ownership_violated", actor: .menubar,
                             fields: ["owner": .string(error.ownerType),
                                      "owner_is_application_delegate": .bool(error.ownerIsApplicationDelegate),
                                      "nsapp_delegate_type": .string(appDelegateType),
                                      "missing": .array(error.missing.map { .string($0.rawValue) }),
                                      "lane_slot": .string(laneSlot?.auditValue ?? "absent")])
            refuseToRun("""
                엔진·타이머의 소유가 앱 델리게이트에 있지 않습니다.
                보고자: \(error.ownerType) · 등록된 유일한 델리게이트인가: \(error.ownerIsApplicationDelegate)
                빠진 것: \(error.missing.map(\.rawValue))
                """)
            return false
        }
    }

    // MARK: - 대화형 레인

    /// 핵심, 이어 런타임을 조립해 칸에 둔다. 실패는 칸 상태·감사 행·알림 하나로 남기고 재시도하지 않는다.
    /// 차용이 쓸 핵심을 돌려준다.
    private func assembleLane() -> Result<InteractiveLaneCore, LaneCoreUnavailable> {
        guard let auditLog, let daemonLock, let noticeQueue else {
            laneSlot = .unavailable(reason: "launch_incomplete")
            return .failure(.usageEnvironmentUnresolved)
        }
        let environment = ProcessInfo.processInfo.environment
        let usage: UsageEnvironment
        do {
            usage = try UsageEnvironment.resolve(home: environment["HOME"],
                                                 xdgConfigHome: environment["XDG_CONFIG_HOME"],
                                                 xdgStateHome: environment["XDG_STATE_HOME"])
        } catch {
            laneUnavailable(.unavailable(reason: LaneCoreUnavailable.usageEnvironmentUnresolved.reason), stage: "core")
            return .failure(.usageEnvironmentUnresolved)
        }
        let core: InteractiveLaneCore
        do {
            core = try InteractiveLaneCore.production(env: paths.env, usage: usage,
                                                      keychainPath: paths.keychainPath, audit: auditLog)
        } catch {
            let unavailable = LaneCoreUnavailable.core(error)
            laneUnavailable(.unavailable(reason: unavailable.reason), stage: "core")
            return .failure(unavailable)
        }
        // 계정 이동 승인은 핵심만으로 돈다. 런타임 조립이 실패해도 차용 교체가 확인 창 없이 지나가게 먼저 둔다.
        core.installAccountMoveNotices(noticeQueue)
        core.startAccountMoveApprovals(home: Self.accountHome())
        do {
            // 레거시 필드 이름은 조각으로 조립한다 — 가드 스크립트가 정본 파일 밖의 문면 그대로의 이름을 잡는다.
            let runtime = try InteractiveLaneRuntime(
                core: core, inventory: usage.inventory, accountHome: Self.accountHome(),
                legacyGenerationField: "ccSwap" + "Generation", policyConfigFile: paths.configFile,
                daemonLock: daemonLock, audit: auditLog, notices: noticeQueue)
            laneSlot = .running(runtime)
        } catch {
            laneUnavailable(.coreOnly(core, reason: Self.runtimeFailureReason(error)), stage: "runtime")
        }
        return .success(core)
    }

    private func laneUnavailable(_ slot: LaneSlot, stage: String) {
        laneSlot = slot
        let reason: String
        switch slot {
        case .running: return
        case .coreOnly(_, let why), .unavailable(let why): reason = why
        }
        auditLog?.append(event: "scheduler_runtime_unavailable", actor: .menubar,
                         fields: ["stage": .string(stage), "reason": .string(reason)])
        noticeQueue?.enqueue(.runtimeUnavailable(reason: reason))
    }

    static func runtimeFailureReason(_ error: RuntimeAssemblyError) -> String {
        switch error {
        case .legacyFieldRejected: return "legacy_field_rejected"
        case .schedulerDirectoryUnavailable: return "scheduler_directory_unavailable"
        case .laneLockUnavailable: return "lane_lock_unavailable"
        case .liveSlotUnderivable: return "lane_slot_unavailable"
        }
    }

    /// 쌓인 레인 알림을 꺼내 메뉴와 배너로 넘긴다. 큐가 예약한 메인 홉에서 불린다.
    private func drainLaneNotices() {
        guard let noticeQueue else { return }
        let batch = noticeQueue.take()
        if batch.dropped > 0 {
            auditLog?.append(InteractiveNoticeQueue.droppedAuditEvent(count: batch.dropped))
        }
        engineState.applyLaneNotices(batch, now: Date())
        refreshLatch()
    }

    /// 게이트 상태를 다시 읽어 해제 항목을 정한다. 런타임이 없으면 래치도 없다.
    private func refreshLatch() {
        engineState.applyGateState(laneSlot?.runtime?.gate.state)
    }

    /// 틱 시작 지연을 재어 침묵 구간을 열고 닫는다. 문턱은 Kit 의 것 하나다.
    private func observeTickSilence() {
        guard let runtime = laneSlot?.runtime else { return }
        guard let event = tickSilence.observe(runtime.tickStartOverdue()) else { return }
        if case .opened(let elapsed) = event {
            noticeQueue?.enqueue(.tickSilent(elapsedSeconds: elapsed))
        }
        engineState.applyTickSilence(event)
        auditLog?.append(event.auditEvent)
    }

    /// 해제 결과. 감사 행은 게이트가 남긴다.
    private func latchReleased(_ result: LatchRelease, incident: UUID) {
        engineState.applyLatchRelease(result, incident: incident, now: Date())
        refreshLatch()
    }

    // MARK: - CLI 링크

    /// 잠금을 얻은 인스턴스만 부른다. 치유가 실패해도 앱은 계속 뜬다. 행위자는 `.watchdog` 이다 —
    /// 사람이 촉발하지 않은 자동 교정이다.
    private func healCLILink() {
        let healer = CLILinkHealer(bundleURL: Bundle.main.bundleURL.resolvingSymlinksInPath(),
                                   linkURL: paths.cliLinkFile)
        let event: String
        switch healer.heal() {
        case .notApplicable, .alreadyCorrect:
            return
        case .healed:
            event = "cli_link_healed"
        case .blocked:
            event = "cli_link_blocked"
        case .targetMissing:
            event = "cli_link_target_missing"
        case .failed(let reason):
            Self.log.error("cli link heal failed: \(reason, privacy: .public)")
            return
        }
        auditLog?.append(event: event, actor: .watchdog,
                         fields: ["link": .string(healer.linkURL.path),
                                  "target": .string(healer.targetPath)])
    }

    // MARK: - 발행 에이전트

    /// 잠금을 얻은 인스턴스만 부른다. 사용량 발행 에이전트가 없거나 구성이 어긋나 있으면 번들 CLI 를 고정해
    /// 등록한다. 설치 스크립트의 등록과는 등록 잠금으로 줄을 서고, 잠금이 점유 중이면 이번에는 건너뛴다.
    /// 행위자는 `.watchdog` 이다 — 사람이 촉발하지 않은 자동 교정이다.
    private func ensurePublishAgent() {
        let bundleURL = Bundle.main.bundleURL.resolvingSymlinksInPath()
        guard PublishAgentNotice.isApplicable(bundleURL: bundleURL) else { return }
        let environment = ProcessInfo.processInfo.environment
        publishAgentQueue.async { [weak self] in
            let outcome = PublishAgentNotice.check(bundleURL: bundleURL) {
                Self.makePublishAgentRegistrar(bundleURL: bundleURL, environment: environment)
            }
            guard let outcome else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.publishAgentChecked(outcome) }
            }
        }
    }

    /// 확인이 끝나면 결과와 상관없이 틱을 한 번 돌린다 — 막 끝난 첫 발행이 다음 확인을 기다리지 않고 보인다.
    private func publishAgentChecked(_ outcome: PublishAgentEnsureOutcome) {
        if let event = PublishAgentNotice.auditEvent(outcome) {
            auditLog?.append(event: event, actor: .watchdog, fields: PublishAgentNotice.auditFields(outcome))
        }
        if let line = PublishAgentNotice.problemLine(outcome) {
            Self.log.error("publish agent not registered: \(line, privacy: .public)")
        }
        engineState.applyPublishAgentProblem(PublishAgentNotice.problemLine(outcome))
        Task { await tick() }
    }

    /// 실제 의존성으로 등록기를 만든다. LaunchAgents 위치·계정 홈·launchd 의 `XDG_STATE_HOME` 은 CLI 합성
    /// 루트와 같은 규칙이다 — Kit 은 엔진 가드 때문에 계정 데이터베이스와 launchd 를 스스로 읽지 않는다.
    nonisolated private static func makePublishAgentRegistrar(
        bundleURL: URL, environment: [String: String]
    ) -> PublishAgentRegistrar? {
        let home = environment["HOME"]
        let account = publishAgentAccountHome()
        let base: String
        if let home, home.hasPrefix("/") {
            base = home
        } else if case .value(let value) = account {
            base = value
        } else {
            return nil
        }
        let launchAgents = URL(fileURLWithPath: base, isDirectory: true)
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        return PublishAgentRegistrar(
            launchAgentsDirectory: launchAgents, uid: getuid(),
            executablePath: PublishAgentNotice.executablePath(bundleURL: bundleURL),
            home: home, xdgConfigHome: environment["XDG_CONFIG_HOME"], xdgStateHome: environment["XDG_STATE_HOME"],
            interval: PublishSchedule.intervalSeconds,
            clock: { Date() },
            sleep: { duration in
                let components = duration.components
                Thread.sleep(forTimeInterval: Double(components.seconds) + Double(components.attoseconds) / 1e18)
            },
            launchctl: LaunchctlRunner(),
            launchdStateHome: {
                let result = LaunchctlRunner().run(["getenv", "XDG_STATE_HOME"])
                guard result.exitCode == 0 else {
                    return .failed("launchctl getenv XDG_STATE_HOME exit \(result.exitCode)"
                                   + (result.firstStderrLine.map { ": \($0)" } ?? ""))
                }
                return .value(String(decoding: result.stdout, as: UTF8.self))
            },
            stateHomePrescription: PublishAgentNotice.stateHomePrescription,
            accountHome: { account })
    }

    /// 계정 데이터베이스의 홈을 등록기의 조회 결과로 감싼다.
    nonisolated private static func publishAgentAccountHome() -> PublishAgentRegistrar.LookupResult {
        let home = accountHome()
        return home.isEmpty ? .failed("uid \(getuid()) 의 계정 홈을 조회하지 못함") : .value(home)
    }

    private func refuseToRun(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "cc-lane 을 시작할 수 없습니다"
        alert.informativeText = message
        alert.alertStyle = .critical
        alert.runModal()
        NSApp.terminate(nil)
    }

    // MARK: - 틱

    private func startTickTimer() {
        let timer = DispatchSource.makeTimerSource(queue: tickQueue)
        timer.schedule(deadline: .now() + Self.tickPeriod, repeating: Self.tickPeriod, leeway: Self.tickLeeway)
        // 핸들러는 `tickQueue` 에서 불린다. 여기서 클로저를 바로 넘기면 메인 액터 격리를
        // 물려받아 첫 발화에서 트랩이 나므로, 비격리 헬퍼가 만든 핸들러를 넘긴다.
        timer.setEventHandler(handler: TickEventHandler.hoppingToMainActor { [weak self] in
            await self?.tick()
        })
        timer.resume()
        tickTimer = timer
    }

    /// 판독과 잠금 탐침만 한다. API 호출 0, 자식 프로세스 0.
    private func tick() async {
        // 틱 침묵은 겹친 틱 가드보다 앞에서 잰다 — 사용량 틱이 걸려 있어도 스케줄러 침묵은 보여야 한다.
        observeTickSilence()
        refreshLatch()
        guard !tickInFlight else {
            tickPending = true
            return
        }
        tickInFlight = true
        defer { tickInFlight = false }
        repeat {
            tickPending = false
            let work = tickWork
            let known = engineState.knownSlugs
            let result = await work.run(knownSlugs: known, now: Date())
            // 한 번만 잰다 — 반영과 다음 확인이 유예 상한의 서로 다른 쪽에 서지 않는다.
            let now = Date()
            engineState.applyTick(result, at: now)
            scheduleNextCheck(after: result, now: now)
            advanceReadRetryFollowUp(result, now: now)
            await engineState.notifications.refresh()
            exportState()
        } while tickPending
    }

    /// 계정 등록 후속 확인과 새 발행을 기다리는 확인 가운데 이른 쪽에 맞춰 다음 틱을 예약한다. 그 틱이 둘을 모두
    /// 다시 계산한다.
    private func scheduleNextCheck(after result: TickResult, now: Date) {
        let intervals = [advanceRegistrationFollowUp(result, now: now), engineState.publishCheckInterval(at: now)]
        guard let interval = intervals.compactMap({ $0 }).min() else { return }
        scheduleFollowUpCheck(after: interval)
    }

    /// 후속 확인에 틱 결과를 넘긴다. 이어 가면 다음 확인까지의 간격을 내고, 끝나면 내린다.
    private func advanceRegistrationFollowUp(_ result: TickResult, now: Date) -> TimeInterval? {
        guard let followUp = registrationFollowUp else { return nil }
        switch followUp.next(after: result, now: now) {
        case .done:
            registrationFollowUp = nil
            return nil
        case .checkAfter(let interval):
            return interval
        }
    }

    /// 예약된 확인이 없을 때만 다음 틱을 메인 큐에 예약한다. 예약된 틱은 늘 하나 이하다.
    private func scheduleFollowUpCheck(after interval: TimeInterval) {
        guard !followUpCheckScheduled else { return }
        followUpCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.followUpCheckScheduled = false
                Task { await self.tick() }
            }
        }
    }

    /// 다시 읽기 후속 확인에 틱 결과를 넘기고, 끝난 계정을 카드에서 내린다. 기다리는 계정이 남고 예약된 확인이 없을 때만
    /// 다음 틱을 메인 큐에 예약한다.
    private func advanceReadRetryFollowUp(_ result: TickResult, now: Date) {
        guard !readRetryFollowUp.accounts.isEmpty else { return }
        let next = readRetryFollowUp.advance(after: result, now: now)
        engineState.applyReadRetrying(readRetryFollowUp.accounts)
        guard case .checkAfter(let interval) = next, !readRetryCheckScheduled else { return }
        readRetryCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.readRetryCheckScheduled = false
                Task { await self.tick() }
            }
        }
    }

    // MARK: - 차용

    /// 차용 컨트롤러를 한 번 만들고 그 타이머를 늘 켠다. 입력을 쓸 수 없으면 팩토리가 강등 컨트롤러를
    /// 돌려주므로 여기에는 앱을 멈추는 경로가 없다 — 차용을 끄는 것은 정책 스위치다. 런타임이 섰으면 그
    /// 래치 게이트로 차용 결과도 보고한다.
    private func startBorrow() {
        guard let auditLog, let core = laneCore else { return }
        borrowController = BorrowController.production(
            core: core, gate: laneSlot?.runtime?.gate, audit: auditLog, accountHome: Self.accountHome(),
            menubarUsageFile: paths.usageFile, policyConfigFile: paths.configFile)

        let period = DispatchTimeInterval.seconds(Int(BorrowPolicyConfig.tickPeriodSeconds))
        let timer = DispatchSource.makeTimerSource(queue: borrowQueue)
        timer.schedule(deadline: .now() + period, repeating: period, leeway: .seconds(2))
        timer.setEventHandler(handler: TickEventHandler.hoppingToMainActor { [weak self] in
            await self?.borrowTick()
        })
        timer.resume()
        borrowTimer = timer
    }

    /// 이 인스턴스가 경로를 정한 XDG 두 값을 볼트에 남긴다. `cc-lane borrow` 가 자기 셸 값을 이것과 대조한다 —
    /// `launchctl setenv` 는 떠 있는 앱에 닿지 않으므로 launchd 값만으로는 지금 앱이 보는 차용 기록을 알 수 없다.
    /// 잠금을 얻은 인스턴스만 부른다. 쓰지 못하면 옛 기록을 지운다 — 앞선 기동의 값이 남으면 CLI 가 이 인스턴스와
    /// 다른 값으로 통과한다. 기록이 없으면 CLI 는 거부한다.
    private func recordBorrowEnvironment() {
        let environment = ProcessInfo.processInfo.environment
        let record = BorrowAppEnvironment(xdgStateHome: environment["XDG_STATE_HOME"],
                                          xdgConfigHome: environment["XDG_CONFIG_HOME"])
        let file = BorrowAppEnvironment.file(vaultRoot: paths.env.vaultRoot)
        do {
            try record.write(to: file)
        } catch {
            Self.log.error("borrow environment record not written: \(String(describing: error), privacy: .public)")
            try? FileManager.default.removeItem(at: file)
            auditLog?.append(event: "borrow_app_environment_write_failed", actor: .menubar,
                             fields: ["error": .string(String(describing: error))])
        }
    }

    /// 계정 데이터베이스의 홈. `$HOME` 이 아니다. 얻지 못하면 빈 문자열이고 팩토리가 강등한다.
    nonisolated private static func accountHome() -> String {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return "" }
        return String(cString: directory)
    }

    private func borrowTick() async {
        guard !borrowTickInFlight, let borrowController else { return }
        borrowTickInFlight = true
        defer { borrowTickInFlight = false }
        await borrowController.tick()
        // 틱이 겹치지 않으므로 그 사이에 다른 틱이 보고를 바꾸지 않는다. `nil` 이면 직전 표시를 그대로 둔다.
        if let report = await borrowController.takeTickReport() {
            await engineState.applyBorrow(report, now: Date())
        } else if case .wiringUnavailable = await borrowController.state {
            engineState.applyBorrowWiringUnavailable(now: Date())
        }
    }

    private func exportState() {
        guard stateWritable, let stateStore else { return }
        do {
            try stateStore.write(durable: durable, derived: engineState.derived(at: Date()))
            engineState.applyStateProblem(nil)
        } catch {
            engineState.applyStateProblem("상태 파일을 쓰지 못했습니다: \(error)")
        }
    }

    // MARK: - 잠자기

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 다른 기기의 사용량은 잠든 동안에도 는다. 캐시를 버리고 곧바로 다시 읽는다.
                self.engineState.invalidateUsageOnWake(at: Date())
                self.laneSlot?.runtime?.noteWake()
                Task { await self.tick() }
                Task {
                    await self.borrowController?.noteWake()
                    await self.borrowTick()
                }
            }
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.exportState() }
        })
    }

    // MARK: - 계정 등록

    /// 인벤토리 환경은 레인 조립과 같은 사용량 환경 해석에서 얻는다. 로그인 명령에 물려줄 환경은 위생을
    /// 마친 뒤의 앱 환경이다. 인벤토리 쓰기와 CLI 찾기는 잠금과 로그인 셸 질의를 기다릴 수 있으므로 메인이
    /// 아니라 흐름 전용 직렬 큐에서 한다.
    private static func makeRegistrationFlow() -> AccountRegistrationFlow? {
        let environment = ProcessInfo.processInfo.environment
        guard let usage = try? UsageEnvironment.resolve(home: environment["HOME"],
                                                        xdgConfigHome: environment["XDG_CONFIG_HOME"],
                                                        xdgStateHome: environment["XDG_STATE_HOME"])
        else { return nil }
        let inventory = usage.inventory
        return AccountRegistrationFlow(
            lifecycle: AccountLifecycle(environment: inventory),
            queue: DispatchQueue(label: "cc-lane.app.account-registration"),
            locator: .system(home: inventory.home, shell: environment["SHELL"]),
            runner: ClaudeAuthProcess(), baseEnvironment: environment,
            openTerminal: { command in Self.openTerminal(with: command) },
            requestPublish: { try? PublishRequest.request(directory: usage.usageDirectory) })
    }

    /// 등록을 마친 계정의 후속 확인을 걸고 곧바로 틱을 돌린다 — 카드가 다음 정규 틱을 기다리지 않고 보인다.
    private func registrationCompleted(_ account: RegistrationAccount) {
        registrationFollowUp = RegistrationFollowUp(accountID: account.id, startedAt: Date())
        Task { await tick() }
    }

    /// 로그인 명령을 클립보드에 넣고 터미널 앱을 연다. 붙여 넣어 실행하는 것은 사람이다.
    private static func openTerminal(with command: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(command, forType: .string)
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
        else { return }
        NSWorkspace.shared.openApplication(at: terminal, configuration: NSWorkspace.OpenConfiguration())
    }

    /// 등록 창이 닫혔다. 진행 중인 로그인 프로세스를 끝내고 다음 열림을 입력 단계에서 시작한다.
    func registrationWindowClosed() {
        registrationFlow?.cancel()
    }

    // MARK: - config

    private func reloadConfig() {
        do {
            engineState.applyConfig(try configDocument.load())
        } catch {
            engineState.applyConfigProblem("설정을 읽지 못했습니다: \(error)", autoSwap: error.autoSwap)
        }
    }

    // MARK: - MenuActions

    func setShowInMenuBar(_ shown: Bool, slug: String) {
        do {
            engineState.applyConfig(try configDocument.setShowInMenuBar(shown, slug: slug))
            auditLog?.append(event: "menubar_toggle", actor: .menubar,
                             fields: ["slug": .string(slug), "shown": .bool(shown)])
        } catch {
            engineState.applyConfigProblem("상단바 표시를 저장하지 못했습니다: \(error)", autoSwap: error.autoSwap)
        }
    }

    /// 저장에 실패하면 순서를 바꾸지 않고 설정 문제로 보인다.
    func setAccountSort(_ order: AccountSortOrder) {
        do {
            engineState.applyConfig(try configDocument.setAccountSort(order))
            engineState.applyAccountSort(order)
            auditLog?.append(event: "menubar_account_sort", actor: .menubar,
                             fields: ["order": .string(order.rawValue)])
        } catch {
            engineState.applyConfigProblem("정렬 기준을 저장하지 못했습니다: \(error)", autoSwap: error.autoSwap)
        }
    }

    func acceptNotificationPriming() {
        Task { await engineState.notifications.primingAccepted() }
    }

    func openNotificationSettings() {
        NSWorkspace.shared.open(NotificationGate.settingsDeepLink)
    }

    /// 확인을 받은 뒤 게이트에 해제를 요청한다. 결과는 게이트의 io 큐에서 오므로 메인으로 옮겨 처리한다.
    func releaseLatch(incident: UUID) {
        guard let runtime = laneSlot?.runtime else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "자동 스왑 정지를 해제할까요?"
        alert.informativeText = "정지 원인을 확인했을 때만 해제하세요. 해제하면 자동 스왑이 다시 자격증명을 바꿀 수 있습니다."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "해제")
        alert.addButton(withTitle: "취소")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        runtime.gate.release(acknowledging: incident, by: .menubar) { [weak self] result in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.latchReleased(result, incident: incident) }
            }
        }
    }

    var resetPassMenuEnabled: Bool { ResetPassPresentation.menuEnabled(resetPassFile: paths.resetPassFile) }

    /// 날짜 선택기와 종류 팝업을 담은 대화상자를 거쳐 적는다. 팝업은 자리표시 항목으로 열리고, 종류를 고르기
    /// 전에는 「추가」 버튼이 눌리지 않는다 — `NSPopUpButton` 은 선택 없음 상태를 그리지 못한다.
    func addResetPass(account: String) {
        guard resetPassMenuEnabled else { return }
        NSApp.activate()
        let picker = NSDatePicker()
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        picker.minDate = Date()
        picker.dateValue = Calendar.autoupdatingCurrent.startOfDay(for: Date().addingTimeInterval(7 * 86_400))
        let kinds: [ResetPassKind] = [.both, .fiveHour]
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        let ccCmds = engineState.ccCmds
        popup.addItems(withTitles: ["종류를 고르세요"] + kinds.map { ResetPassPresentation.kindText($0, ccCmds: ccCmds) })
        popup.selectItem(at: 0)
        let stack = NSStackView(views: [picker, popup])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: 60)
        let alert = NSAlert()
        alert.messageText = "\(account) 리셋권 추가"
        alert.informativeText = "만료 시각과 Resets 화면의 칸 이름(전체 초기화·5시간 초기화)을 고르세요."
        alert.accessoryView = stack
        let addButton = alert.addButton(withTitle: "추가")
        alert.addButton(withTitle: "취소")
        addButton.isEnabled = false
        let selection = KindSelection(addButton: addButton)
        popup.target = selection
        popup.action = #selector(KindSelection.changed(_:))
        let response = withExtendedLifetime(selection) { alert.runModal() }
        guard response == .alertFirstButtonReturn else { return }
        let index = popup.indexOfSelectedItem - 1
        guard kinds.indices.contains(index) else { return }
        let expires = Int64(picker.dateValue.timeIntervalSince1970.rounded(.down))
        let kind = kinds[index]
        writeResetPass("추가") { store, now in
            try store.add(account: account, kind: kind, expiresAtEpoch: expires, note: nil, now: now)
        }
    }

    func useResetPass(account: String, passID: String) {
        writeResetPass("사용 표시") { store, now in
            try store.use(account: account, passID: passID, kind: nil, now: now)
        }
    }

    func setResetPassKind(passID: String, kind: ResetPassKind) {
        writeResetPass("종류 지정") { store, now in
            try store.setKind(passID: passID, kind: kind, now: now)
        }
    }

    func removeResetPass(passID: String) {
        guard resetPassMenuEnabled else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "리셋권 \(passID) 를 삭제할까요?"
        alert.informativeText = "잘못 적은 리셋권만 삭제하세요. 쓴 리셋권은 삭제하지 말고 사용 표시하세요."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "삭제")
        alert.addButton(withTitle: "취소")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        writeResetPass("삭제") { store, now in
            try store.remove(passID: passID, now: now)
        }
    }

    /// 요청을 전용 큐에서 쓰고, 쓰였으면 카드를 다시 읽는 중으로 바꾼다. 쓰지 못하면 카드는 그대로이고 로그만 남는다.
    func retryRead(account: String) {
        let environment = ProcessInfo.processInfo.environment
        guard let usage = try? UsageEnvironment.resolve(home: environment["HOME"],
                                                        xdgConfigHome: environment["XDG_CONFIG_HOME"],
                                                        xdgStateHome: environment["XDG_STATE_HOME"])
        else {
            Self.log.error("read retry not requested: usage directory unresolved")
            return
        }
        let directory = usage.usageDirectory
        let pressed = Date()
        readRetryQueue.async { [weak self] in
            do {
                try ReadRetryRequest.request(account: account, at: pressed, directory: directory)
            } catch {
                let reason = String(describing: error)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        Self.log.error("read retry not requested: \(reason, privacy: .private)")
                    }
                }
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.readRetryRequested(account, at: pressed) }
            }
        }
    }

    private func readRetryRequested(_ account: String, at pressed: Date) {
        readRetryFollowUp.press(account, at: pressed)
        engineState.applyReadRetrying(readRetryFollowUp.accounts)
        Task { await tick() }
    }

    /// 리셋권 기록 쓰기를 전용 큐에서 한다. 결과는 다음 틱이 보이고, 실패만 대화상자로 알린다.
    private func writeResetPass(_ action: String,
                                _ write: @escaping @Sendable (ResetPassStore, Int64) throws -> Void) {
        guard let file = paths.resetPassFile else { return }
        resetPassQueue.async { [weak self] in
            let now = Int64(Date().timeIntervalSince1970.rounded(.down))
            do {
                try write(ResetPassStore(file: file), now)
            } catch {
                let reason = String(describing: error)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.resetPassWriteFailed(action, reason: reason) }
                }
            }
        }
    }

    private func resetPassWriteFailed(_ action: String, reason: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "리셋권 \(action)에 실패했습니다"
        alert.informativeText = reason
        alert.alertStyle = .warning
        alert.addButton(withTitle: "확인")
        alert.runModal()
    }

    func quit() {
        NSApp.terminate(nil)
    }
}
