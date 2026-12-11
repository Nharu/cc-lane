import CCLaneKit
import Darwin
import Foundation

/// `CCLaneCLI` 가 이름으로 읽어 넘긴 세 값. 이 동사들은 프로세스 환경을 직접 읽지 않는다.
struct LeaseInputs {
    let home: String?
    let xdgConfigHome: String?
    let xdgStateHome: String?
}

/// `cc-lane lease …` 와 `cc-lane run` 의 분해와 합성 루트.
///
/// 판단은 모두 Kit 의 `RunnerCommandCore` 가 한다. 여기서는 인자를 읽고, Kit 이 스스로 구하지 못하는 것 — 계정
/// 홈, launchd 사용자 문맥의 값, 자기 pid — 을 주입하고, 결과를 찍고, `run` 이면 환경을 넣어 exec 한다.
enum LeaseCommands {
    static let usage = """
        사용법:
          cc-lane lease acquire --holder <pid> [--account <id>] [--label <글>] [--json]
          cc-lane lease release <임대 id>
          cc-lane lease list [--json]
          cc-lane run [--account <id>] [--label <글>] -- <명령> [인자…]

        run 은 계정 하나를 임대로 잡고 CLAUDE_CONFIG_DIR(물려받은 값을 덮어씀)·CC_LANE_LEASE·CC_LANE_ACCOUNT 를
        넣은 뒤 그 명령으로 exec 한다. run 임대는 직접 띄운 명령의 pid 가 사는 동안만 산다. 자식을 포크하고 먼저
        끝나는 명령은 오래 사는 프로세스의 pid 로 lease acquire --holder <pid> 를 쓴다. run 안에서 다시 run 을
        부르면 바깥 임대를 물려받지 않고 새 임대를 받는다.
        lease acquire 는 --holder 의 프로세스가 사는 동안 사는 임대를 받아 세 줄(CC_LANE_LEASE=…, CC_LANE_ACCOUNT=…,
        CLAUDE_CONFIG_DIR=…)을 내고, --json 은 객체 하나를 낸다. 명령 치환 안에서는 부모 pid 가 곧 죽는 서브셸이므로
        오래 사는 셸의 pid 를 넘긴다:
          out="$(cc-lane lease acquire --holder "$$")"
        lease release 는 그 임대를 지운다(없는 id 도 0). lease list 는 산 임대를 한 줄씩(계정, 종류 run|acquire|
        router-grant|router-wait, 임대 id 또는 라우터 run_id, holder pid, 라벨을 탭으로 나눠) 보인다.
        --account 를 주지 않으면 cc-lane 이 무인 사용 계정 가운데 산 임대가 적고 여유가 큰 계정을 고른다.
        지정한 계정은 인벤토리에 없거나, 대화형 예약이거나, 발행 전용이거나, draining 이거나, 차용 중인 기증자
        그룹이면 거부되고, 이미 다른 실행이 쓰고 있으면 함께 쓴다.
        셸의 XDG_STATE_HOME·XDG_CONFIG_HOME 이 메뉴바 앱과 다르면 무엇도 읽거나 쓰지 않고
        environment-mismatch 로 거부한다.
        종료 코드 75 는 지금 줄 계정이 없다는 뜻이고 다시 해 볼 수 있다. 기다리려면 호출하는 쪽에서 반복한다:
          until out="$(cc-lane lease acquire --holder "$$")"; do [ $? -eq 75 ] || exit 1; sleep 60; done
        거부는 stderr 에 cc-lane: 거부: <토큰> 한 줄로 낸다.
        임대 파일(읽기용): ${XDG_STATE_HOME:-$HOME/.local/state}/cc-lane/leases/<임대 id>.json 이고, 한 줄 JSON
        {"schema":"cc-lane-run-lease v1","id","account","config_dir","holders":[{"pid","start_epoch"}],
        "acquired_at_epoch","via":"run|acquire","label"} 이다. 손으로 쓰거나 지우지 않는다.

        종료 코드(lease): 0 성공 · 1 거부/임대 표 판정 불가 · 2 사용법 오류 · 75 지금 줄 계정 없음(다시 해 볼 수 있음)
        종료 코드(run): exec 뒤에는 명령 자신의 코드 · 75 지금 줄 계정 없음 · 125 exec 전 거부나 사용법 오류
                        · 126 명령을 실행할 수 없음 · 127 명령을 찾을 수 없음
        """

    private enum Verb: String {
        case acquire, release, list
    }

    // MARK: lease

    static func lease(_ arguments: [String], inputs: LeaseInputs) -> ExitCode {
        guard let first = arguments.first else {
            Console.err(usage)
            return .usage
        }
        if ["help", "-h", "--help"].contains(first) {
            Console.out(usage)
            return .success
        }
        guard let verb = Verb(rawValue: first) else {
            return usageError("모르는 하위 명령: lease \(first)", code: .usage)
        }
        let rest = Array(arguments.dropFirst())
        let report: RunnerCommandCore.Report
        do throws(UsageError) {
            switch verb {
            case .acquire:
                let parsed = try CommandLineParsing.parse(rest, valued: ["--holder", "--account", "--label"],
                                                          flags: ["--json"])
                try parsed.none()
                guard let core = core(inputs, refusedCode: .refused) else { return .refused }
                report = core.acquire(holder: parsed.values["--holder"], account: parsed.values["--account"],
                                      label: parsed.values["--label"], json: parsed.flags.contains("--json"))
            case .release:
                let parsed = try CommandLineParsing.parse(rest, valued: [], flags: [])
                let id = try parsed.single("<임대 id>")
                guard let core = core(inputs, refusedCode: .refused) else { return .refused }
                report = core.release(id: id)
            case .list:
                let parsed = try CommandLineParsing.parse(rest, valued: [], flags: ["--json"])
                try parsed.none()
                guard let core = core(inputs, refusedCode: .refused) else { return .refused }
                report = core.list(json: parsed.flags.contains("--json"))
            }
        } catch {
            return usageError(error.message, code: .usage)
        }
        for line in report.out { Console.out(line) }
        for line in report.err { Console.err(line) }
        if report.exit == ExitCode.usage.rawValue { Console.err(usage) }
        return ExitCode(rawValue: report.exit) ?? .refused
    }

    // MARK: run

    /// `--` 앞의 옵션만 해석하고, 뒤는 명령과 그 인자 그대로다. exec 가 성공하면 돌아오지 않는다.
    static func run(_ arguments: [String], inputs: LeaseInputs) -> ExitCode {
        guard let separator = arguments.firstIndex(of: "--") else {
            return usageError("run 에는 -- 와 그 뒤의 명령이 필요하다", code: .runRefused)
        }
        let command = Array(arguments[arguments.index(after: separator)...])
        guard let program = command.first, !program.isEmpty else {
            return usageError("run 에는 -- 뒤의 명령이 필요하다", code: .runRefused)
        }
        let parsed: ParsedArguments
        do throws(UsageError) {
            parsed = try CommandLineParsing.parse(Array(arguments[..<separator]), valued: ["--account", "--label"],
                                                  flags: [])
            try parsed.none()
        } catch {
            return usageError(error.message, code: .runRefused)
        }
        guard let core = core(inputs, refusedCode: .runRefused) else { return .runRefused }
        let report = core.run(account: parsed.values["--account"], label: parsed.values["--label"]) { launch in
            for line in launch.notices { Console.err(line) }
            for variable in launch.variables { setenv(variable.name, variable.value, 1) }
            return exec(command)
        }
        for line in report.out { Console.out(line) }
        for line in report.err { Console.err(line) }
        return ExitCode(rawValue: report.exit) ?? .runRefused
    }

    /// `execvp` 로 명령을 띄운다. 돌아오면 실패이고 그 `errno` 를 돌려준다.
    private static func exec(_ command: [String]) -> Int32 {
        var argv: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) }
        argv.append(nil)
        defer { for pointer in argv { free(pointer) } }
        _ = execvp(command[0], argv)
        return errno
    }

    // MARK: 주입

    /// 환경 값으로 핵심을 만든다. 경로를 해석하지 못하면 거부 줄과 환경 오류를 내고 `nil` 이다.
    private static func core(_ inputs: LeaseInputs, refusedCode: ExitCode) -> RunnerCommandCore? {
        let environment: UsageEnvironment
        do throws(UsageEnvironmentError) {
            environment = try UsageEnvironment.resolve(home: inputs.home, xdgConfigHome: inputs.xdgConfigHome,
                                                       xdgStateHome: inputs.xdgStateHome)
        } catch {
            Console.err("cc-lane: 거부: environment-mismatch")
            Console.err("cc-lane: 환경 오류: \(UsageCommands.render(error))")
            return nil
        }
        let home = accountHome() ?? inputs.home
        let app: @Sendable () -> BorrowAppEnvironmentRead = {
            guard let home, !home.isEmpty else { return .absent }
            let vaultRoot = URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent(".claude-cc", isDirectory: true)
                .appendingPathComponent("vault", isDirectory: true)
            return BorrowAppEnvironment.read(BorrowAppEnvironment.file(vaultRoot: vaultRoot))
        }
        return RunnerCommandCore(environment: environment, xdgStateHome: inputs.xdgStateHome,
                                 xdgConfigHome: inputs.xdgConfigHome, launchd: launchdValue, app: app,
                                 selfPID: getpid())
    }

    private static func usageError(_ message: String, code: ExitCode) -> ExitCode {
        Console.err("cc-lane: \(message)")
        Console.err(usage)
        return code
    }

    /// 계정 데이터베이스의 홈. 항목이 없거나 호출이 실패하거나 비었으면 `nil`. 차용 명령과 같은 원천이다.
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
    @Sendable private static func launchdValue(_ name: String) -> BorrowCommandCore.LaunchdValue {
        let result = LaunchctlRunner().run(["getenv", name])
        guard result.exitCode == 0 else {
            return .failed("launchctl getenv \(name) exit \(result.exitCode)"
                           + (result.firstStderrLine.map { ": \($0)" } ?? ""))
        }
        return .value(String(decoding: result.stdout, as: UTF8.self))
    }
}
