import Foundation

/// `publish-agent` 동사의 종료 코드. CLI 의 기존 어휘와 LF 의 트래커 결함 4 를 그대로 쓴다.
package enum PublishAgentExit: Int32, Equatable, Sendable {
    case success = 0
    case refused = 1
    case drifted = 3
    case trackerDefect = 4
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

/// 주기 발행 LaunchAgent 의 `register`·`unregister`·`status` 순서.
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

    /// 실제 경로끼리 비교한다 — `/tmp` 는 `/private/tmp` 로 풀린다. 사용자별 임시 디렉터리는
    /// `/private/var/folders` 아래로 풀리므로 따로 두지 않는다.
    private static let ephemeralRoots = ["/tmp", "/private/tmp", "/private/var/folders"]
    /// 앱 설치 전의 적용 절차. 레포 루트에서 사람이 실행한다.
    package static let applyCommand = "swift build -c release && install -d \"$HOME/.local/libexec/cc-lane\" "
        + "&& install -m 755 .build/release/cc-lane \"$HOME/.local/libexec/cc-lane/cc-lane\" "
        + "&& \"$HOME/.local/libexec/cc-lane/cc-lane\" publish-agent register"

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

    /// `executablePath` 는 호출자가 실제 경로까지 푼 값이고, 구하지 못했으면 nil 이다.
    package init(launchAgentsDirectory: URL, uid: uid_t, executablePath: String?,
                 isExecutable: @escaping (String) -> Bool = { access($0, X_OK) == 0 },
                 home: String?, xdgConfigHome: String?, xdgStateHome: String?, interval: Int64,
                 clock: @escaping () -> Date, sleep: @escaping (Duration) -> Void,
                 launchctl: any LaunchctlSpawning,
                 launchdStateHome: @escaping () -> LookupResult, stateHomePrescription: String,
                 accountHome: @escaping () -> LookupResult,
                 token: @escaping PublishAgentToken.Generator = PublishAgentToken.system,
                 waitBudget: Duration = .seconds(20), pollInterval: Duration = .milliseconds(500)) {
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
    }

    package var plistURL: URL { launchAgentsDirectory.appendingPathComponent(PublishAgentSpec.plistFileName) }
    private var domain: String { "gui/\(uid)" }
    private var service: String { "\(domain)/\(PublishAgentSpec.label)" }

    // MARK: register

    package func register() -> PublishAgentReport {
        // 1. 시작 시각과 이 등록의 토큰.
        let started = Self.seconds(clock())
        let registrationToken = token()

        // 2. 사전 거부. launchctl 을 부르는 두 검사가 마지막이다.
        guard let programPath = executablePath else {
            return refuse(["실행 파일의 실제 경로를 구하지 못함"])
        }
        guard isExecutable(programPath) else {
            return refuse(["실행할 수 없음: \(programPath)"])
        }
        if Self.isEphemeral(programPath) {
            return refuse([
                "프로그램 경로가 임시 루트 아래이거나 .build 성분을 가짐: \(programPath)",
                "이 경로를 잡에 고정하면 make clean 이나 다시 빌드할 때 잡이 죽는다.",
                "레포 루트에서 다음 한 줄로 고정 사본을 만들고 등록한다:",
                Self.applyCommand,
            ])
        }
        switch readPlist() {
        case .absent, .ours: break
        case .unparseable: return refuse(["기존 plist 를 해석하지 못함: \(plistURL.path)"])
        case .foreign: return refuse(["기존 plist 의 Label 이 우리 것이 아님: \(plistURL.path)"])
        }
        let environment: UsageEnvironment
        do {
            environment = try UsageEnvironment.resolve(home: home, xdgConfigHome: xdgConfigHome,
                                                       xdgStateHome: xdgStateHome)
        } catch {
            return refuse(["HOME·XDG_CONFIG_HOME·XDG_STATE_HOME 이 해석되지 않음: \(error)"])
        }
        let homePrescription = "HOME 을 계정 홈으로 둔 셸(새 로그인 셸 등)에서 다시 등록한다."
        switch accountHome() {
        case .failed(let reason):
            return refuse(["계정 홈을 조회하지 못함: \(reason)",
                           "셸의 HOME: \(environment.inventory.home)", homePrescription])
        case .value(let accountHome) where accountHome != environment.inventory.home:
            return refuse(["셸의 HOME 이 계정 홈과 다름",
                           "셸의 HOME: \(environment.inventory.home)", "계정 홈: \(accountHome)",
                           homePrescription])
        case .value:
            break
        }
        let domainResult = launchctl.run(["print", domain])
        if domainResult.exitCode != 0 {
            return refuse(["launchctl print \(domain) 가 0 이 아님 (exit \(domainResult.exitCode)): gui 도메인이 없음"])
        }
        let shellStateHome = Self.normalized(xdgStateHome)
        switch launchdStateHome() {
        case .failed(let reason):
            return refuse(["launchd 사용자 문맥의 XDG_STATE_HOME 을 읽지 못함: \(reason)",
                           "셸: \(shellStateHome ?? "없음")", stateHomePrescription])
        case .value(let raw):
            let launchdValue = Self.normalized(Self.trimmingTrailingNewlines(raw))
            if launchdValue != shellStateHome {
                return refuse(["셸의 XDG_STATE_HOME 이 launchd 사용자 문맥의 값과 다름",
                               "셸: \(shellStateHome ?? "없음")", "launchd: \(launchdValue ?? "없음")",
                               stateHomePrescription])
            }
        }

        // 3. 로그 디렉터리.
        let log = PublishAgentLog(environment: environment)
        let directoryResult = log.ensureDirectory()
        if directoryResult != 0 {
            return refuse(["로그 디렉터리를 만들지 못함: \(log.directory.path) (errno \(directoryResult))"])
        }

        // 4. 올라와 있는 잡을 내린다. `print` 는 종료 상태만 본다.
        var bootedOut = false
        if launchctl.run(["print", service]).exitCode == 0 {
            let result = launchctl.run(["bootout", service])
            if result.exitCode != 0 {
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
        let bootstrap = launchctl.run(["bootstrap", domain, plistURL.path])
        if bootstrap.exitCode != 0 {
            _ = unlink(plistURL.path)
            return PublishAgentReport(exit: .refused, out: header,
                                      err: [Self.notRegistered, "launchctl bootstrap 실패 (exit \(bootstrap.exitCode))"]
                                        + Self.stderrLine(bootstrap))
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
        if failures.isEmpty && exitCode == PublishAgentExit.trackerDefect.rawValue {
            return PublishAgentReport(exit: .trackerDefect, out: out + ["결과: 등록됨, 트래커 결함 (exit=4)"])
        }
        var reasons = failures
        if exitCode != 0 && exitCode != PublishAgentExit.trackerDefect.rawValue {
            reasons.insert("잡의 실행이 exit=\(exitCode) 로 끝남", at: 0)
        }
        return PublishAgentReport(exit: .refused, out: out + ["결과: 등록됐으나 확인 실패"],
                                  err: [Self.retained] + reasons)
    }

    private func refuse(_ reasons: [String]) -> PublishAgentReport {
        PublishAgentReport(exit: .refused, err: [Self.unchanged] + reasons)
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

    package func unregister() -> PublishAgentReport {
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

        var jobPresent = false
        if launchctl.run(["print", service]).exitCode == 0 {
            jobPresent = true
            let result = launchctl.run(["bootout", service])
            if result.exitCode != 0 {
                return PublishAgentReport(exit: .refused,
                                          err: ["해제하지 못함", "잡을 내리지 못함 (exit \(result.exitCode))"]
                                            + Self.stderrLine(result))
            }
        }

        if plistPresent && unlink(plistURL.path) != 0 {
            let captured = errno
            if captured != ENOENT {
                return PublishAgentReport(exit: .refused,
                                          err: ["해제하지 못함", "plist 를 지우지 못함: \(plistURL.path) (errno \(captured))"])
            }
        }
        if !plistPresent && !jobPresent {
            return PublishAgentReport(exit: .success, out: [Self.nothingInstalled])
        }
        return PublishAgentReport(exit: .success, out: ["해제함: \(service)"])
    }

    // MARK: status

    package func status() -> PublishAgentReport {
        let plist = readPlist()
        let jobLoaded = launchctl.run(["print", service]).exitCode == 0

        var out: [String] = []
        var drift: [String] = []
        let spec: PublishAgentSpec?
        switch plist {
        case .absent: out.append("plist: 없음 (\(plistURL.path))"); spec = nil
        case .unparseable: out.append("plist: 해석 불가 (\(plistURL.path))"); spec = nil
        case .foreign: out.append("plist: 우리 것이 아님 (\(plistURL.path))"); spec = nil
        case .ours(let found): out.append("plist: \(plistURL.path)"); spec = found
        }
        out.append("잡: " + (jobLoaded ? "올라와 있음" : "없음"))

        // 상태 루트는 잡이 실제로 쓰는 루트다. plist 를 읽지 못할 때만 셸 값으로 정한다.
        let environment: UsageEnvironment?
        if let spec {
            environment = try? UsageEnvironment.resolve(home: spec.home, xdgConfigHome: spec.xdgConfigHome,
                                                        xdgStateHome: spec.xdgStateHome)
        } else {
            environment = try? UsageEnvironment.resolve(home: home, xdgConfigHome: xdgConfigHome,
                                                        xdgStateHome: xdgStateHome)
        }

        if let spec {
            out.append("고정 경로: \(spec.programPath)")
            out.append("StartInterval: \(spec.interval)")
            out.append("환경 HOME: \(spec.home)")
            out.append("환경 XDG_CONFIG_HOME: \(spec.xdgConfigHome ?? "없음")")
            out.append("환경 XDG_STATE_HOME: \(spec.xdgStateHome ?? "없음")")
            out.append("토큰: \(spec.token)")
            drift += programDrift(spec.programPath)
            if spec.interval != interval {
                drift.append("StartInterval 어긋남 (\(spec.interval), 기대 \(interval))")
            }
            if environment == nil {
                drift.append("plist 의 HOME·XDG 값이 해석되지 않음")
            }
            drift += launchdDrift(spec)
        }

        if let environment {
            let log = PublishAgentLog(environment: environment)
            var info = stat()
            let directoryExists = stat(log.directory.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
            if spec != nil && !directoryExists {
                drift.append("로그 디렉터리 없음: \(log.directory.path)")
            }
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
