import Testing
import Foundation

/// `publish-agent` 의 CLI 쪽 이름 경계.
///
/// 실행 타깃은 시험 타깃이 닿지 않으므로 소스로 본다. 토큰 변수는 환경을 읽는 조립 지점 한 곳에서만
/// 이름으로 읽혀야 하고, 합성 루트는 키체인을 부르지 않는다. 대상 파일이 없으면 실패한다.
@Suite struct PublishAgentCLIInvariantTests {
    private struct SourceFile {
        let path: String
        let text: String
    }

    private static let root = packageRootDirectory()
    private static let cliDirectory = "Sources/cc-lane"
    private static let cliEntry = cliDirectory + "/CCLaneCLI.swift"
    private static let compositionRoot = cliDirectory + "/PublishAgentCommands.swift"

    /// 조각으로 조립한다 — 이 파일 자신이 걸리지 않게.
    private static let tokenName = "CC_LANE_" + "PUBLISH_AGENT_TOKEN"
    private static let forbidden = [
        "Sec" + "Item", "Key" + "chain", "kSec" + "Class", "import " + "Security", "access" + "Token",
        "refresh" + "Token",
    ]

    private static func read(_ relative: String) throws -> SourceFile {
        let url = root.appendingPathComponent(relative)
        return SourceFile(path: relative, text: try String(contentsOf: url, encoding: .utf8))
    }

    private static func sources() throws -> [SourceFile] {
        let directory = root.appendingPathComponent(cliDirectory, isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
        return try names.map { try read(cliDirectory + "/" + $0) }
    }

    private static func holders(of needle: String, in files: [SourceFile]) -> [String] {
        files.filter { $0.text.contains(needle) }.map(\.path)
    }

    private static func offenses(_ file: SourceFile) -> [String] {
        forbidden.filter { file.text.contains($0) }.map { "[\(file.path) 의 \($0)]" }
    }

    @Test func targetFilesExistAndWereRead() throws {
        #expect(!(try Self.read(Self.cliEntry)).text.isEmpty)
        #expect(!(try Self.read(Self.compositionRoot)).text.isEmpty)
        let paths = Set(try Self.sources().map(\.path))
        #expect(paths.isSuperset(of: [Self.cliEntry, Self.compositionRoot, Self.cliDirectory + "/UsageCommands.swift"]),
                "스캔 배선이 끊겼다: \(paths.sorted())")
    }

    @Test func tokenNameLivesOnlyInTheCLIEntry() throws {
        #expect(Self.holders(of: Self.tokenName, in: try Self.sources()) == [Self.cliEntry])
    }

    @Test func compositionRootCarriesNoKeychainName() throws {
        let found = Self.offenses(try Self.read(Self.compositionRoot))
        #expect(found.isEmpty, "합성 루트가 금지된 이름을 담고 있다: \(found.joined(separator: ", "))")
    }

    /// 검사기 자신이 공허하지 않다 — 금지 낱말과 토큰 이름을 실제로 잡는다.
    @Test func scannerCatchesEachName() {
        for word in Self.forbidden {
            #expect(!Self.offenses(SourceFile(path: "probe", text: "let x = \(word)")).isEmpty, "\(word)")
        }
        let probe = [SourceFile(path: "a", text: "environment[\"\(Self.tokenName)\"]"), SourceFile(path: "b", text: "none")]
        #expect(Self.holders(of: Self.tokenName, in: probe) == ["a"])
    }
}
