import Foundation

/// 주기 발행 LaunchAgent 의 plist 한 장.
///
/// 렌더링과 다시 읽기를 한 곳에 둔다 — `register` 가 쓰는 키와 `status`·`unregister` 가 읽는 키가
/// 갈라지면 자기가 쓴 plist 를 남의 것으로 보게 된다.
package struct PublishAgentSpec: Equatable, Sendable {
    package static let label = "cc-lane.usage-publisher"
    package static let plistFileName = label + ".plist"
    /// 실행 줄에 토큰을 넘기는 변수 이름. Kit 안에서는 이 파일에만 나온다.
    package static let tokenEnvironmentKey = "CC_LANE_PUBLISH_AGENT_TOKEN"
    /// 8진 077. launchd 가 만드는 로그가 600 이 되게 한다. plist 정수는 10진으로 적는다.
    package static let umask: Int64 = 63
    /// 잡이 부르는 동사. 프로그램 경로 뒤에 붙는다.
    package static let runArguments = ["publish-agent", "run"]

    package let programPath: String
    package let home: String
    package let xdgConfigHome: String?
    package let xdgStateHome: String?
    package let token: String
    package let interval: Int64
    package let logPath: String

    /// 빈 XDG 값은 없는 것으로 맞춘다 — plist 에 넣지 않으므로 다시 읽으면 없는 것으로 돌아온다.
    package init(programPath: String, home: String, xdgConfigHome: String?, xdgStateHome: String?,
                 token: String, interval: Int64, logPath: String) {
        self.programPath = programPath
        self.home = home
        self.xdgConfigHome = xdgConfigHome.flatMap { $0.isEmpty ? nil : $0 }
        self.xdgStateHome = xdgStateHome.flatMap { $0.isEmpty ? nil : $0 }
        self.token = token
        self.interval = interval
        self.logPath = logPath
    }

    package enum ParseResult: Equatable, Sendable {
        case ours(PublishAgentSpec)
        /// 해석은 되나 `Label` 이 우리 것이 아니다.
        case foreign
        /// plist 로 해석되지 않거나, 우리 `Label` 인데 읽을 키가 틀렸다.
        case unparseable
    }

    private enum Key {
        static let label = "Label"
        static let programArguments = "ProgramArguments"
        static let environment = "EnvironmentVariables"
        static let runAtLoad = "RunAtLoad"
        static let startInterval = "StartInterval"
        static let standardOut = "StandardOutPath"
        static let standardError = "StandardErrorPath"
        static let umask = "Umask"
        static let home = "HOME"
        static let xdgConfigHome = "XDG_CONFIG_HOME"
        static let xdgStateHome = "XDG_STATE_HOME"
    }

    /// 정확히 8개 키의 XML plist.
    package func render() -> Data {
        var environment: [String: String] = [Key.home: home, Self.tokenEnvironmentKey: token]
        if let xdgConfigHome { environment[Key.xdgConfigHome] = xdgConfigHome }
        if let xdgStateHome { environment[Key.xdgStateHome] = xdgStateHome }
        let root: [String: Any] = [
            Key.label: Self.label,
            Key.programArguments: [programPath] + Self.runArguments,
            Key.environment: environment,
            Key.runAtLoad: true,
            Key.startInterval: NSNumber(value: interval),
            Key.standardOut: logPath,
            Key.standardError: logPath,
            Key.umask: NSNumber(value: Self.umask),
        ]
        // 위 값은 모두 plist 가 담을 수 있는 타입이므로 직렬화는 실패하지 않는다.
        return (try? PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)) ?? Data()
    }

    package static func parse(_ data: Data) -> ParseResult {
        guard let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else {
            return .unparseable
        }
        guard let root = object as? [String: Any], let label = root[Key.label] as? String,
              label == Self.label else {
            return .foreign
        }
        guard let arguments = root[Key.programArguments] as? [String], arguments.count == 1 + runArguments.count,
              Array(arguments.dropFirst()) == runArguments,
              let environment = root[Key.environment] as? [String: String],
              let home = environment[Key.home],
              let token = environment[Self.tokenEnvironmentKey],
              let interval = (root[Key.startInterval] as? NSNumber)?.int64Value,
              let logPath = root[Key.standardOut] as? String else {
            return .unparseable
        }
        return .ours(PublishAgentSpec(programPath: arguments[0], home: home,
                                      xdgConfigHome: environment[Key.xdgConfigHome],
                                      xdgStateHome: environment[Key.xdgStateHome],
                                      token: token, interval: interval, logPath: logPath))
    }
}
