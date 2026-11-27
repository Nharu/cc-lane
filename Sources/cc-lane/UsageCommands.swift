import CCLaneKit
import Foundation

/// `cc-lane usage …` 의 분해와 실행.
///
/// 출력 줄에는 보고의 세 필드, 안정 토큰, 파일 경로만 싣는다. 조직 uuid·이메일·행 이름·`org_hash`·
/// `config_dir`·파서 오류 원문은 어느 줄에도 싣지 않는다.
enum UsageCommands {
    /// 발행 주기(초). 사용량 파일의 `publish_interval_s` 로 실린다. 주기 발행 잡의 `StartInterval` 과 같은
    /// 값이어야 하므로 Kit 의 주기 상수를 가리킨다.
    static let publishIntervalSeconds: Int64 = PublishSchedule.intervalSeconds

    static func run(_ arguments: [String],
                    environment: (_ trackerPlist: String?) throws(UsageEnvironmentError) -> UsageEnvironment) -> ExitCode {
        guard let verb = arguments.first else {
            Console.err(AccountCommands.usage)
            return .usage
        }
        let trackerPlist: String?
        do throws(UsageError) {
            switch verb {
            case "help", "-h", "--help":
                try CommandLineParsing.parse(Array(arguments.dropFirst()), valued: [], flags: []).none()
                Console.out(AccountCommands.usage)
                return .success
            case "publish":
                trackerPlist = try parsePublish(Array(arguments.dropFirst()))
            case "w7-report":
                try CommandLineParsing.parse(Array(arguments.dropFirst()), valued: [], flags: []).none()
                return observe(environment: environment) { $0.w7Report() }
            case "pass-trace":
                let id = try parsePassTrace(Array(arguments.dropFirst()))
                let now = Int64(Date().timeIntervalSince1970.rounded(.down))
                return observe(environment: environment) { $0.passTrace(id: id, now: now) }
            case "backfill-resets":
                let parsed = try CommandLineParsing.parse(Array(arguments.dropFirst()), valued: [],
                                                          flags: ["--dry-run"])
                try parsed.none()
                let dryRun = parsed.flags.contains("--dry-run")
                let now = Int64(Date().timeIntervalSince1970.rounded(.down))
                return report(environment: environment) {
                    WeeklyResetBackfill(environment: $0, timeZone: .current, ccCmds: ccCmds($0))
                        .run(now: now, dryRun: dryRun)
                }
            default:
                throw UsageError(message: "모르는 하위 명령: usage \(verb)")
            }
        } catch {
            Console.err("cc-lane: \(error.message)")
            Console.err(AccountCommands.usage)
            return .usage
        }
        return publish(trackerPlist: trackerPlist,
                       login: { resolved, now in LoginFeed.snapshot(environment: resolved, now: now) },
                       environment: environment)
    }

    /// 인자 해석 뒤의 1회 발행. 환경 해석, 발행, 요약 줄·경고 줄·거부 줄, 종료 코드까지다.
    /// `publish-agent run` 이 틱마다 같은 프로세스에서 이 함수를 부른다.
    ///
    /// `login` 은 해석된 환경과 발행 시각으로 계정마다의 판정 출처를 낸다. 두 호출자 모두 상주 발행의 같은
    /// 스냅숏 함수에서 나온 판정 모드를 넘긴다 — 수동 발행은 원장을 읽고, 상주 루프는 그 틱의 스냅숏을 넘긴다.
    static func publish(trackerPlist: String?,
                        login: (_ environment: UsageEnvironment, _ now: Date) -> UsageLoginSource,
                        environment: (_ trackerPlist: String?) throws(UsageEnvironmentError) -> UsageEnvironment)
        -> ExitCode {
        let resolved: UsageEnvironment
        do throws(UsageEnvironmentError) {
            resolved = try environment(trackerPlist)
        } catch {
            Console.err("cc-lane: 환경 오류: \(render(error))")
            return .refused
        }
        let now = Date()
        let report: UsagePublishReport
        do throws(UsagePublishError) {
            report = try UsagePublisher(environment: resolved, publishIntervalSeconds: publishIntervalSeconds)
                .publishOnce(now: now, login: login(resolved, now))
        } catch {
            for line in render(error) { Console.err(line) }
            return .refused
        }
        Console.out("usage.json 발행: tracker=\(report.trackerStatus) accounts=\(report.accountCount) "
                    + "observed=\(report.observedAccountCount)")
        // 이력·대조 행의 실패는 종료 코드를 바꾸지 않는다 — usage.json 은 멀쩡히 발행됐다.
        for warning in report.sideWarnings {
            Console.err("cc-lane: 경고: \(warning)")
        }
        // 리셋권 기록 결함은 종료 코드를 바꾸지 않는다 — 사용량 창은 멀쩡히 발행됐다.
        if report.resetPassStatus == .unreadable {
            Console.err("cc-lane: 경고: 리셋권 기록 판독 실패(\(resolved.resetPassFile.path)) — "
                        + "모든 계정의 reset_passes 를 null 로 발행했다")
        }
        if report.trackerStatus == "parse-error" {
            Console.err("cc-lane: 경고: 트래커 판독 결함(parse-error) — 모든 창을 unknown 으로 발행했다")
            return .trackerDefect
        }
        return .success
    }

    /// `publish` 의 인자. 위치 인자는 없고, `--tracker-plist` 는 비어 있지 않은 절대 경로여야 한다.
    static func parsePublish(_ rest: [String]) throws(UsageError) -> String? {
        let parsed = try CommandLineParsing.parse(rest, valued: ["--tracker-plist"], flags: [])
        try parsed.none()
        guard let trackerPlist = parsed.values["--tracker-plist"] else { return nil }
        guard trackerPlist.hasPrefix("/") else {
            throw UsageError(message: "--tracker-plist 는 절대 경로여야 한다")
        }
        return trackerPlist
    }

    /// `pass-trace` 의 인자. 위치 인자로 리셋권 id 를 하나까지 받는다.
    static func parsePassTrace(_ rest: [String]) throws(UsageError) -> String? {
        let parsed = try CommandLineParsing.parse(rest, valued: [], flags: [])
        guard parsed.positionals.count <= 1 else {
            throw UsageError(message: "위치 인자가 너무 많다: \(parsed.positionals.dropFirst().joined(separator: " "))")
        }
        return parsed.positionals.first
    }

    /// 대조 명령 한 번. 환경을 해석해 코어를 부르고 줄을 낸다. 읽기만 한다.
    static func observe(environment: (_ trackerPlist: String?) throws(UsageEnvironmentError) -> UsageEnvironment,
                        _ body: (ObservationReportCore) -> ObservationReport) -> ExitCode {
        report(environment: environment) {
            body(ObservationReportCore(environment: $0, timeZone: .current, ccCmds: ccCmds($0)))
        }
    }

    /// 명령 한 번의 cc-cmds 판정. 해석한 환경의 cc-cmds 상태 디렉터리를 한 번 본다.
    static func ccCmds(_ environment: UsageEnvironment) -> CCCmdsPresence {
        CCCmdsPresence.probe(stateDirectory: environment.inventory.ccCmdsStateDirectory)
    }

    /// 환경을 해석해 코어를 부르고 보고의 줄과 종료 코드를 낸다. 환경 해석이 실패하면 환경 오류 줄과 거부다.
    static func report(environment: (_ trackerPlist: String?) throws(UsageEnvironmentError) -> UsageEnvironment,
                       _ body: (UsageEnvironment) -> ObservationReport) -> ExitCode {
        let resolved: UsageEnvironment
        do throws(UsageEnvironmentError) {
            resolved = try environment(nil)
        } catch {
            Console.err("cc-lane: 환경 오류: \(render(error))")
            return .refused
        }
        let report = body(resolved)
        for line in report.out { Console.out(line) }
        for line in report.err { Console.err(line) }
        return ExitCode(rawValue: report.exitCode) ?? .refused
    }

    // MARK: 표현

    static func render(_ error: UsageEnvironmentError) -> String {
        switch error {
        case .inventory(let inventory):
            return AccountCommands.render(inventory)
        case .trackerPlistNotAbsolute:
            return "--tracker-plist 는 절대 경로여야 한다"
        }
    }

    /// 거부 줄. 사유 원문(파서 오류·시스템 오류 문면)은 싣지 않고 안정 토큰과 경로만 싣는다.
    static func render(_ error: UsagePublishError) -> [String] {
        let prefix = "cc-lane: 거부: "
        switch error {
        case .inventoryUnreadable(let path, _):
            return [prefix + "inventory-unreadable \(path)"]
        case .inventoryInvalid(let path, let violations):
            return AccountCommands.render(InventoryError.invalid(path: path, violations: violations))
        case .invalidInterval(let seconds):
            return [prefix + "invalid-interval \(seconds)"]
        case .lockTimedOut(let path):
            return [prefix + "lock-timeout \(path)"]
        case .lockFailed(let path, let code):
            return [prefix + "lock-failed errno=\(code) \(path)"]
        case .directoryUnavailable(let path, _):
            return [prefix + "directory-unavailable \(path)"]
        case .store(let path, _):
            return [prefix + "write-failed \(path)"]
        }
    }
}
