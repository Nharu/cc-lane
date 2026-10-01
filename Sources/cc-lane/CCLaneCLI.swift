import CCLaneKit
import Foundation

/// 조립 지점. 프로세스 환경을 읽는 곳은 여기뿐이고, 읽는 것은 이름으로 지정한 세 변수뿐이다 —
/// 엔진은 이 값을 주입받아 계산만 한다.
@main
struct CCLaneCLI {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let code: ExitCode
        switch arguments.first {
        case nil:
            Console.err(AccountCommands.usage)
            code = .usage
        case "--version":
            Console.out("cc-lane \(CCLaneKit.version)")
            code = .success
        case "help", "-h", "--help":
            Console.out(AccountCommands.usage)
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
        default:
            Console.err("cc-lane: 모르는 명령: \(arguments[0])")
            Console.err(AccountCommands.usage)
            code = .usage
        }
        exit(code.rawValue)
    }
}
