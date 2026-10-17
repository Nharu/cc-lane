import CCLaneKit
import Foundation

/// `cc-lane lending …` 의 합성 루트.
///
/// 판단은 모두 Kit 의 `LendingCommandCore` 가 한다. 여기서는 인자를 나누고, 경로를 풀고, 지금 시각과 즉시
/// 발행(`usage publish` 와 같은 판정 출처)을 넘기고, 돌려받은 줄을 콘솔에 쓴다.
enum LendingCommands {
    static let usage = """
        사용법:
          cc-lane lending open [--for <기간>]
          cc-lane lending close
          cc-lane lending auto
          cc-lane lending status

        대화형 좌석의 남는 주간 한도 대여를 사람이 덮어쓴다. open 은 기한까지 강제로 열고(기한 = min(지금 +
        기간, 지금 + 12시간, cc 7일 리셋), 기간은 8h·90m·1h30m 꼴, 주지 않으면 12시간), close 는 auto 까지
        닫고, auto 는 덮어쓰기를 지워 자동 정책으로 돌린다. 세 명령은 쓴 뒤 발행을 한 번 돌려 결정을 바로
        갱신하고 그 state·reason 을 낸다 — 다른 조건으로 닫혀 있어도 종료 0 이다. status 는 결정과 그 구성을
        읽기만 한다. 인벤토리는 바꾸지 않는다.
        """

    private enum Verb {
        case open(seconds: Int64?)
        case close
        case auto
        case status
    }

    static func run(_ arguments: [String],
                    environment: () throws(UsageEnvironmentError) -> UsageEnvironment) -> ExitCode {
        guard let verb = arguments.first else {
            Console.err(usage)
            return .usage
        }
        let rest = Array(arguments.dropFirst())
        let parsed: Verb
        do throws(UsageError) {
            switch verb {
            case "help", "-h", "--help":
                try CommandLineParsing.parse(rest, valued: [], flags: []).none()
                Console.out(usage)
                return .success
            case "open":
                let arguments = try CommandLineParsing.parse(rest, valued: ["--for"], flags: [])
                try arguments.none()
                let seconds = try arguments.values["--for"].map { text throws(UsageError) -> Int64 in
                    guard let seconds = LendingOverrideStore.parseDuration(text) else {
                        throw UsageError(message: "--for 는 8h·90m·1h30m 꼴의 양의 기간이어야 한다: \(text)")
                    }
                    return seconds
                }
                parsed = .open(seconds: seconds)
            case "close":
                try CommandLineParsing.parse(rest, valued: [], flags: []).none()
                parsed = .close
            case "auto":
                try CommandLineParsing.parse(rest, valued: [], flags: []).none()
                parsed = .auto
            case "status":
                try CommandLineParsing.parse(rest, valued: [], flags: []).none()
                parsed = .status
            default:
                throw UsageError(message: "모르는 하위 명령: lending \(verb)")
            }
        } catch {
            Console.err("cc-lane: \(error.message)")
            Console.err(usage)
            return .usage
        }
        let resolved: UsageEnvironment
        do throws(UsageEnvironmentError) {
            resolved = try environment()
        } catch {
            Console.err("cc-lane: 환경 오류: \(UsageCommands.render(error))")
            return .refused
        }
        let core = LendingCommandCore(environment: resolved)
        let now = Int64(Date().timeIntervalSince1970.rounded(.down))
        let publish = {
            UsageCommands.publish(trackerPlist: nil,
                                  login: { environment, now in LoginFeed.snapshot(environment: environment, now: now) },
                                  environment: { _ throws(UsageEnvironmentError) in resolved }).rawValue
        }
        let report: LendingCommandReport
        switch parsed {
        case .open(let seconds): report = core.open(requestedSeconds: seconds, now: now, publish: publish)
        case .close: report = core.close(now: now, publish: publish)
        case .auto: report = core.auto(publish: publish)
        case .status: report = core.status(now: now)
        }
        for line in report.out { Console.out(line) }
        for line in report.err { Console.err(line) }
        return ExitCode(rawValue: report.exitCode) ?? .refused
    }
}
