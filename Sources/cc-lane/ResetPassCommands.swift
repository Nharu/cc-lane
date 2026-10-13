import CCLaneKit
import Foundation

/// `cc-lane reset-pass …` 의 합성 루트.
///
/// 판단은 모두 Kit 의 `ResetPassCommandCore` 가 한다. 여기서는 경로를 풀고, 이 기기의 시간대와 지금 시각을
/// 넘기고, 돌려받은 줄을 콘솔에 쓴다.
enum ResetPassCommands {
    static var usage: String { ResetPassCommandCore.usage }

    static func run(_ arguments: [String],
                    environment: () throws(UsageEnvironmentError) -> UsageEnvironment) -> ExitCode {
        guard let verb = arguments.first else {
            Console.err(usage)
            return .usage
        }
        // 도움말은 환경을 풀지 않고 보인다. 인자가 더 붙은 도움말은 코어가 사용법 오류로 끝낸다.
        if ["help", "-h", "--help"].contains(verb), arguments.count == 1 {
            Console.out(usage)
            return .success
        }
        let resolved: UsageEnvironment
        do throws(UsageEnvironmentError) {
            resolved = try environment()
        } catch {
            Console.err("cc-lane: 환경 오류: \(UsageCommands.render(error))")
            return .usage
        }
        let now = Int64(Date().timeIntervalSince1970.rounded(.down))
        let report = ResetPassCommandCore(environment: resolved, timeZone: .current, now: now).run(arguments)
        for line in report.out { Console.out(line) }
        for line in report.err { Console.err(line) }
        return ExitCode(rawValue: report.exit) ?? .refused
    }
}
