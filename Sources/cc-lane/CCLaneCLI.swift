import CCLaneKit
import Foundation

/// 조립 지점. 프로세스 환경을 읽는 곳은 여기뿐이고, 읽는 것은 이름으로 지정한 여섯 변수뿐이다 —
/// 엔진은 이 값을 주입받아 계산만 한다. 넷째인 등록 토큰과 다섯째인 `USER` 는 `publish-agent` 분기에서만
/// 읽는다. 여섯째인 `CFNETWORK_DIAGNOSTICS` 는 `publish-agent run` 의 첫 행위가 있는지만 보고 지운 뒤
/// 자신을 다시 실행한다 — 그 값은 쓰지 않는다.
@main
struct CCLaneCLI {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let code: ExitCode
        switch arguments.first {
        case nil:
            Console.err(AccountCommands.usage)
            Console.err(FeatureCommands.usage)
            Console.err(BorrowCommands.usage)
            Console.err(ResetPassCommands.usage)
            Console.err(PhaseCommands.usage)
            Console.err(LendingCommands.usage)
            Console.err(LeaseCommands.usage)
            Console.err(PublishAgentCommands.usage)
            code = .usage
        case "--version":
            Console.out("cc-lane \(CCLaneKit.version)")
            code = .success
        case "help", "-h", "--help":
            Console.out(AccountCommands.usage)
            Console.out(FeatureCommands.usage)
            Console.out(BorrowCommands.usage)
            Console.out(ResetPassCommands.usage)
            Console.out(PhaseCommands.usage)
            Console.out(LendingCommands.usage)
            Console.out(LeaseCommands.usage)
            Console.out(PublishAgentCommands.usage)
            code = .success
        case "account":
            code = AccountCommands.run(Array(arguments.dropFirst())) { () throws(InventoryEnvironmentError) in
                let environment = ProcessInfo.processInfo.environment
                return AccountLifecycle(environment: try InventoryEnvironment.resolve(
                    home: environment["HOME"],
                    xdgConfigHome: environment["XDG_CONFIG_HOME"],
                    xdgStateHome: environment["XDG_STATE_HOME"]))
            }
        case "usage":
            code = UsageCommands.run(Array(arguments.dropFirst())) { trackerPlist throws(UsageEnvironmentError) in
                let environment = ProcessInfo.processInfo.environment
                return try UsageEnvironment.resolve(
                    home: environment["HOME"],
                    xdgConfigHome: environment["XDG_CONFIG_HOME"],
                    xdgStateHome: environment["XDG_STATE_HOME"],
                    trackerPlist: trackerPlist)
            }
        case "reset-pass":
            code = ResetPassCommands.run(Array(arguments.dropFirst())) { () throws(UsageEnvironmentError) in
                let environment = ProcessInfo.processInfo.environment
                return try UsageEnvironment.resolve(
                    home: environment["HOME"],
                    xdgConfigHome: environment["XDG_CONFIG_HOME"],
                    xdgStateHome: environment["XDG_STATE_HOME"])
            }
        case "phase":
            code = PhaseCommands.run(Array(arguments.dropFirst())) { () throws(UsageEnvironmentError) in
                let environment = ProcessInfo.processInfo.environment
                return try UsageEnvironment.resolve(
                    home: environment["HOME"],
                    xdgConfigHome: environment["XDG_CONFIG_HOME"],
                    xdgStateHome: environment["XDG_STATE_HOME"])
            }
        case "feature":
            // 정책 설정 파일은 계정 홈에서만 나오므로 HOME 대조에 쓸 HOME 하나만 읽는다.
            code = FeatureCommands.run(Array(arguments.dropFirst()), home: ProcessInfo.processInfo.environment["HOME"])
        case "borrow":
            let environment = ProcessInfo.processInfo.environment
            code = BorrowCommands.run(Array(arguments.dropFirst()), inputs: BorrowInputs(
                home: environment["HOME"],
                xdgConfigHome: environment["XDG_CONFIG_HOME"],
                xdgStateHome: environment["XDG_STATE_HOME"]))
        case "lending":
            code = LendingCommands.run(Array(arguments.dropFirst())) { () throws(UsageEnvironmentError) in
                let environment = ProcessInfo.processInfo.environment
                return try UsageEnvironment.resolve(
                    home: environment["HOME"],
                    xdgConfigHome: environment["XDG_CONFIG_HOME"],
                    xdgStateHome: environment["XDG_STATE_HOME"])
            }
        case "lease":
            let environment = ProcessInfo.processInfo.environment
            code = LeaseCommands.lease(Array(arguments.dropFirst()), inputs: LeaseInputs(
                home: environment["HOME"],
                xdgConfigHome: environment["XDG_CONFIG_HOME"],
                xdgStateHome: environment["XDG_STATE_HOME"]))
        case "run":
            let environment = ProcessInfo.processInfo.environment
            code = LeaseCommands.run(Array(arguments.dropFirst()), inputs: LeaseInputs(
                home: environment["HOME"],
                xdgConfigHome: environment["XDG_CONFIG_HOME"],
                xdgStateHome: environment["XDG_STATE_HOME"]))
        case "publish-agent":
            let rest = Array(arguments.dropFirst())
            var o7 = LoginFeed.O7.absent
            // 기동 전 검사. CFNetwork 진단 변수가 있으면 지우고, 지워졌는지 확인한 뒤 같은 인자로 자신을 다시
            // 실행한다 — 그 변수를 언제 읽는지 모르므로 새 이미지로 시작한다. 다시 실행된 이미지는 변수가 없어
            // 이 블록을 건너뛴다. 어느 단계든 실패하면 판정기를 조립하지 않는 수명을 연다.
            if rest == ["run"], getenv("CFNETWORK_DIAGNOSTICS") != nil {
                o7 = .fallback
                if unsetenv("CFNETWORK_DIAGNOSTICS") == 0, getenv("CFNETWORK_DIAGNOSTICS") == nil,
                   let path = PublishAgentCommands.executablePath() {
                    _ = execv(path, CommandLine.unsafeArgv)
                }
            }
            let environment = ProcessInfo.processInfo.environment
            code = PublishAgentCommands.run(rest, inputs: PublishAgentInputs(
                home: environment["HOME"],
                xdgConfigHome: environment["XDG_CONFIG_HOME"],
                xdgStateHome: environment["XDG_STATE_HOME"],
                token: environment["CC_LANE_PUBLISH_AGENT_TOKEN"],
                user: environment["USER"],
                o7: o7))
        default:
            Console.err("cc-lane: 모르는 명령: \(arguments[0])")
            Console.err(AccountCommands.usage)
            Console.err(FeatureCommands.usage)
            Console.err(BorrowCommands.usage)
            Console.err(ResetPassCommands.usage)
            Console.err(PhaseCommands.usage)
            Console.err(LendingCommands.usage)
            Console.err(LeaseCommands.usage)
            Console.err(PublishAgentCommands.usage)
            code = .usage
        }
        exit(code.rawValue)
    }
}
