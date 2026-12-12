import Testing
import Foundation
@testable import CCLaneKit

/// 실행기 통로의 사용자 문구. CLI 실행 파일은 시험 대상 모듈이 아니므로 소스 텍스트로 고정한다.
@Suite(.offPool) struct LeaseUsageTextTests {
    private func source(_ name: String) throws -> String {
        let url = packageRootDirectory().appendingPathComponent("Sources/cc-lane/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// `LeaseCommands.usage` 의 본문.
    private func usage() throws -> Substring {
        let text = try source("LeaseCommands.swift")
        let start = try #require(text.range(of: "static let usage = \"\"\""))
        let rest = text[start.upperBound...]
        let end = try #require(rest.range(of: "\"\"\""))
        return rest[..<end.lowerBound]
    }

    /// 네 형태, 수명 계약, 중첩 run, 75 의 뜻과 재시도 관용구, `--holder "$$"` 예가 사용법에 있다.
    @Test func usageCarriesTheContract() throws {
        let usage = try usage()
        for form in ["cc-lane lease acquire --holder <pid> [--account <id>] [--label <글>] [--json]",
                     "cc-lane lease release <임대 id>",
                     "cc-lane lease list [--json]",
                     "cc-lane run [--account <id>] [--label <글>] -- <명령> [인자…]"] {
            #expect(usage.contains(form), "\(form)")
        }
        #expect(usage.contains("run 임대는 직접 띄운 명령의 pid 가 사는 동안만 산다"))
        #expect(usage.contains("lease acquire --holder <pid> 를 쓴다"))
        #expect(usage.contains("새 임대를 받는다"))
        #expect(usage.contains("종료 코드 75 는 지금 줄 계정이 없다는 뜻이고 다시 해 볼 수 있다"))
        #expect(usage.contains("until out=\"$(cc-lane lease acquire --holder \"$$\")\"; do [ $? -eq 75 ] || exit 1;"))
        #expect(usage.contains("out=\"$(cc-lane lease acquire --holder \"$$\")\""))
        #expect(usage.contains("125 exec 전 거부나 사용법 오류"))
        #expect(usage.contains("126 명령을 실행할 수 없음"))
        #expect(usage.contains("127 명령을 찾을 수 없음"))
        #expect(usage.contains("cc-lane/leases/<임대 id>.json"))
    }

    /// 계정 도움말은 대여가 cc-cmds 런에만 간다고 말한다.
    @Test func accountHelpSaysLendingGoesToCCCmdsRunsOnly() throws {
        let text = try source("AccountCommands.swift")
        #expect(text.contains("대여는 cc-cmds 런에만 가고 cc-lane run·lease 로 받은 실행에는 가지 않는다."))
    }

    /// 인자 없음·`help`·모르는 명령의 세 도움말 자리가 모두 `LeaseCommands.usage` 를 내고, `lease`·`run` 분기는
    /// `publish-agent` 분기보다 앞에서 갈린다.
    @Test func entryPrintsLeaseUsageAtAllThreeHelpSites() throws {
        let text = try source("CCLaneCLI.swift")
        func block(after marker: String) throws -> Substring {
            let start = try #require(text.range(of: marker))
            let rest = text[start.upperBound...]
            let end = rest.range(of: "code = ")?.lowerBound ?? rest.endIndex
            return rest[..<end]
        }
        #expect(try block(after: "case nil:").contains("Console.err(LeaseCommands.usage)"))
        #expect(try block(after: "case \"help\", \"-h\", \"--help\":").contains("Console.out(LeaseCommands.usage)"))
        #expect(try block(after: "default:").contains("Console.err(LeaseCommands.usage)"))
        let publish = try #require(text.range(of: "case \"publish-agent\":"))
        let lease = try #require(text.range(of: "case \"lease\":"))
        let run = try #require(text.range(of: "case \"run\":"))
        #expect(lease.lowerBound < publish.lowerBound)
        #expect(run.lowerBound < publish.lowerBound)
    }

    /// `run` 은 물려받은 환경을 지우지 않는다 — 세 변수를 덮어써 넣고 exec 한다.
    @Test func runSetsTheVariablesWithoutUnsetting() throws {
        let text = try source("LeaseCommands.swift")
        #expect(text.contains("setenv(variable.name, variable.value, 1)"))
        #expect(text.contains("execvp(command[0], argv)"))
        #expect(!text.contains("unsetenv("))
    }
}
