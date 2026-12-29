import CCLaneKit
import Foundation

/// `CCLaneCLI` 가 이름으로 읽어 넘긴 다섯 값과 기동 전 검사의 결과. 이 동사들은 프로세스 환경을 직접
/// 읽지 않는다.
struct PublishAgentInputs {
    let home: String?
    let xdgConfigHome: String?
    let xdgStateHome: String?
    /// 등록 토큰. 형식이 아니면 실행 줄에 `-` 로 찍힌다.
    let token: String?
    /// 사용자 환경값. `run` 의 판정기 조립이 계정 이름으로 먼저 쓴다.
    let user: String?
    /// `run` 의 기동 전 검사 결과. 다른 동사는 쓰지 않는다.
    let o7: LoginFeed.O7
}

/// `cc-lane publish-agent …` 의 분해와 합성 루트.
///
/// 판단은 모두 Kit 의 `PublishAgentRegistrar`·`PublishAgentLog`·`LoginFeed` 가 한다. 여기서는 Kit 이 엔진
/// 가드 때문에 스스로 구하지 못하는 것 — uid, 자기 실행 파일의 실제 경로, 계정 홈, launchd 사용자 문맥의
/// `XDG_STATE_HOME` — 을 구해 주입하고, 보고를 콘솔에 쓴다. `run` 은 상주 발행 루프를 띄우고 그 수명이
/// 끝날 때까지 기다린다. 판정기 조립은 `LoginJudgeAssembly` 가 넘기는 클로저로만 들어온다.
enum PublishAgentCommands {
    static let usage = """
        사용법:
          cc-lane publish-agent register
          cc-lane publish-agent unregister
          cc-lane publish-agent status
          cc-lane publish-agent run

        register 는 이 실행 파일의 실제 경로를 고정한 LaunchAgent(\(PublishAgentSpec.label))를 사용자 launchd 에
        올리고, 그 잡의 첫 실행이 남긴 줄과 usage.json 의 봉투를 확인한다. 다시 실행하면 올라와 있는 잡을
        내리고 새 plist 로 다시 올린다. unregister 는 잡을 내리고 plist 를 지운다 — usage.json 과 로그는
        남긴다. 다른 등록이나 해제가 진행 중이면 최대 30초 기다리고, 끝나지 않으면 아무것도 바꾸지 않고
        거부한다. status 는 등록 상태와 어긋남을 읽기만 한다. run 은 launchd 가 띄우는 상주 동사이며,
        한 시간 남짓 머물며 \(PublishSchedule.intervalSeconds)초마다 usage publish 와 같은 판정 모드 발행을 하고, 틱마다 그 틱 발행의
        종료 코드를 실행 줄에 남긴다. 수명이 끝나면 launchd 의 다음 발화가 새 수명을 띄운다.
        .build 나 임시 디렉터리 아래의 실행 파일로는 등록하지 않는다. 앱 설치 전에는 레포 루트에서:
          \(PublishAgentRegistrar.applyCommand)

        종료 코드: 0 성공 · 1 거부/설치 안 됨/반쯤 설치됨 · 2 사용법 오류 · 3 status 에서 어긋남
                   · 4 register 에서 트래커 판독 결함 · run 은 계획된 수명 종료에 0, 수명 잠금 실패와 감시견
                     종료에 1 로 끝난다
        """

    private enum Verb: String {
        case register, unregister, status, run
    }

    static func run(_ arguments: [String], inputs: PublishAgentInputs) -> ExitCode {
        guard let first = arguments.first else {
            Console.err(usage)
            return .usage
        }
        guard let verb = Verb(rawValue: first) else {
            Console.err("cc-lane: 모르는 하위 명령: publish-agent \(first)")
            Console.err(usage)
            return .usage
        }
        guard arguments.count == 1 else {
            Console.err("cc-lane: 인자를 받지 않는다: \(arguments.dropFirst().joined(separator: " "))")
            Console.err(usage)
            return .usage
        }
        if verb == .run { return publishRun(inputs) }

        guard let launchAgents = launchAgentsDirectory(home: inputs.home) else {
            Console.err("cc-lane: 환경 오류: HOME 이 절대 경로가 아니고 계정 홈도 조회하지 못해 LaunchAgents 를 찾을 수 없다")
            return .refused
        }
        let registrar = PublishAgentRegistrar(
            launchAgentsDirectory: launchAgents, uid: getuid(), executablePath: executablePath(),
            home: inputs.home, xdgConfigHome: inputs.xdgConfigHome, xdgStateHome: inputs.xdgStateHome,
            interval: PublishSchedule.intervalSeconds,
            clock: { Date() }, sleep: pause,
            launchctl: LaunchctlRunner(),
            launchdStateHome: launchdStateHome, stateHomePrescription: stateHomePrescription,
            accountHome: accountHome)
        let report: PublishAgentReport
        switch verb {
        case .register: report = registrar.register()
        case .unregister: report = registrar.unregister()
        case .status: report = registrar.status()
        case .run: return publishRun(inputs)
        }
        for line in report.out { Console.out(line) }
        for line in report.err { Console.err(line) }
        return ExitCode(rawValue: report.exit.rawValue) ?? .refused
    }

    // MARK: run

    /// 로그를 준비해 표준 출력·오류를 그리로 돌리고, 상주 발행 루프를 띄워 수명이 끝날 때까지 기다린다.
    /// 로그 준비가 실패해도 발행은 계속한다 — 판독기의 판정을 정하는 것은 신선도다.
    ///
    /// 환경을 해석하지 못하면 루프를 띄우지 않고, 지금까지처럼 한 번 발행을 시도해 그 거부 줄과 실행 줄을
    /// 남기고 그 종료 코드로 끝난다. 판정기는 루프의 조립 큐가 이 파일 밖의 조립 클로저로 얻는다.
    private static func publishRun(_ inputs: PublishAgentInputs) -> ExitCode {
        let home = inputs.home, xdgConfigHome = inputs.xdgConfigHome, xdgStateHome = inputs.xdgStateHome
        let token = inputs.token
        let resolve = { @Sendable () throws(UsageEnvironmentError) -> UsageEnvironment in
            try UsageEnvironment.resolve(home: home, xdgConfigHome: xdgConfigHome, xdgStateHome: xdgStateHome)
        }

        let environment: UsageEnvironment
        do throws(UsageEnvironmentError) {
            environment = try resolve()
        } catch {
            Console.err("cc-lane: publish-agent run: 로그 준비 실패 stage=resolve — \(UsageCommands.render(error))")
            let code = UsageCommands.publish(login: { _, _ in .judged([]) }, environment: resolve)
            Console.out(PublishAgentLog.format(at: Date(), exit: code.rawValue, token: token))
            return code
        }
        switch PublishAgentLog(environment: environment).prepare() {
        case .opened(let fd):
            _ = dup2(fd, STDOUT_FILENO)
            _ = dup2(fd, STDERR_FILENO)
            if fd > STDERR_FILENO { close(fd) }
        case .failed(let stage, let code):
            Console.err("cc-lane: publish-agent run: 로그 준비 실패 stage=\(stage.rawValue) errno=\(code)")
        }

        // 0 이 아닌 종료(수명 잠금 실패·감시견)는 막힌 상태 큐를 기다리지 않고 곧바로 끝낸다. 그래서 세마포어로
        // 돌아오는 것은 계획된 수명 종료 0 뿐이다.
        let finished = DispatchSemaphore(value: 0)
        // profile 원격 확인 허용은 발행기와 같은 계정 홈의 정책 설정 파일에서 읽는다.
        let configFile = FeatureSwitch.policyConfigFile(
            accountHome: URL(fileURLWithPath: environment.inventory.home, isDirectory: true))
        let lifetime = LoginFeed.start(
            environment: environment,
            assemble: LoginJudgeAssembly.closure(home: home, environmentUser: inputs.user, configFile: configFile,
                                                 environment: environment),
            o7: inputs.o7,
            userEnvironmentSet: inputs.user != nil,
            publish: { source in
                UsageCommands.publish(login: { _, _ in source }, environment: resolve).rawValue
            },
            runLine: { code in Console.out(PublishAgentLog.format(at: Date(), exit: code, token: token)) },
            log: { line in Console.out(line) },
            exit: { code in
                if code != 0 { _exit(code) }
                finished.signal()
            })
        guard let lifetime else { return .refused }
        withExtendedLifetime(lifetime) { finished.wait() }
        return .success
    }

    // MARK: 주입

    /// `HOME` 이 비어 있지 않은 절대 경로면 그 아래, 아니면 계정 홈 아래. `register` 의 사전 거부는
    /// 그 뒤 Registrar 가 그대로 한다.
    private static func launchAgentsDirectory(home: String?) -> URL? {
        let base: String
        if let home, home.hasPrefix("/") {
            base = home
        } else if case .value(let account) = accountHome() {
            base = account
        } else {
            return nil
        }
        return URL(fileURLWithPath: base, isDirectory: true)
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    }

    /// 자기 실행 파일의 실제 경로. 심볼릭 링크로 실행돼도 실제 파일에 닿는다. 구하지 못하면 nil.
    /// `CCLaneCLI` 의 기동 전 재실행도 이 경로로 자신을 다시 띄운다.
    static func executablePath() -> String? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        guard let resolved = realpath(buffer, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// 계정 데이터베이스의 홈. 항목이 없거나 호출이 실패하거나 비었으면 실패.
    private static func accountHome() -> PublishAgentRegistrar.LookupResult {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var capacity = max(Int(sysconf(Int32(_SC_GETPW_R_SIZE_MAX))), 1024)
        while true {
            var buffer = [CChar](repeating: 0, count: capacity)
            let code = getpwuid_r(getuid(), &entry, &buffer, buffer.count, &result)
            if code == ERANGE && capacity < 1 << 20 {
                capacity *= 2
                continue
            }
            if code != 0 { return .failed("계정 항목 조회 실패 (errno \(code))") }
            guard result != nil else { return .failed("uid \(getuid()) 의 계정 항목이 없음") }
            guard let directory = entry.pw_dir else { return .failed("계정 홈이 비었음") }
            let home = String(cString: directory)
            return home.isEmpty ? .failed("계정 홈이 비었음") : .value(home)
        }
    }

    /// launchd 가 이 사용자 문맥에서 앞으로 띄울 프로세스에 줄 `XDG_STATE_HOME`. 메뉴바 앱이 상태 루트를
    /// 정하는 값이다. 표준 출력 원문을 돌려주고, 끝 줄바꿈은 Registrar 가 뗀다.
    private static func launchdStateHome() -> PublishAgentRegistrar.LookupResult {
        let result = LaunchctlRunner().run(["getenv", "XDG_STATE_HOME"])
        guard result.exitCode == 0 else {
            return .failed("launchctl getenv XDG_STATE_HOME exit \(result.exitCode)"
                           + (result.firstStderrLine.map { ": \($0)" } ?? ""))
        }
        return .value(String(decoding: result.stdout, as: UTF8.self))
    }

    private static let stateHomePrescription =
        "셸에서 XDG_STATE_HOME 을 지우거나, launchctl setenv XDG_STATE_HOME <값> 또는 launchctl unsetenv "
        + "XDG_STATE_HOME 으로 launchd 쪽 값을 셸과 같게 맞춘 뒤 다시 등록한다. launchd 쪽 값을 바꾸면 이미 떠 있는 "
        + "메뉴바 앱은 시작할 때의 환경을 그대로 가지므로, 앱을 다시 띄우거나 다시 로그인해야 새 값을 본다."

    private static func pause(_ duration: Duration) {
        let components = duration.components
        Thread.sleep(forTimeInterval: Double(components.seconds) + Double(components.attoseconds) / 1e18)
    }
}
