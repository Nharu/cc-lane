import Foundation

/// `publish-agent` 동사의 종료 코드. CLI 의 기존 어휘를 그대로 쓴다.
package enum PublishAgentExit: Int32, Equatable, Sendable {
    case success = 0
    case refused = 1
    case drifted = 3
}

/// 한 동사의 결과. 출력은 값으로만 돌려주고 콘솔에 쓰는 것은 호출자다.
package struct PublishAgentReport: Equatable, Sendable {
    package let exit: PublishAgentExit
    package let out: [String]
    package let err: [String]

    package init(exit: PublishAgentExit, out: [String] = [], err: [String] = []) {
        self.exit = exit
        self.out = out
        self.err = err
    }
}

/// 앱이 시작할 때 부르는 `ensure()` 의 결과.
package enum PublishAgentEnsureOutcome: Equatable, Sendable {
    /// 구성이 맞아 아무것도 하지 않았다.
    case current
    /// 등록 순서가 종료 0 으로 끝났다.
    case registered
    /// 잡은 올라갔으나 첫 실행 줄이나 봉투 확인이 실패했다. 다음 발행 틱에 스스로 회복할 수 있다.
    case registeredUnconfirmed(reason: String, lines: [String])
    /// 다른 등록이나 해제가 등록 잠금을 쥐고 있어 이번에는 확인하지 않았다.
    case skipped
    /// 사전 거부, plist 쓰기 실패, bootstrap 실패, 환경 해석 실패.
    case failed(reason: String, lines: [String])
}

/// 주기 발행 LaunchAgent 의 `register`·`unregister`·`status` 순서와 앱 시작 때의 `ensure`.
///
/// 환경을 직접 읽지 않는다. 셸 값, launchd 사용자 문맥의 상태 루트, 계정 홈, 실행 파일 경로는 모두
/// 합성 루트가 구해 넘긴다 — Kit 은 엔진 가드 아래에 있고, 시험이 기기의 실제 계정과 launchd 도메인에
/// 기대지 않아야 하기 때문이다.
package struct PublishAgentRegistrar {
    /// 주입된 조회 함수의 결과.
    package enum LookupResult: Equatable, Sendable {
        case value(String)
        case failed(String)
    }

    package static let unchanged = "등록은 바뀌지 않음"
    package static let notRegistered = "등록되지 않음"
    package static let retained = "등록은 유지됨"
    package static let nothingInstalled = "설치된 것이 없음"
    /// 상태 낱말이 아닌 사유 줄이 없을 때의 사유.
    package static let noReason = "사유 없음"
    /// 등록 잠금 파일의 이름. 로그 디렉터리 아래에 둔다.
    package static let registerLockFileName = "publish-agent-register.lock"

    /// 실제 경로끼리 비교한다 — `/tmp` 는 `/private/tmp` 로 풀린다. 사용자별 임시 디렉터리는
    /// `/private/var/folders` 아래로 풀리므로 따로 두지 않는다.
    private static let ephemeralRoots = ["/tmp", "/private/tmp", "/private/var/folders"]
    /// 앱 설치 전의 적용 절차. 레포 루트에서 사람이 실행한다.
    package static let applyCommand = "swift build -c release && install -d \"$HOME/.local/libexec/cc-lane\" "
        + "&& install -m 755 .build/release/cc-lane \"$HOME/.local/libexec/cc-lane/cc-lane\" "
        + "&& \"$HOME/.local/libexec/cc-lane/cc-lane\" publish-agent register"

    /// 내린 옛 잡의 종료를 기다리는 상한. SIGTERM 을 무시하는 잡도 launchd 가 약 5초 뒤 강제로 끝낸다.
    private static let terminationBudget: Duration = .seconds(7)
    /// `bootstrap` 을 부르는 횟수의 상한. 첫 시도를 포함한다.
    private static let bootstrapAttempts = 3
    private static let bootstrapRetryDelay: Duration = .seconds(1)

    private let launchAgentsDirectory: URL
    private let uid: uid_t
    private let executablePath: String?
    private let isExecutable: (String) -> Bool
    private let home: String?
    private let xdgConfigHome: String?
    private let xdgStateHome: String?
    private let interval: Int64
    private let clock: () -> Date
    private let sleep: (Duration) -> Void
    private let launchctl: any LaunchctlSpawning
    private let launchdStateHome: () -> LookupResult
    private let stateHomePrescription: String
    private let accountHome: () -> LookupResult
    private let token: PublishAgentToken.Generator
    private let waitBudget: Duration
    private let pollInterval: Duration
    private let lockBudget: Duration

    /// `executablePath` 는 호출자가 실제 경로까지 푼 값이고, 구하지 못했으면 nil 이다. `lockBudget` 은
    /// `register()` 와 `unregister()` 가 등록 잠금을 기다리는 상한이며, `ensure()` 는 이 값과 상관없이
    /// 기다리지 않는다.
    package init(launchAgentsDirectory: URL, uid: uid_t, executablePath: String?,
                 isExecutable: @escaping (String) -> Bool = { access($0, X_OK) == 0 },
                 home: String?, xdgConfigHome: String?, xdgStateHome: String?, interval: Int64,
                 clock: @escaping () -> Date, sleep: @escaping (Duration) -> Void,
                 launchctl: any LaunchctlSpawning,
                 launchdStateHome: @escaping () -> LookupResult, stateHomePrescription: String,
                 accountHome: @escaping () -> LookupResult,
                 token: @escaping PublishAgentToken.Generator = PublishAgentToken.system,
                 waitBudget: Duration = .seconds(20), pollInterval: Duration = .milliseconds(500),
                 lockBudget: Duration = .seconds(30)) {
        self.launchAgentsDirectory = launchAgentsDirectory
        self.uid = uid
        self.executablePath = executablePath
        self.isExecutable = isExecutable
        self.home = home
        self.xdgConfigHome = xdgConfigHome
        self.xdgStateHome = xdgStateHome
        self.interval = interval
        self.clock = clock
        self.sleep = sleep
        self.launchctl = launchctl
        self.launchdStateHome = launchdStateHome
        self.stateHomePrescription = stateHomePrescription
        self.accountHome = accountHome
        self.token = token
        self.waitBudget = waitBudget
        self.pollInterval = pollInterval
        self.lockBudget = lockBudget
    }

    package var plistURL: URL { launchAgentsDirectory.appendingPathComponent(PublishAgentSpec.plistFileName) }
    private var domain: String { "gui/\(uid)" }
    private var service: String { "\(domain)/\(PublishAgentSpec.label)" }

    // MARK: register

    package func register() -> PublishAgentReport {
        // 1. 시작 시각과 이 등록의 토큰.
        let started = Self.seconds(clock())
        let registrationToken = token()

        // 2. 사전 거부.
        let checked: Preflight
        switch preflight() {
        case .refused(let report): return report
        case .passed(let passed): checked = passed
        }

        // 3. 로그 디렉터리.
        let log = PublishAgentLog(environment: checked.environment)
        let directoryResult = log.ensureDirectory()
        if directoryResult != 0 {
            return refuse(["로그 디렉터리를 만들지 못함: \(log.directory.path) (errno \(directoryResult))"])
        }

        // 잡을 내리기 전에 등록 잠금을 기다린다. 다른 등록이나 해제와 겹치면 서로의 plist 를 지울 수 있다.
        let lock: RegisterLock
        switch RegisterLock.acquire(path: Self.registerLockPath(log), budget: lockBudget,
                                    pollInterval: pollInterval, sleep: sleep) {
        case .acquired(let acquired): lock = acquired
        case .busy: return refuse([lockBusyReason])
        case .failed(let reason): return refuse([reason])
        }
        defer { lock.release() }
        return install(checked, log: log, started: started, token: registrationToken)
    }

    // MARK: ensure

    /// 앱이 시작할 때 부른다. 등록 잠금을 기다리지 않고 한 번만 시도하며, 잠금을 얻으면 구성 어긋남을
    /// 계산해 어긋남이 있을 때만 잠금을 쥔 채 `register()` 와 같은 순서로 등록한다. 봉투의 낡음과 틀림은
    /// 어긋남으로 보지 않는다 — 기기를 꺼 두었다 켠 것만으로 발행기를 내렸다 올리지 않기 위해서다.
    package func ensure() -> PublishAgentEnsureOutcome {
        let started = Self.seconds(clock())
        let registrationToken = token()

        let environment: UsageEnvironment
        do {
            environment = try UsageEnvironment.resolve(home: home, xdgConfigHome: xdgConfigHome,
                                                       xdgStateHome: xdgStateHome)
        } catch {
            return Self.outcome(refuse(["HOME·XDG_CONFIG_HOME·XDG_STATE_HOME 이 해석되지 않음: \(error)"]))
        }
        let log = PublishAgentLog(environment: environment)
        let directoryResult = log.ensureDirectory()
        if directoryResult != 0 {
            return Self.outcome(refuse(["로그 디렉터리를 만들지 못함: \(log.directory.path) (errno \(directoryResult))"]))
        }

        let lock: RegisterLock
        switch RegisterLock.acquire(path: Self.registerLockPath(log), budget: .zero,
                                    pollInterval: pollInterval, sleep: sleep) {
        case .acquired(let acquired): lock = acquired
        case .busy: return .skipped
        case .failed(let reason): return Self.outcome(refuse([reason]))
        }
        defer { lock.release() }

        // launchctl 이 답하지 않은 것을 잡이 없는 어긋남으로 읽으면 멀쩡한 잡을 내렸다 올린다.
        let configuration = configuration()
        if configuration.servicePrint.exitCode == -1 {
            return Self.outcome(refuse(unansweredPrint(configuration.servicePrint)))
        }
        if configuration.isCurrent { return .current }
        let checked: Preflight
        switch preflight() {
        case .refused(let report): return Self.outcome(report)
        case .passed(let passed): checked = passed
        }
        let checkedLog = PublishAgentLog(environment: checked.environment)
        return Self.outcome(install(checked, log: checkedLog, started: started, token: registrationToken))
    }

    /// 등록 보고를 `ensure()` 의 결과로 옮긴다.
    private static func outcome(_ report: PublishAgentReport) -> PublishAgentEnsureOutcome {
        switch report.exit {
        case .success: return .registered
        case .refused, .drifted:
            let reason = failureReason(report.err)
            if report.err.first == retained {
                return .registeredUnconfirmed(reason: reason, lines: report.err)
            }
            return .failed(reason: reason, lines: report.err)
        }
    }

    /// 보고의 `err` 가운데 상태 낱말이 아닌 첫 줄. 줄바꿈은 공백으로 바꾸고, 그런 줄이 없으면 `사유 없음` 이다.
    package static func failureReason(_ err: [String]) -> String {
        let statusWords: Set<String> = [unchanged, notRegistered, retained]
        guard let line = err.first(where: { !statusWords.contains($0) }) else { return noReason }
        return line.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    // MARK: 등록 순서

    /// 사전 거부를 통과한 값.
    private struct Preflight {
        let programPath: String
        let environment: UsageEnvironment
    }

    private enum PreflightResult {
        case passed(Preflight)
        case refused(PublishAgentReport)
    }

    /// 사전 거부. launchctl 을 부르는 두 검사가 마지막이다.
    private func preflight() -> PreflightResult {
        func refused(_ reasons: [String]) -> PreflightResult { .refused(refuse(reasons)) }
        guard let programPath = executablePath else {
            return refused(["실행 파일의 실제 경로를 구하지 못함"])
        }
        guard isExecutable(programPath) else {
            return refused(["실행할 수 없음: \(programPath)"])
        }
        if Self.isEphemeral(programPath) {
            return refused([
                "프로그램 경로가 임시 루트 아래이거나 .build 성분을 가짐: \(programPath)",
                "이 경로를 잡에 고정하면 make clean 이나 다시 빌드할 때 잡이 죽는다.",
                "레포 루트에서 다음 한 줄로 고정 사본을 만들고 등록한다:",
                Self.applyCommand,
            ])
        }
        switch readPlist() {
        case .absent, .ours: break
        case .unparseable: return refused(["기존 plist 를 해석하지 못함: \(plistURL.path)"])
        case .foreign: return refused(["기존 plist 의 Label 이 우리 것이 아님: \(plistURL.path)"])
        }
        let environment: UsageEnvironment
        do {
            environment = try UsageEnvironment.resolve(home: home, xdgConfigHome: xdgConfigHome,
                                                       xdgStateHome: xdgStateHome)
        } catch {
            return refused(["HOME·XDG_CONFIG_HOME·XDG_STATE_HOME 이 해석되지 않음: \(error)"])
        }
        let homePrescription = "HOME 을 계정 홈으로 둔 셸(새 로그인 셸 등)에서 다시 등록한다."
        switch accountHome() {
        case .failed(let reason):
            return refused(["계정 홈을 조회하지 못함: \(reason)",
                            "셸의 HOME: \(environment.inventory.home)", homePrescription])
        case .value(let accountHome) where accountHome != environment.inventory.home:
            return refused(["셸의 HOME 이 계정 홈과 다름",
                            "셸의 HOME: \(environment.inventory.home)", "계정 홈: \(accountHome)",
                            homePrescription])
        case .value:
            break
        }
        let domainResult = launchctl.run(["print", domain])
        if domainResult.exitCode != 0 {
            return refused(["launchctl print \(domain) 가 0 이 아님 (exit \(domainResult.exitCode)): gui 도메인이 없음"])
        }
        let shellStateHome = Self.normalized(xdgStateHome)
        switch launchdStateHome() {
        case .failed(let reason):
            return refused(["launchd 사용자 문맥의 XDG_STATE_HOME 을 읽지 못함: \(reason)",
                            "셸: \(shellStateHome ?? "없음")", stateHomePrescription])
        case .value(let raw):
            let launchdValue = Self.normalized(Self.trimmingTrailingNewlines(raw))
            if launchdValue != shellStateHome {
                return refused(["셸의 XDG_STATE_HOME 이 launchd 사용자 문맥의 값과 다름",
                                "셸: \(shellStateHome ?? "없음")", "launchd: \(launchdValue ?? "없음")",
                                stateHomePrescription])
            }
        }
        return .passed(Preflight(programPath: programPath, environment: environment))
    }

    /// 등록 잠금을 쥔 채 도는 4~9단계. 로그 디렉터리는 호출자가 이미 만들었다.
    private func install(_ checked: Preflight, log: PublishAgentLog, started: Int64,
                         token registrationToken: String) -> PublishAgentReport {
        let programPath = checked.programPath
        let environment = checked.environment

        // 4. 올라와 있는 잡을 내리고 끝날 때까지 기다린다. `print` 는 종료 상태만 보고, launchctl 이 답하지
        // 않았으면 아무것도 바꾸지 않고 거부한다. `bootout` 은 옛 프로세스가 끝나기 전에 돌아오고 이미 종료
        // 중인 잡에는 실패할 수 있으므로, 종료 코드와 상관없이 기다린다.
        var bootedOut = false
        var exitUnconfirmed = false
        let servicePrint = launchctl.run(["print", service])
        if servicePrint.exitCode == -1 { return refuse(unansweredPrint(servicePrint)) }
        if servicePrint.exitCode == 0 {
            let result = launchctl.run(["bootout", service])
            exitUnconfirmed = !waitForServiceExit()
            if exitUnconfirmed && result.exitCode != 0 {
                return refuse(["기존 잡을 내리지 못함 (exit \(result.exitCode))"] + Self.stderrLine(result))
            }
            bootedOut = true
        }

        // 5. plist 를 원자적으로 쓴다.
        let spec = PublishAgentSpec(programPath: programPath, home: environment.inventory.home,
                                    xdgConfigHome: xdgConfigHome, xdgStateHome: xdgStateHome,
                                    token: registrationToken, interval: interval, logPath: log.path.path)
        let header = ["프로그램 경로: \(programPath)", "plist: \(plistURL.path)"]
        do {
            try ensureLaunchAgentsDirectory()
            try StoreIO.writeAtomic(spec.render(), to: plistURL, permissions: StoreIO.FilePermissions(raw: 0o644))
        } catch {
            return PublishAgentReport(exit: .refused, out: header,
                                      err: [bootedOut ? Self.notRegistered : Self.unchanged,
                                            "plist 를 쓰지 못함: \(error)"])
        }

        // 6. 올린다. 실패하면 방금 쓴 plist 를 지운다 — 옛 plist 는 되살리지 않는다.
        let bootstrap = bootstrapWithRetry()
        if bootstrap.exitCode != 0 {
            _ = unlink(plistURL.path)
            var reasons = ["launchctl bootstrap 실패 (exit \(bootstrap.exitCode))"] + Self.stderrLine(bootstrap)
            if exitUnconfirmed {
                reasons.append("옛 잡의 종료를 확인하지 못함 (상한 \(Self.terminationBudget.components.seconds)초)")
            }
            return PublishAgentReport(exit: .refused, out: header, err: [Self.notRegistered] + reasons)
        }

        // 7. 이 등록의 토큰을 단 실행 줄을 기다린다.
        guard let found = waitForRunnerLine(log: log, notBefore: started, token: registrationToken) else {
            return PublishAgentReport(exit: .refused, out: header,
                                      err: [Self.retained,
                                            "\(waitBudget.components.seconds)초 안에 이 등록의 토큰을 단 실행 줄이 없음: \(log.path.path)"])
        }

        // 8. 디스크의 plist 를 다시 읽고 봉투를 확인한다.
        var checks: [String] = []
        var failures: [String] = []
        let expectedInterval: Int64
        if case .ours(let written) = readPlist(), written.interval == interval {
            expectedInterval = written.interval
            checks.append("확인 StartInterval: 통과 (\(written.interval))")
        } else {
            expectedInterval = interval
            let reason = "plist 의 StartInterval 을 다시 읽지 못했거나 \(interval) 이 아님"
            checks.append("확인 StartInterval: 실패 — \(reason)")
            failures.append(reason)
        }
        let envelope = UsageEnvelopeCheck.check(file: environment.usageFile, expectedInterval: expectedInterval,
                                                ownerUid: uid, now: Self.seconds(clock()),
                                                mode: .register(notBefore: started))
        if envelope.isEmpty {
            checks.append("확인 봉투: 통과 (\(environment.usageFile.path))")
        } else {
            for failure in envelope {
                checks.append("확인 봉투: 실패 — \(failure.message)")
                failures.append(failure.message)
            }
        }

        // 9. 출력과 종료.
        let exitCode = found.line.exit
        let out = header + ["잡이 남긴 줄:"] + found.precedingLines.map { "  " + $0 } + ["  " + found.text] + checks
        if failures.isEmpty && exitCode == 0 {
            return PublishAgentReport(exit: .success, out: out + ["결과: 등록됨"])
        }
        var reasons = failures
        if exitCode != 0 {
            reasons.insert("잡의 실행이 exit=\(exitCode) 로 끝남", at: 0)
        }
        return PublishAgentReport(exit: .refused, out: out + ["결과: 등록됐으나 확인 실패"],
                                  err: [Self.retained] + reasons)
    }

    private func refuse(_ reasons: [String]) -> PublishAgentReport {
        PublishAgentReport(exit: .refused, err: [Self.unchanged] + reasons)
    }

    /// 등록 잠금을 기다리는 상한을 다 쓴 사유.
    private var lockBusyReason: String {
        "다른 발행 에이전트 등록이나 해제가 끝나지 않음(\(lockBudget.components.seconds)초)"
    }

    /// 첫 서비스 조회가 -1 일 때의 사유. launchctl 이 답하지 않은 것이라 잡이 없다는 근거가 되지 않는다.
    private func unansweredPrint(_ result: LaunchctlResult) -> [String] {
        ["launchctl print \(service) 가 답하지 않음 (exit \(result.exitCode)): 잡이 올라와 있는지 확인하지 못함"]
            + Self.stderrLine(result)
    }

    /// 옛 잡이 내려갔는지 바로 한 번 보고, 상한을 다 쓸 때까지 주입한 sleep 사이마다 다시 본다. 내려간 것을
    /// 확인했으면 true 다. -1 은 launchctl 이 답하지 못한 것이라 종료의 근거가 되지 않고, 멈춘 launchctl 을
    /// 되풀이해 부르지 않도록 대기도 그 자리에서 끝낸다.
    private func waitForServiceExit() -> Bool {
        var waited: Duration = .zero
        while true {
            let exitCode = launchctl.run(["print", service]).exitCode
            if exitCode == -1 { return false }
            if exitCode != 0 { return true }
            if waited >= Self.terminationBudget { return false }
            sleep(pollInterval)
            waited += pollInterval
        }
    }

    /// 새 잡을 올리고 마지막 시도의 결과를 돌려준다. 옛 잡이 종료 중일 때의 실패는 다른 입출력 오류와 종료
    /// 코드로 구별되지 않으므로 값을 가리지 않고 다시 시도한다. launchctl 이 답하지 못한 -1 만 다시 부르지 않는다.
    private func bootstrapWithRetry() -> LaunchctlResult {
        var attempt = 1
        while true {
            let result = launchctl.run(["bootstrap", domain, plistURL.path])
            if result.exitCode == 0 || result.exitCode == -1 || attempt >= Self.bootstrapAttempts { return result }
            sleep(Self.bootstrapRetryDelay)
            attempt += 1
        }
    }

    /// 줄을 바로 한 번 보고, 대기 예산을 다 쓸 때까지 주입한 sleep 사이마다 다시 본다.
    private func waitForRunnerLine(log: PublishAgentLog, notBefore: Int64, token: String) -> PublishAgentLog.Found? {
        if let found = log.findRunnerLine(notBefore: notBefore, token: token) { return found }
        var waited: Duration = .zero
        while waited < waitBudget {
            sleep(pollInterval)
            waited += pollInterval
            if let found = log.findRunnerLine(notBefore: notBefore, token: token) { return found }
        }
        return nil
    }

    private func ensureLaunchAgentsDirectory() throws {
        var info = stat()
        if stat(launchAgentsDirectory.path, &info) == 0 { return }
        try StoreIO.ensureDirectory(at: launchAgentsDirectory, permissions: .ownerAll)
    }

    // MARK: unregister

    /// 등록과 같은 잠금을 쥔 채 잡을 내리고 plist 를 지운다. 잠금을 얻지 못하면 아무것도 바꾸지 않고 거부한다.
    ///
    /// 잠금 위치는 셸의 `XDG_STATE_HOME` 이 아니라 launchd 사용자 문맥의 값으로 정한다. 잡을 내리고 올리는
    /// 등록은 두 값이 같을 때만 진행하므로 그 등록이 쥔 잠금은 늘 launchd 값 아래에 있고, 셸 값이 달라도
    /// 해제는 할 수 있다.
    package func unregister() -> PublishAgentReport {
        let log: PublishAgentLog
        switch unregisterLog() {
        case .refused(let report): return report
        case .located(let located): log = located
        }
        let directoryResult = log.ensureDirectory()
        if directoryResult != 0 {
            return refuseUnregister(["로그 디렉터리를 만들지 못함: \(log.directory.path) (errno \(directoryResult))"])
        }

        let lock: RegisterLock
        switch RegisterLock.acquire(path: Self.registerLockPath(log), budget: lockBudget,
                                    pollInterval: pollInterval, sleep: sleep) {
        case .acquired(let acquired): lock = acquired
        case .busy: return refuseUnregister([lockBusyReason])
        case .failed(let reason): return refuseUnregister([reason])
        }
        defer { lock.release() }

        // 기다리는 동안 등록이 plist 를 새로 쓸 수 있으므로 잠금을 얻은 뒤에 읽는다.
        let plistPresent: Bool
        switch readPlist() {
        case .absent: plistPresent = false
        case .ours: plistPresent = true
        case .unparseable:
            return PublishAgentReport(exit: .refused, err: ["해제하지 않음", "plist 를 해석하지 못함: \(plistURL.path)"])
        case .foreign:
            return PublishAgentReport(exit: .refused,
                                      err: ["해제하지 않음", "plist 의 Label 이 우리 것이 아님: \(plistURL.path)"])
        }

        let servicePrint = launchctl.run(["print", service])
        if servicePrint.exitCode == -1 { return refuseUnregister(unansweredPrint(servicePrint)) }
        let jobPresent = servicePrint.exitCode == 0
        if jobPresent {
            let result = launchctl.run(["bootout", service])
            if result.exitCode != 0 {
                return refuseUnregister(["잡을 내리지 못함 (exit \(result.exitCode))"] + Self.stderrLine(result))
            }
        }

        if plistPresent && unlink(plistURL.path) != 0 {
            let captured = errno
            if captured != ENOENT {
                return refuseUnregister(["plist 를 지우지 못함: \(plistURL.path) (errno \(captured))"])
            }
        }
        if !plistPresent && !jobPresent {
            return PublishAgentReport(exit: .success, out: [Self.nothingInstalled])
        }
        return PublishAgentReport(exit: .success, out: ["해제함: \(service)"])
    }

    private enum UnregisterLogResult {
        case located(PublishAgentLog)
        case refused(PublishAgentReport)
    }

    /// 해제가 잡을 잠금이 놓인 로그. 셸의 `HOME` 이 계정 홈과 다르면 잠금과 plist 의 위치가 모두 갈리므로
    /// 거부한다. 셸의 두 XDG 값은 잠금 위치에 쓰이지 않아 보지 않는다.
    private func unregisterLog() -> UnregisterLogResult {
        func refused(_ reasons: [String]) -> UnregisterLogResult { .refused(refuseUnregister(reasons)) }
        let stateHome: String?
        switch launchdStateHome() {
        case .failed(let reason): return refused(["launchd 사용자 문맥의 XDG_STATE_HOME 을 읽지 못함: \(reason)"])
        case .value(let raw): stateHome = Self.normalized(Self.trimmingTrailingNewlines(raw))
        }
        let environment: UsageEnvironment
        do {
            environment = try UsageEnvironment.resolve(home: home, xdgConfigHome: nil, xdgStateHome: stateHome)
        } catch {
            return refused(["HOME 이나 launchd 의 XDG_STATE_HOME 이 해석되지 않음: \(error)"])
        }
        let homePrescription = "HOME 을 계정 홈으로 둔 셸(새 로그인 셸 등)에서 다시 해제한다."
        switch accountHome() {
        case .failed(let reason):
            return refused(["계정 홈을 조회하지 못함: \(reason)",
                            "셸의 HOME: \(environment.inventory.home)", homePrescription])
        case .value(let accountHome) where accountHome != environment.inventory.home:
            return refused(["셸의 HOME 이 계정 홈과 다름",
                            "셸의 HOME: \(environment.inventory.home)", "계정 홈: \(accountHome)",
                            homePrescription])
        case .value:
            return .located(PublishAgentLog(environment: environment))
        }
    }

    private func refuseUnregister(_ reasons: [String]) -> PublishAgentReport {
        PublishAgentReport(exit: .refused, err: ["해제하지 못함"] + reasons)
    }

    // MARK: status

    package func status() -> PublishAgentReport {
        let configuration = configuration()
        let jobLoaded = configuration.jobLoaded
        let spec = configuration.spec
        let environment = configuration.environment

        var out: [String] = []
        switch configuration.plist {
        case .absent: out.append("plist: 없음 (\(plistURL.path))")
        case .unparseable: out.append("plist: 해석 불가 (\(plistURL.path))")
        case .foreign: out.append("plist: 우리 것이 아님 (\(plistURL.path))")
        case .ours: out.append("plist: \(plistURL.path)")
        }
        out.append("잡: " + (jobLoaded ? "올라와 있음" : "없음"))
        if let spec {
            out.append("고정 경로: \(spec.programPath)")
            out.append("StartInterval: \(spec.interval)")
            out.append("환경 HOME: \(spec.home)")
            out.append("환경 XDG_CONFIG_HOME: \(spec.xdgConfigHome ?? "없음")")
            out.append("환경 XDG_STATE_HOME: \(spec.xdgStateHome ?? "없음")")
            out.append("토큰: \(spec.token)")
        }

        var drift = configuration.drift
        if let environment {
            let log = PublishAgentLog(environment: environment)
            out.append("마지막 실행 줄: " + Self.describe(log.lastRunnerLine()))
            if let spec {
                out.append("이 plist 토큰의 마지막 실행 줄: " + Self.describe(log.lastRunnerLine(token: spec.token)))
                let failures = UsageEnvelopeCheck.check(file: environment.usageFile, expectedInterval: interval,
                                                        ownerUid: uid, now: Self.seconds(clock()), mode: .status)
                for failure in failures {
                    drift.append((failure.isStale ? "파일 낡음: " : "봉투 틀림: ") + failure.message)
                }
            }
        }

        if spec == nil && !jobLoaded {
            return PublishAgentReport(exit: .refused, out: out, err: ["설치 안 됨"])
        }
        if spec == nil || !jobLoaded {
            return PublishAgentReport(exit: .refused, out: out,
                                      err: ["반쯤 설치됨: plist 와 잡 중 하나만 있음"] + drift)
        }
        if !drift.isEmpty {
            return PublishAgentReport(exit: .drifted, out: out, err: drift)
        }
        return PublishAgentReport(exit: .success, out: out + ["정상"])
    }

    /// 에이전트 구성의 판독. 봉투는 보지 않는다 — `status()` 가 이 위에 봉투 검사를 더한다.
    private struct Configuration {
        let plist: PlistState
        /// 서비스 `print` 의 결과. -1 은 launchctl 이 답하지 않은 것이다.
        let servicePrint: LaunchctlResult
        let spec: PublishAgentSpec?
        /// 잡이 실제로 쓰는 상태 루트. plist 를 읽지 못할 때만 셸 값으로 정한다.
        let environment: UsageEnvironment?
        /// plist 가 우리 것일 때의 구성 어긋남.
        let drift: [String]

        var jobLoaded: Bool { servicePrint.exitCode == 0 }

        /// plist 와 잡이 둘 다 있고 구성 어긋남이 없다.
        var isCurrent: Bool { spec != nil && jobLoaded && drift.isEmpty }
    }

    private func configuration() -> Configuration {
        let plist = readPlist()
        let servicePrint = launchctl.run(["print", service])
        let spec: PublishAgentSpec?
        if case .ours(let found) = plist { spec = found } else { spec = nil }

        let environment: UsageEnvironment?
        if let spec {
            environment = try? UsageEnvironment.resolve(home: spec.home, xdgConfigHome: spec.xdgConfigHome,
                                                        xdgStateHome: spec.xdgStateHome)
        } else {
            environment = try? UsageEnvironment.resolve(home: home, xdgConfigHome: xdgConfigHome,
                                                        xdgStateHome: xdgStateHome)
        }

        var drift: [String] = []
        if let spec {
            drift += programDrift(spec.programPath)
            if spec.interval != interval {
                drift.append("StartInterval 어긋남 (\(spec.interval), 기대 \(interval))")
            }
            if environment == nil {
                drift.append("plist 의 HOME·XDG 값이 해석되지 않음")
            }
            drift += launchdDrift(spec)
            if let environment {
                let directory = PublishAgentLog(environment: environment).directory
                var info = stat()
                let directoryExists = stat(directory.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
                if !directoryExists {
                    drift.append("로그 디렉터리 없음: \(directory.path)")
                }
            }
        }
        return Configuration(plist: plist, servicePrint: servicePrint, spec: spec, environment: environment,
                             drift: drift)
    }

    private func programDrift(_ pinned: String) -> [String] {
        var info = stat()
        guard stat(pinned, &info) == 0 else { return ["고정 경로 없음: \(pinned)"] }
        var found: [String] = []
        if !isExecutable(pinned) { found.append("실행 불가: \(pinned)") }
        if executablePath != pinned {
            found.append("호출한 실행 파일과 다름 (고정 \(pinned), 호출 \(executablePath ?? "구하지 못함"))")
        }
        return found
    }

    private func launchdDrift(_ spec: PublishAgentSpec) -> [String] {
        var found: [String] = []
        switch launchdStateHome() {
        case .failed(let reason):
            found.append("앱이 보는 상태 루트를 확인하지 못함: \(reason)")
        case .value(let raw):
            let launchdValue = Self.normalized(Self.trimmingTrailingNewlines(raw))
            if launchdValue != spec.xdgStateHome {
                found.append("앱이 보는 상태 루트와 다름 (plist \(spec.xdgStateHome ?? "없음"), "
                             + "launchd \(launchdValue ?? "없음"))")
            }
        }
        switch accountHome() {
        case .failed(let reason):
            found.append("앱이 보는 홈을 확인하지 못함: \(reason)")
        case .value(let accountHome) where accountHome != spec.home:
            found.append("앱이 보는 홈과 다름 (plist \(spec.home), 계정 \(accountHome))")
        case .value:
            break
        }
        return found
    }

    // MARK: 공통

    private enum PlistState {
        case absent
        case unparseable
        case foreign
        case ours(PublishAgentSpec)
    }

    /// 있는데 읽지 못하면 해석 불가로 본다.
    private func readPlist() -> PlistState {
        let data: Data?
        do {
            data = try StoreIO.readData(at: plistURL)
        } catch {
            return .unparseable
        }
        guard let data else { return .absent }
        switch PublishAgentSpec.parse(data) {
        case .ours(let spec): return .ours(spec)
        case .foreign: return .foreign
        case .unparseable: return .unparseable
        }
    }

    package static func registerLockPath(_ log: PublishAgentLog) -> URL {
        log.directory.appendingPathComponent(registerLockFileName)
    }

    /// 등록이나 해제 하나를 다른 프로세스의 등록·해제와 줄 세우는 `flock`. 열린 파일 기술 하나를 쥔 채
    /// 등록이나 해제를 이어 가고, 끝나면 풀고 닫는다 — 같은 프로세스가 새로 열어 다시 잡으면 자기 자신과
    /// 막힌다. 무바운드 대기는 두지 않는다. 경합은 `EWOULDBLOCK` 이므로 상한 소진은 `.busy` 이고, 그 밖의
    /// errno 는 실패다.
    private struct RegisterLock {
        enum Acquisition {
            case acquired(RegisterLock)
            case busy
            case failed(String)
        }

        let fd: Int32

        static func acquire(path: URL, budget: Duration, pollInterval: Duration,
                            sleep: (Duration) -> Void) -> Acquisition {
            let fd = open(path.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            if fd < 0 { return .failed("등록 잠금을 열지 못함: \(path.path) (errno \(errno))") }
            var waited: Duration = .zero
            while true {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 { return .acquired(RegisterLock(fd: fd)) }
                let captured = errno
                if captured == EINTR { continue }
                guard captured == EWOULDBLOCK || captured == EAGAIN else {
                    close(fd)
                    return .failed("등록 잠금을 얻지 못함: \(path.path) (errno \(captured))")
                }
                if waited >= budget {
                    close(fd)
                    return .busy
                }
                sleep(pollInterval)
                waited += pollInterval
            }
        }

        func release() {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
    }

    package static func isEphemeral(_ path: String) -> Bool {
        if ephemeralRoots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return true }
        return path.split(separator: "/").contains(".build")
    }

    private static func seconds(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970.rounded(.down))
    }

    /// 빈 값과 없음을 같은 것으로 본다.
    private static func normalized(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static func trimmingTrailingNewlines(_ value: String) -> String {
        var trimmed = Substring(value)
        while trimmed.hasSuffix("\n") { trimmed = trimmed.dropLast() }
        return String(trimmed)
    }

    private static func stderrLine(_ result: LaunchctlResult) -> [String] {
        result.firstStderrLine.map { ["launchctl: \($0)"] } ?? []
    }

    private static func describe(_ found: PublishAgentLog.Found?) -> String {
        guard let found else { return "없음" }
        return "\(found.text) (\(found.file.lastPathComponent))"
    }
}
