import AppKit
import CCLaneKit
import os

/// 드롭다운과 설정 창이 부르는 동작. 뷰는 이것과 `EngineState` 만 받고 아무것도 소유하지 않는다.
@MainActor
protocol MenuActions: AnyObject {
    func setShowInMenuBar(_ shown: Bool, slug: String)
    func acceptNotificationPriming()
    func openNotificationSettings()
    func quit()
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

    private let paths: AppPaths
    private let configDocument: PolicyConfigDocument
    private let tickWork: TickWork
    private let tickQueue = DispatchQueue(label: "cc-lane.app.tick")
    private let configQueue = DispatchQueue(label: "cc-lane.app.config-watch")

    private var daemonLock: DaemonLock?
    private var auditLog: AuditLog?
    private var stateStore: StateStore<AppDurableState, AppDerivedState>?
    private var tickTimer: DispatchSourceTimer?
    private var configWatcher: ConfigDirectoryWatcher?
    private var durable: AppDurableState = .initial
    /// durable 을 되읽지 못했으면 상태 파일을 쓰지 않는다 — 판본이 다른 파일을 이 판본의
    /// 빈 durable 로 덮으면 그 파일이 지키던 상태가 사라진다.
    private var stateWritable = false
    private var tickInFlight = false
    private var workspaceObservers: [NSObjectProtocol] = []

    override init() {
        // 앱이 앞으로 `claude` 나 레거시 도구를 띄울 경우를 위한 위생이다. 그 둘은 이 변수를 읽는다.
        unsetenv("CLAUDECODE")
        unsetenv("CLAUDE_CODE_ENTRYPOINT")
        let paths = AppPaths.resolve(environment: ProcessInfo.processInfo.environment)
        self.paths = paths
        self.configDocument = PolicyConfigDocument(url: paths.configFile)
        self.tickWork = TickWork(
            reader: UsageSnapshotReader(path: paths.usageFile),
            keychain: KeychainStores.production(keychainPath: paths.keychainPath),
            keychainAccount: paths.keychainAccount)
        self.engineState = EngineState(
            notifications: NotificationGate(authorizer: UserNotificationAuthorizer()))
        super.init()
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

        startTickTimer()
        observeWorkspace()
        assertOwnership()

        Task {
            await engineState.notifications.checkAtLaunch()
            await tick()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        tickTimer?.cancel()
        tickTimer = nil
        configWatcher?.cancel()
        exportState()
    }

    // MARK: - 소유 단언

    private func assertOwnership() {
        var held: Set<OwnedComponent> = [.engineState]
        if stateStore != nil { held.insert(.stateStore) }
        if auditLog != nil { held.insert(.auditLog) }
        if daemonLock != nil { held.insert(.daemonLock) }
        if tickTimer != nil { held.insert(.tickTimer) }
        if configWatcher?.isWatching == true { held.insert(.configWatcher) }
        let report = OwnershipReport(
            ownerType: String(describing: Self.self),
            ownerIsApplicationDelegate: ApplicationDelegateRegistry.shared.isSoleRegistrant(self),
            held: held)
        do {
            let event = try OwnershipAssertion.check(report)
            auditLog?.append(event)
        } catch {
            // 빠진 것이 없어도 정체성 판정만으로 위반이 될 수 있으므로, 둘 다 남겨야 원인이 보인다.
            let appDelegateType = NSApp.delegate.map { String(describing: type(of: $0)) } ?? "nil"
            Self.log.fault("ownership assertion failed: \(String(describing: error), privacy: .public) NSApp.delegate=\(appDelegateType, privacy: .public)")
            auditLog?.append(event: "app_ownership_violated", actor: .menubar,
                             fields: ["owner": .string(error.ownerType),
                                      "owner_is_application_delegate": .bool(error.ownerIsApplicationDelegate),
                                      "nsapp_delegate_type": .string(appDelegateType),
                                      "missing": .array(error.missing.map { .string($0.rawValue) })])
            refuseToRun("""
                엔진·타이머의 소유가 앱 델리게이트에 있지 않습니다.
                보고자: \(error.ownerType) · 등록된 유일한 델리게이트인가: \(error.ownerIsApplicationDelegate)
                빠진 것: \(error.missing.map(\.rawValue))
                """)
        }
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
        guard !tickInFlight else { return }
        tickInFlight = true
        defer { tickInFlight = false }
        let work = tickWork
        let known = engineState.knownSlugs
        let result = await work.run(knownSlugs: known, now: Date())
        engineState.applyTick(result, at: Date())
        await engineState.notifications.refresh()
        exportState()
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
                self.engineState.invalidateUsageOnWake()
                Task { await self.tick() }
            }
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.exportState() }
        })
    }

    // MARK: - config

    private func reloadConfig() {
        do {
            engineState.applyConfig(try configDocument.load())
        } catch {
            engineState.applyConfigProblem("설정을 읽지 못했습니다: \(error)")
        }
    }

    // MARK: - MenuActions

    func setShowInMenuBar(_ shown: Bool, slug: String) {
        do {
            engineState.applyConfig(try configDocument.setShowInMenuBar(shown, slug: slug))
            auditLog?.append(event: "menubar_toggle", actor: .menubar,
                             fields: ["slug": .string(slug), "shown": .bool(shown)])
        } catch {
            engineState.applyConfigProblem("상단바 표시를 저장하지 못했습니다: \(error)")
        }
    }

    func acceptNotificationPriming() {
        Task { await engineState.notifications.primingAccepted() }
    }

    func openNotificationSettings() {
        NSWorkspace.shared.open(NotificationGate.settingsDeepLink)
    }

    func quit() {
        NSApp.terminate(nil)
    }
}
