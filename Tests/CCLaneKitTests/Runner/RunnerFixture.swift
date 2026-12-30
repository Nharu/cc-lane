import Testing
import Foundation
@testable import CCLaneKit

/// 주기 발행 실행 주체 시험의 임시 홈. LaunchAgents·상태 루트·로그가 전부 이 홈 아래이므로 어떤 경로도
/// 사용자의 실제 LaunchAgents·로그·사용량 파일에 닿지 않고, launchctl 은 가짜만 부른다.
struct RunnerFixture {
    let usage: UsageFixture

    static let interval: Int64 = 60
    static let now = UsageFixture.now
    static let nowEpoch = Int64(UsageFixture.nowEpoch)
    static let tokenA = String(repeating: "a", count: 32)
    static let tokenB = String(repeating: "b", count: 32)
    static let tokenC = String(repeating: "c", count: 32)
    /// 실제로 존재하지 않는 고정 경로. 등록 시험은 실행 가능 검사를 주입해 이 문자열을 받는다.
    static let programPath = "/opt/cc-lane-fixture/libexec/cc-lane"
    static let prescription = "fixture: XDG_STATE_HOME 처방"

    /// 계정 하나가 로그인했고 성공 수집 항목이 있는 홈 — 발행기가 정상 봉투를 쓴다.
    init(trash: FixtureTrash) throws {
        usage = try UsageFixture(trash: trash)
        let work = try usage.account("work", org: UsageFixture.orgA)
        try usage.writeInventory([("work", work)])
        try usage.writeCollection(Self.collection)
    }

    /// 픽스처 홈의 수집 상태. 다른 상태 루트로 발행할 때도 같은 항목을 그 루트에 둔다.
    static let collection = [UsageFixture.ok("work")]

    var home: String { usage.inventory.home }
    var launchAgents: URL { URL(fileURLWithPath: home).appendingPathComponent("Library/LaunchAgents", isDirectory: true) }
    var plistURL: URL { launchAgents.appendingPathComponent(PublishAgentSpec.plistFileName) }
    var uid: uid_t { getuid() }

    /// 셸 값으로 정한 상태 루트의 로그.
    func log(xdgStateHome: String? = nil) throws -> PublishAgentLog {
        PublishAgentLog(environment: try environment(xdgStateHome: xdgStateHome))
    }

    func environment(xdgStateHome: String? = nil) throws -> UsageEnvironment {
        try UsageEnvironment.resolve(home: home, xdgConfigHome: nil, xdgStateHome: xdgStateHome)
    }

    /// 주어진 환경의 사용량 파일 자리에 픽스처 수집 상태로 발행한다.
    func publish(into environment: UsageEnvironment, at date: Date = RunnerFixture.now,
                 interval: Int64 = RunnerFixture.interval) throws {
        try usage.writeCollection(Self.collection, to: environment.usageCollectionFile)
        try UsagePublisher(environment: environment, publishIntervalSeconds: interval).publishOnce(now: date)
    }

    /// 로그에 원문 줄을 덧붙인다(디렉터리가 없으면 만든다).
    static func append(_ lines: [String], to log: PublishAgentLog) throws {
        try StoreIO.ensureDirectory(at: log.directory)
        let fd = open(log.path.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        #expect(fd >= 0)
        defer { close(fd) }
        let bytes = Array(lines.map { $0 + "\n" }.joined().utf8)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    static func runnerLine(at epoch: Int64 = RunnerFixture.nowEpoch, exit: Int32 = 0, token: String?) -> String {
        PublishAgentLog.format(at: Date(timeIntervalSince1970: TimeInterval(epoch)), exit: exit, token: token)
    }

    func registrar(launchctl: FakeLaunchctl,
                   executablePath: String? = RunnerFixture.programPath,
                   isExecutable: @escaping (String) -> Bool = { _ in true },
                   home: String? = nil, xdgStateHome: String? = nil,
                   interval: Int64 = RunnerFixture.interval,
                   clock: Date = RunnerFixture.now,
                   sleeps: SleepRecorder = SleepRecorder(),
                   launchdStateHome: @escaping () -> PublishAgentRegistrar.LookupResult = { .value("") },
                   accountHome: (() -> PublishAgentRegistrar.LookupResult)? = nil,
                   token: String = RunnerFixture.tokenA,
                   lockBudget: Duration = .seconds(1)) -> PublishAgentRegistrar {
        let accountHomeValue = self.home
        return PublishAgentRegistrar(
            launchAgentsDirectory: launchAgents, uid: uid, executablePath: executablePath,
            isExecutable: isExecutable, home: home ?? self.home, xdgConfigHome: nil, xdgStateHome: xdgStateHome,
            interval: interval, clock: { clock }, sleep: { sleeps.record($0) }, launchctl: launchctl,
            launchdStateHome: launchdStateHome, stateHomePrescription: Self.prescription,
            accountHome: accountHome ?? { .value(accountHomeValue) }, token: { token }, lockBudget: lockBudget)
    }

    /// 등록 잠금을 이 시험의 열린 파일 기술로 쥔다. 돌려받은 기술자를 닫으면 풀린다.
    func holdRegisterLock(xdgStateHome: String? = nil) throws -> Int32 {
        let log = try self.log(xdgStateHome: xdgStateHome)
        try StoreIO.ensureDirectory(at: log.directory)
        let path = PublishAgentRegistrar.registerLockPath(log).path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(fd >= 0)
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        return fd
    }

    /// 실재하는 실행 파일을 홈 아래에 만들고 그 경로를 돌려준다.
    func makeProgram(_ name: String = "bin/cc-lane") throws -> String {
        let program = URL(fileURLWithPath: home).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: program.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: program)
        #expect(chmod(program.path, 0o755) == 0)
        return program.path
    }

    /// 잡이 한 번 돈 모양 — LF 의 요약 줄과 실행 줄을 남기고 사용량 파일을 쓴다.
    func standardRun(exit: Int32 = 0) -> (PublishAgentSpec) -> Void {
        { spec in
            guard let environment = try? UsageEnvironment.resolve(home: spec.home, xdgConfigHome: spec.xdgConfigHome,
                                                                  xdgStateHome: spec.xdgStateHome) else { return }
            try? publish(into: environment)
            try? Self.append(["summary: published 1 account",
                              Self.runnerLine(exit: exit, token: spec.token)], to: PublishAgentLog(environment: environment))
        }
    }

    /// 지정한 spec 의 plist 를 그대로 둔다.
    func writePlist(_ spec: PublishAgentSpec) throws {
        try StoreIO.ensureDirectory(at: launchAgents)
        try StoreIO.writeAtomic(spec.render(), to: plistURL, permissions: StoreIO.FilePermissions(raw: 0o644))
    }

    func spec(programPath: String = RunnerFixture.programPath, xdgStateHome: String? = nil,
              token: String = RunnerFixture.tokenA, interval: Int64 = RunnerFixture.interval) throws -> PublishAgentSpec {
        let log = try self.log(xdgStateHome: xdgStateHome)
        return PublishAgentSpec(programPath: programPath, home: home, xdgConfigHome: nil, xdgStateHome: xdgStateHome,
                                token: token, interval: interval, logPath: log.path.path)
    }
}

/// 주입한 sleep 의 호출 기록. 실제로 잠들지 않는다.
final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var durations: [Duration] = []
    private let onRecord: (() -> Void)?

    /// `onRecord` 는 기록할 때마다 내부 잠금을 푼 뒤에 부른다. 그 안에서 부르는 등록기에는 다른 기록기를
    /// 준다 — 같은 기록기를 주면 훅이 자기 자신을 다시 부른다.
    init(onRecord: (() -> Void)? = nil) { self.onRecord = onRecord }

    func record(_ duration: Duration) {
        lock.lock(); durations.append(duration); lock.unlock()
        onRecord?()
    }

    var total: Duration {
        lock.lock(); defer { lock.unlock() }
        return durations.reduce(.zero, +)
    }
}

/// launchctl 의 가짜. 호출을 기록하고, 하위 명령마다 각본의 종료 코드를 돌려주며, `bootstrap` 때 잡이 한
/// 번 도는 동작을 흉내 낸다. 각본이 없는 서비스 `print` 는 `bootout` 뒤에 잡이 내려간 것을 따라간다.
final class FakeLaunchctl: LaunchctlSpawning, @unchecked Sendable {
    enum Command: Hashable {
        case printDomain, printService, bootout, bootstrap
    }

    private let lock = NSLock()
    private var recorded: [[String]] = []
    /// 각본이 없는 명령의 종료 코드.
    private let exits: [Command: Int32]
    private var scripts: [Command: [Int32]] = [:]
    private var stderrs: [Command: String] = [:]
    private let terminatingPrints: Int?
    /// 내린 잡의 서비스 `print` 가 앞으로 0 을 낼 횟수. 아직 내리지 않았으면 nil 이다.
    private var remainingPrints: Int?
    private var onBootstrap: ((PublishAgentSpec) -> Void)?

    /// `terminatingPrints` 가 nil 이면 `bootout` 이 0 으로 끝난 뒤의 서비스 `print` 는 113 이고, `bootout` 이
    /// 실패하면 0 으로 남는다. 값이 있으면 `bootout` 의 종료 코드와 상관없이 그 뒤의 서비스 `print` 가 그
    /// 횟수만큼 0 을 내고 113 으로 바뀐다. `.max` 는 끝까지 내려가지 않는 잡이다.
    init(serviceLoaded: Bool = false, terminatingPrints: Int? = nil,
         onBootstrap: ((PublishAgentSpec) -> Void)? = nil) {
        exits = [.printDomain: 0, .printService: serviceLoaded ? 0 : 113, .bootout: 0, .bootstrap: 0]
        self.terminatingPrints = terminatingPrints
        self.onBootstrap = onBootstrap
    }

    func script(_ command: Command, exit: Int32, stderr: String? = nil) {
        script(command, exits: [exit], stderr: stderr)
    }

    /// 부를 때마다 앞에서부터 하나씩 내고, 마지막 값은 계속 낸다. 각본은 `terminatingPrints` 보다 앞선다.
    func script(_ command: Command, exits: [Int32], stderr: String? = nil) {
        lock.lock(); scripts[command] = exits; stderrs[command] = stderr; lock.unlock()
    }

    var calls: [[String]] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func run(_ arguments: [String]) -> LaunchctlResult {
        lock.lock()
        recorded.append(arguments)
        let command = Self.command(arguments)
        let exit = command.map { nextExit($0) } ?? 64
        let stderr = command.flatMap { stderrs[$0] }
        let action = onBootstrap
        lock.unlock()
        if command == .bootstrap, exit == 0, arguments.count == 3,
           let data = try? Data(contentsOf: URL(fileURLWithPath: arguments[2])),
           case .ours(let spec) = PublishAgentSpec.parse(data) {
            action?(spec)
        }
        return LaunchctlResult(exitCode: exit, stderr: Data((stderr ?? "").utf8))
    }

    /// 이번 호출의 종료 코드를 정하고 잡의 상태를 옮긴다. `lock` 을 쥔 채 부른다.
    private func nextExit(_ command: Command) -> Int32 {
        var exit = exits[command] ?? 64
        if let script = scripts[command], let first = script.first {
            exit = first
            if script.count > 1 { scripts[command] = Array(script.dropFirst()) }
        } else if command == .printService, let remaining = remainingPrints {
            exit = remaining > 0 ? 0 : 113
            if remaining > 0 { remainingPrints = remaining - 1 }
        }
        if command == .bootout {
            if let terminatingPrints {
                remainingPrints = terminatingPrints
            } else if exit == 0 {
                remainingPrints = 0
            }
        }
        return exit
    }

    private static func command(_ arguments: [String]) -> Command? {
        switch arguments.first {
        case "print": return arguments.count == 2 && arguments[1].hasSuffix("/" + PublishAgentSpec.label)
            ? .printService : .printDomain
        case "bootout": return .bootout
        case "bootstrap": return .bootstrap
        default: return nil
        }
    }
}

/// 조회 함수가 불렸는지 센다.
final class LookupCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func hit() { lock.lock(); value += 1; lock.unlock() }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

extension PublishAgentLog {
    /// 회전을 일시적 잠금 보유자가 사라질 때까지 유계로 다시 부른다.
    ///
    /// `rotateIfNeeded()` 는 잠금을 `LOCK_NB` 로 한 번만 시도하고 경합이면 건너뛴다. 같은 프로세스의 다른
    /// 스레드가 자식을 띄우는 순간에는 아무도 회전하지 않는데도 경합이 날 수 있으므로, 한 번의 호출로
    /// 회전했다고 단언하지 않고 현재 로그가 한도 아래로 내려갈 때까지 짧게 다시 부른다. 회전이 자기
    /// 자신과 충돌하는 결함이면 모든 재시도가 같은 이유로 건너뛰어 크기가 그대로 남으므로 여전히 잡힌다.
    func rotateRidingOutTransientHolders(threshold: Int, attempts: Int = 50) {
        for _ in 0..<attempts {
            rotateIfNeeded()
            var info = stat()
            let size = lstat(path.path, &info) == 0 ? Int(info.st_size) : 0
            if size < threshold { return }
            usleep(2_000)
        }
    }
}
