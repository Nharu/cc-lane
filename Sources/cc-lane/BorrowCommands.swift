import CCLaneKit
import Foundation

/// `CCLaneCLI` 가 이름으로 읽어 넘긴 세 값. 이 동사들은 프로세스 환경을 직접 읽지 않는다.
struct BorrowInputs {
    let home: String?
    let xdgConfigHome: String?
    let xdgStateHome: String?
}

/// `cc-lane borrow …` 의 분해와 합성 루트.
///
/// 판단은 모두 Kit 의 `BorrowCommandCore` 가 한다. 여기서는 Kit 이 엔진 가드 때문에 스스로 구하지 못하는 계정
/// 홈을 구해 앱과 같은 규칙으로 경로를 만들고, CLI 팩토리를 불러 돌려받은 줄을 콘솔에 쓴다.
enum BorrowCommands {
    static let usage = """
        사용법:
          cc-lane borrow status
          cc-lane borrow start <계정 id> [--allow-share] [--allow-pinned] [--accept-risk]
          cc-lane borrow return
          cc-lane borrow enable [--accept-risk]
          cc-lane borrow disable

        status 는 차용 기록·인벤토리·usage.json·플래그를 잠금 없이 읽어 단계, 기증자, 시작 시각, 홈 리셋 시각,
        플래그, 인터록 열림 여부를 보인다. 나머지 넷은 진행 중인 단계가 있으면 먼저 그 단계를 복구한다.
        start 는 그 계정에서 수동으로 빌려 오고 플래그가 꺼져 있으면 거부한다. --allow-share 를 주면 그 계정의
        조직 그룹이 300초 넘게 묵은 grant 만 쥐고 있을 때 기증자 슬롯을 비우지 않는 공유로 빌리며, 공유를 점검하고
        끝낼 메뉴바 앱이 돌고 있지 않으면 거부한다. --allow-pinned 를 주면 살아 있는 런이 시각 발행용으로 고정한
        계정도 빌린다. 그 런의 발행 단계와 몫을 나눠 쓰며, 고정 아닌 후보가 통과하면 앱이 옮긴다. return 은 플래그와
        무관하게 돌려준다.
        enable 은 레인 cc 를 홈 계정에 결합하고 성공했을 때만 플래그를 켜며, disable 은 플래그만 끈다.
        start 와 enable 은 먼저 위험 고지를 보인다. 그 고지에 동의가 기록되어 있지 않으면, 표준 입력이 터미널일 때
        yes 입력을, 터미널이 아닐 때 --accept-risk 를 받아 동의를 기록한 뒤 진행하고, 둘 다 없으면
        cc-lane: 거부: consent_required 로 끝난다. 동의를 기록한 다음부터는 묻지 않는다.

        종료 코드: 0 성공 · 1 거부와 롤백 · 2 사용법·환경 오류 · 3 슬롯 분쟁·레인 드리프트 · 4 상태 불명
        """

    private enum Verb: String {
        case status, start, `return`, enable, disable
    }

    static func run(_ arguments: [String], inputs: BorrowInputs) -> ExitCode {
        guard let first = arguments.first else {
            Console.err(usage)
            return .usage
        }
        guard let verb = Verb(rawValue: first) else {
            Console.err("cc-lane: 모르는 하위 명령: borrow \(first)")
            Console.err(usage)
            return .usage
        }
        let rest = Array(arguments.dropFirst())
        var startID = ""
        var allowShare = false
        var allowPinned = false
        var acceptRisk = false
        switch verb {
        case .start:
            do throws(UsageError) {
                let parsed = try CommandLineParsing.parse(rest, valued: [], flags: ["--allow-share", "--allow-pinned", "--accept-risk"])
                startID = try parsed.single("계정 id")
                allowShare = parsed.flags.contains("--allow-share")
                allowPinned = parsed.flags.contains("--allow-pinned")
                acceptRisk = parsed.flags.contains("--accept-risk")
            } catch {
                Console.err("cc-lane: borrow start: \(error.message)")
                Console.err(usage)
                return .usage
            }
        case .enable:
            do throws(UsageError) {
                let parsed = try CommandLineParsing.parse(rest, valued: [], flags: ["--accept-risk"])
                try parsed.none()
                acceptRisk = parsed.flags.contains("--accept-risk")
            } catch {
                Console.err("cc-lane: borrow enable: \(error.message)")
                Console.err(usage)
                return .usage
            }
        case .status, .return, .disable:
            guard rest.isEmpty else {
                Console.err("cc-lane: 인자를 받지 않는다: \(rest.joined(separator: " "))")
                Console.err(usage)
                return .usage
            }
        }
        guard let core = core(inputs) else { return .usage }
        let input = ConsentPrompt.input(flagGiven: acceptRisk)
        let report: BorrowCommandReport
        switch verb {
        case .status: report = core.status()
        case .start:
            report = wait { [startID, allowShare, allowPinned, input] in
                await core.start(startID, allowShare: allowShare, allowPinned: allowPinned, input: input)
            }
        case .return: report = wait { await core.returnBorrow() }
        case .enable: report = wait { [input] in await core.enable(input: input) }
        case .disable: report = wait { await core.disable() }
        }
        for line in report.out { Console.out(line) }
        for line in report.err { Console.err(line) }
        return ExitCode(rawValue: report.exit) ?? .refused
    }

    // MARK: 주입

    /// 계정 홈에서 앱과 같은 규칙으로 경로를 만든다. `HOME` 이 비어 있지 않은데 계정 홈과 다르면 CLI 가 앱과
    /// 다른 볼트·잠금·플래그를 보게 되므로, 아무것도 읽거나 쓰지 않고 환경 오류로 끝낸다. 셸의 `XDG_STATE_HOME`·
    /// `XDG_CONFIG_HOME` 이 launchd 사용자 문맥의 값이나 떠 있는 메뉴바 앱이 시작할 때 받은 값과 다르거나, 그
    /// 값을 읽지 못해도 같다 — 앱과 다른 차용 기록을 보게 된다. 대조의 판단은 Kit 의 사전 검사가 한다.
    private static func core(_ inputs: BorrowInputs) -> BorrowCommandCore? {
        guard let accountHome = checkedAccountHome(
            inputs.home, mismatch: "HOME 이 계정 홈과 다르다 — 앱과 다른 볼트·잠금·플래그를 보게 된다") else { return nil }
        let home = URL(fileURLWithPath: accountHome, isDirectory: true)
        let ccLane = home.appendingPathComponent(".claude-cc", isDirectory: true)
        let vaultRoot = ccLane.appendingPathComponent("vault", isDirectory: true)
        if let lines = BorrowCommandCore.environmentPreflight(
            stateHome: inputs.xdgStateHome, configHome: inputs.xdgConfigHome, launchd: launchdValue,
            app: BorrowAppEnvironment.read(BorrowAppEnvironment.file(vaultRoot: vaultRoot))) {
            for line in lines { Console.err(line) }
            return nil
        }
        let stateHome: URL
        if let xdg = inputs.xdgStateHome, !xdg.isEmpty {
            stateHome = URL(fileURLWithPath: xdg, isDirectory: true)
        } else {
            stateHome = home.appendingPathComponent(".local/state", isDirectory: true)
        }
        let env = EngineEnv(
            vaultRoot: vaultRoot,
            runStateRoot: stateHome.appendingPathComponent("cc-cmds/run", isDirectory: true),
            laneConfigRoots: [LaneID.cc.rawValue: ccLane,
                              LaneID.cci.rawValue: home.appendingPathComponent(".claude-cci", isDirectory: true)])
        let usageEnvironment: UsageEnvironment
        do throws(UsageEnvironmentError) {
            usageEnvironment = try UsageEnvironment.resolve(home: accountHome, xdgConfigHome: inputs.xdgConfigHome,
                                                            xdgStateHome: inputs.xdgStateHome)
        } catch {
            Console.err("cc-lane: 환경 오류: \(UsageCommands.render(error))")
            return nil
        }
        return BorrowCommandCore.production(
            env: env, usageEnvironment: usageEnvironment,
            audit: AuditLog(path: env.vaultRoot.appendingPathComponent("cc-lane.log.jsonl")),
            accountHome: accountHome, policyConfigFile: FeatureSwitch.policyConfigFile(accountHome: home))
    }

    /// 계정 데이터베이스의 홈을 구하고 `HOME` 과 대조한다. 홈을 구하지 못했거나, `HOME` 이 비어 있지 않은데 계정
    /// 홈과 다르면 환경 오류 줄(다를 때는 `mismatch`)을 쓰고 `nil` 이다. `borrow` 와 `feature` 가 함께 쓴다.
    static func checkedAccountHome(_ given: String?, mismatch: String) -> String? {
        guard let accountHome = accountHome() else {
            Console.err("cc-lane: 환경 오류: 계정 홈을 조회하지 못했다")
            return nil
        }
        let home = URL(fileURLWithPath: accountHome, isDirectory: true)
        if let given, !given.isEmpty,
           URL(fileURLWithPath: given, isDirectory: true).standardizedFileURL.path != home.standardizedFileURL.path {
            Console.err("cc-lane: 환경 오류: \(mismatch)")
            return nil
        }
        return accountHome
    }

    /// 계정 데이터베이스의 홈. 항목이 없거나 호출이 실패하거나 비었으면 `nil`. `publish-agent` 와 같은 원천이다.
    private static func accountHome() -> String? {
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
            guard code == 0, result != nil, let directory = entry.pw_dir else { return nil }
            let home = String(cString: directory)
            return home.isEmpty ? nil : home
        }
    }

    /// launchd 가 이 사용자 문맥에서 띄우는 프로세스 — 메뉴바 앱 — 에 줄 환경 값. 표준 출력 원문을 돌려주고,
    /// 끝 줄바꿈은 대조가 뗀다.
    private static func launchdValue(_ name: String) -> BorrowCommandCore.LaunchdValue {
        let result = LaunchctlRunner().run(["getenv", name])
        guard result.exitCode == 0 else {
            return .failed("launchctl getenv \(name) exit \(result.exitCode)"
                           + (result.firstStderrLine.map { ": \($0)" } ?? ""))
        }
        return .value(String(decoding: result.stdout, as: UTF8.self))
    }

    /// 비동기 동사가 끝날 때까지 기다린다.
    private static func wait(_ work: @escaping @Sendable () async -> BorrowCommandReport) -> BorrowCommandReport {
        let finished = DispatchSemaphore(value: 0)
        let box = ReportBox()
        Task {
            box.report = await work()
            finished.signal()
        }
        finished.wait()
        guard let report = box.report else { preconditionFailure("동사가 결과 없이 끝났다") }
        return report
    }

    /// 태스크가 쓰고 세마포어 뒤에서 읽는 칸. 두 접근이 세마포어로 순서가 정해진다.
    private final class ReportBox: @unchecked Sendable {
        var report: BorrowCommandReport?
    }
}
