import Testing
import Foundation

/// 실행 주체 소스의 이름 경계.
///
/// launchctl 의 실행 경로는 운영 구현 한 곳에만 있어야 시험이 실제 launchd 도메인에 닿지 않는다는 것을
/// 소스로 말할 수 있다. 토큰 변수 이름은 plist 를 만드는 한 곳에만 있어야 실행 쪽과 등록 쪽이 같은 철자를
/// 본다. 실행 주체는 키체인을 부르지 않는다.
@Suite struct RunnerSourceInvariantTests {
    private struct SourceFile {
        let path: String
        let text: String
    }

    private static let root = packageRootDirectory()
    private static let runnerDirectory = "Sources/CCLaneKit/Runner"
    private static let kitDirectory = "Sources/CCLaneKit"
    private static let testsDirectory = "Tests"

    /// 조각으로 조립한다 — 이 파일도 `Tests/` 아래에 있어 스캔 대상이다.
    private static let launchctlPath = "/bin/" + "launch" + "ctl"
    private static let launchctlOwner = runnerDirectory + "/LaunchctlRunner.swift"
    private static let tokenName = "CC_LANE_" + "PUBLISH_AGENT_TOKEN"
    private static let tokenOwner = runnerDirectory + "/PublishAgentSpec.swift"

    /// 스캔이 반드시 읽어야 하는 파일. 하나라도 없으면 스캔 배선이 끊긴 것이다.
    private static let requiredRunnerFiles: Set<String> = [
        "PublishAgentToken.swift", "PublishAgentSpec.swift", "LaunchctlRunner.swift", "UsageEnvelopeCheck.swift",
        "PublishAgentLog.swift", "PublishAgentRegistrar.swift",
    ]

    /// 부분 문자열로 찾는 금지 낱말.
    private static let forbidden = [
        "SecItem", "Keychain", "kSecClass", "import Security", "accessToken", "refreshToken",
    ]

    /// 디렉터리 아래의 `.swift` 파일을 재귀로 읽는다. 경로는 패키지 루트 기준이다.
    private static func sources(under relative: String) throws -> [SourceFile] {
        let directory = root.appendingPathComponent(relative, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(atPath: directory.path) else { return [] }
        var found: [SourceFile] = []
        for case let name as String in enumerator where name.hasSuffix(".swift") {
            let url = directory.appendingPathComponent(name)
            found.append(SourceFile(path: relative + "/" + name, text: try String(contentsOf: url, encoding: .utf8)))
        }
        return found.sorted { $0.path < $1.path }
    }

    private static func holders(of needle: String, in files: [SourceFile]) -> [String] {
        files.filter { $0.text.contains(needle) }.map(\.path)
    }

    private static func offenses(_ file: SourceFile) -> [String] {
        forbidden.filter { file.text.contains($0) }.map { "[\(file.path) 의 \($0)]" }
    }

    @Test func everyScannedFileWasRead() throws {
        let runner = try Self.sources(under: Self.runnerDirectory)
        let names = Set(runner.map { URL(fileURLWithPath: $0.path).lastPathComponent })
        #expect(Self.requiredRunnerFiles.isSubset(of: names),
                "스캔이 읽지 못한 파일: \(Self.requiredRunnerFiles.subtracting(names).sorted())")
        #expect(runner.allSatisfy { !$0.text.isEmpty })

        let kit = try Self.sources(under: Self.kitDirectory)
        #expect(kit.count > runner.count, "Kit 소스를 다 찾지 못했다 — 스캔 배선이 끊겼다: \(kit.count)")
        let tests = try Self.sources(under: Self.testsDirectory)
        #expect(tests.contains { $0.path.hasSuffix("Runner/RunnerSourceInvariantTests.swift") },
                "시험 트리 스캔이 이 파일조차 읽지 못했다")
    }

    @Test func launchctlPathLivesOnlyInTheRunner() throws {
        let kit = try Self.sources(under: Self.kitDirectory)
        #expect(Self.holders(of: Self.launchctlPath, in: kit) == [Self.launchctlOwner])
        let tests = try Self.sources(under: Self.testsDirectory)
        #expect(Self.holders(of: Self.launchctlPath, in: tests).isEmpty)
    }

    @Test func tokenNameLivesOnlyInTheSpec() throws {
        let kit = try Self.sources(under: Self.kitDirectory)
        #expect(Self.holders(of: Self.tokenName, in: kit) == [Self.tokenOwner])
    }

    @Test func runnerSourcesCarryNoKeychainName() throws {
        let found = try Self.sources(under: Self.runnerDirectory).flatMap(Self.offenses)
        #expect(found.isEmpty, "실행 주체 소스가 금지된 이름을 담고 있다: \(found.joined(separator: ", "))")
    }

    /// 검사기 자신이 공허하지 않다 — 금지 낱말과 두 경로 이름을 실제로 잡는다.
    @Test func scannerCatchesEachName() {
        for word in Self.forbidden {
            #expect(!Self.offenses(SourceFile(path: "probe", text: "let x = \(word)")).isEmpty, "\(word)")
        }
        let probe = [SourceFile(path: "a", text: "x \(Self.launchctlPath) y"), SourceFile(path: "b", text: "none")]
        #expect(Self.holders(of: Self.launchctlPath, in: probe) == ["a"])
        let token = [SourceFile(path: "c", text: "\"\(Self.tokenName)\"")]
        #expect(Self.holders(of: Self.tokenName, in: token) == ["c"])
    }
}
