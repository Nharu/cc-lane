import CCLaneKit
import Foundation

/// `cc-lane feature …` 의 분해와 합성 루트.
///
/// 판단은 모두 Kit 의 `FeatureCommandCore` 가 한다. 여기서는 `borrow` 와 같은 규칙으로 계정 홈을 구해 정책 설정
/// 파일의 위치를 얻고, 돌려받은 줄을 콘솔에 쓴다. 설정 파일 위치는 계정 홈에서만 나오므로 XDG 환경은 읽지 않는다.
enum FeatureCommands {
    static let usage = """
        사용법:
          cc-lane feature status
          cc-lane feature enable <auto-swap|auto-lending|profile-check> [--accept-risk]
          cc-lane feature disable <auto-swap|auto-lending|profile-check>

        자동 스왑(auto-swap), 자동 대여(auto-lending), profile 원격 확인(profile-check)은 기본으로 꺼져 있다. 기능은
        스위치가 켜져 있고 그 기능의 위험 고지에 현재 판 동의가 기록되어 있을 때만 동작한다.
        status 는 기능마다 한 줄 <기능 id>: 켜짐|꺼짐|꺼짐(동의 필요) 을 쓴다.
        enable 은 위험 고지를 보인 뒤, 표준 입력이 터미널이면 yes 입력을, 터미널이 아니면 --accept-risk 를 받아
        동의를 기록하고 스위치를 켠다. 둘 다 없으면 cc-lane: 거부: consent_required 로 끝난다. 현재 판 동의가
        이미 있으면 묻지 않는다. --accept-risk 는 고지 출력을 생략하지 않는다.
        disable 은 스위치만 끄고 동의 기록은 남긴다.
        설정 파일은 계정 홈 아래의 정책 설정 파일이고, HOME 이 계정 홈과 다르면 환경 오류로 끝난다.

        종료 코드: 0 성공 · 1 거부(동의 없음·설정 파일 형태 오류·쓰기 실패) · 2 사용법·환경 오류
        """

    private enum Command {
        case help
        case status
        case enable(Feature, acceptRisk: Bool)
        case disable(Feature)
    }

    static func run(_ arguments: [String], home: String?) -> ExitCode {
        guard let verb = arguments.first else {
            Console.err(usage)
            return .usage
        }
        let command: Command
        do throws(UsageError) {
            command = try parse(verb, Array(arguments.dropFirst()))
        } catch {
            Console.err("cc-lane: feature: \(error.message)")
            Console.err(usage)
            return .usage
        }
        if case .help = command {
            Console.out(usage)
            return .success
        }
        guard let accountHome = BorrowCommands.checkedAccountHome(
            home, mismatch: "HOME 이 계정 홈과 다르다 — 앱과 다른 설정 파일을 보게 된다") else { return .usage }
        let core = FeatureCommandCore(
            file: FeatureSwitch.policyConfigFile(accountHome: URL(fileURLWithPath: accountHome, isDirectory: true)))
        let report: FeatureCommandReport
        switch command {
        case .help, .status:
            report = core.status()
        case .enable(let feature, let acceptRisk):
            report = core.enable(feature, input: ConsentPrompt.input(flagGiven: acceptRisk))
        case .disable(let feature):
            report = core.disable(feature)
        }
        for line in report.out { Console.out(line) }
        for line in report.err { Console.err(line) }
        return ExitCode(rawValue: report.exit) ?? .refused
    }

    private static func parse(_ verb: String, _ rest: [String]) throws(UsageError) -> Command {
        switch verb {
        case "help", "-h", "--help":
            return .help
        case "status":
            try CommandLineParsing.parse(rest, valued: [], flags: []).none()
            return .status
        case "enable":
            let parsed = try CommandLineParsing.parse(rest, valued: [], flags: ["--accept-risk"])
            return .enable(try feature(parsed.single("기능 id")), acceptRisk: parsed.flags.contains("--accept-risk"))
        case "disable":
            let parsed = try CommandLineParsing.parse(rest, valued: [], flags: [])
            return .disable(try feature(parsed.single("기능 id")))
        default:
            throw UsageError(message: "모르는 하위 명령: feature \(verb)")
        }
    }

    private static func feature(_ id: String) throws(UsageError) -> Feature {
        guard let feature = FeatureCommandCore.feature(id: id) else {
            throw UsageError(message: "기능 id 는 auto-swap·auto-lending·profile-check 중 하나다: \(id)")
        }
        return feature
    }
}
