import CCLaneKit
import Foundation

/// `CCLaneCLI` 가 이름으로 읽어 넘긴 네 값. 이 동사들은 프로세스 환경을 직접 읽지 않는다.
struct PublishAgentInputs {
    let home: String?
    let xdgConfigHome: String?
    let xdgStateHome: String?
    /// 등록 토큰. 형식이 아니면 실행 줄에 `-` 로 찍힌다.
    let token: String?
}

/// `cc-lane publish-agent …` 의 분해와 합성 루트.
///
/// 판단은 모두 Kit 의 `PublishAgentRegistrar`·`PublishAgentLog` 가 한다. 여기서는 Kit 이 엔진 가드 때문에
/// 스스로 구하지 못하는 것 — uid, 자기 실행 파일의 실제 경로, 계정 홈, launchd 사용자 문맥의
/// `XDG_STATE_HOME` — 을 구해 주입하고, 보고를 콘솔에 쓴다.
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
        남긴다. status 는 등록 상태와 어긋남을 읽기만 한다. run 은 launchd 가 \(PublishSchedule.intervalSeconds)초마다 부르는 동사이며,
        usage publish 와 같은 발행을 하고 로그에 그 줄과 실행 줄을 남긴다.
        .build 나 임시 디렉터리 아래의 실행 파일로는 등록하지 않는다. 앱 설치 전에는 레포 루트에서:
          \(PublishAgentRegistrar.applyCommand)

        종료 코드: 0 성공 · 1 거부/설치 안 됨/반쯤 설치됨 · 2 사용법 오류 · 3 status 에서 어긋남
                   · 4 register 에서 트래커 판독 결함 · run 은 usage publish 의 종료 코드를 그대로 낸다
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

    /// 로그를 준비해 표준 출력·오류를 그리로 돌리고, `usage publish` 와 같은 발행을 한 뒤 실행 줄을 쓴다.
    /// 로그 준비가 실패해도 발행은 계속한다 — 판독기의 판정을 정하는 것은 신선도다.
    private static func publishRun(_ inputs: PublishAgentInputs) -> ExitCode {
        do throws(UsageEnvironmentError) {
            let environment = try UsageEnvironment.resolve(
                home: inputs.home, xdgConfigHome: inputs.xdgConfigHome, xdgStateHome: inputs.xdgStateHome)
            switch PublishAgentLog(environment: environment).prepare() {
            case .opened(let fd):
                _ = dup2(fd, STDOUT_FILENO)
                _ = dup2(fd, STDERR_FILENO)
                if fd > STDERR_FILENO { close(fd) }
            case .failed(let stage, let code):
                Console.err("cc-lane: publish-agent run: 로그 준비 실패 stage=\(stage.rawValue) errno=\(code)")
            }
        } catch {
            Console.err("cc-lane: publish-agent run: 로그 준비 실패 stage=resolve — \(UsageCommands.render(error))")
        }

        let code = UsageCommands.publish(trackerPlist: nil) { trackerPlist throws(UsageEnvironmentError) in
            try UsageEnvironment.resolve(home: inputs.home, xdgConfigHome: inputs.xdgConfigHome,
                                         xdgStateHome: inputs.xdgStateHome, trackerPlist: trackerPlist)
        }
        Console.out(PublishAgentLog.format(at: Date(), exit: code.rawValue, token: inputs.token))
        return code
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
    private static func executablePath() -> String? {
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
