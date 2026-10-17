import Testing
import Foundation

/// `publish-agent` 의 CLI 쪽 이름 경계.
///
/// 실행 타깃은 시험 타깃이 닿지 않으므로 소스로 본다. 토큰 변수는 조립 지점 한 곳에서만 이름으로 읽히고,
/// 키체인 이름은 판정기 조립 파일 한 곳에만 있으며, 발행 합성 루트는 그 이름을 담지 않는다. 대상 파일이
/// 없으면 실패한다.
@Suite struct PublishAgentCLIInvariantTests {
    private struct SourceFile {
        let path: String
        let text: String
    }

    private static let root = packageRootDirectory()
    private static let cliDirectory = "Sources/cc-lane"
    private static let feedDirectory = "Sources/CCLaneKit/LoginFeed"
    private static let cliEntry = cliDirectory + "/CCLaneCLI.swift"
    private static let compositionRoot = cliDirectory + "/PublishAgentCommands.swift"
    private static let assembly = cliDirectory + "/LoginJudgeAssembly.swift"

    /// 조각으로 조립한다 — 이 파일 자신이 걸리지 않게.
    private static let tokenName = "CC_LANE_" + "PUBLISH_AGENT_TOKEN"
    private static let keychainWords = ["Sec" + "Item", "Key" + "chain", "kSec" + "Class", "import " + "Security"]
    private static let judgesName = "Login" + "Judges"
    private static let production = judgesName + ".production("
    private static let defaultPath = "default" + "KeychainPath"
    private static let loginKeychainFile = "login." + "keychain-db"
    private static let borrowWiring = ["Borrow" + "Wiring", "Keychain" + "BorrowMechanism"]
    private static let otherKeychainUsers = ["Keychain" + "Stores", "SecurityCLI" + "Keychain"] + borrowWiring
    private static let compositionForbidden =
        keychainWords + ["access" + "Token", "refresh" + "Token", judgesName] + borrowWiring
    private static let environmentNames = ["\"" + "USER" + "\"", "CFNETWORK_" + "DIAGNOSTICS"]
    private static let unsetenvCall = "unset" + "env("
    private static let execvCall = "ex" + "ecv("

    private static func read(_ relative: String) throws -> SourceFile {
        let url = root.appendingPathComponent(relative)
        return SourceFile(path: relative, text: try String(contentsOf: url, encoding: .utf8))
    }

    private static func sources(in directory: String = cliDirectory) throws -> [SourceFile] {
        let url = root.appendingPathComponent(directory, isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
        return try names.map { try read(directory + "/" + $0) }
    }

    private static func holders(of needle: String, in files: [SourceFile]) -> [String] {
        files.filter { $0.text.contains(needle) }.map(\.path)
    }

    private static func offenses(_ file: SourceFile, _ words: [String]) -> [String] {
        words.filter { file.text.contains($0) }.map { "[\(file.path) 의 \($0)]" }
    }

    private static func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// 문자열 리터럴과 주석을 지운 코드. 여러 줄 문자열·이스케이프·블록 주석을 건너뛴다.
    private static func code(_ text: String) -> String {
        let characters = Array(text)
        var output = ""
        var index = 0
        func starts(_ prefix: String, at position: Int) -> Bool {
            let needle = Array(prefix)
            guard position + needle.count <= characters.count else { return false }
            return Array(characters[position..<position + needle.count]) == needle
        }
        while index < characters.count {
            if starts("//", at: index) {
                while index < characters.count, characters[index] != "\n" { index += 1 }
            } else if starts("/*", at: index) {
                index += 2
                while index < characters.count, !starts("*/", at: index) { index += 1 }
                index += 2
            } else if starts("\"\"\"", at: index) {
                index += 3
                while index < characters.count, !starts("\"\"\"", at: index) {
                    index += characters[index] == "\\" ? 2 : 1
                }
                index += 3
                output += "\"\""
            } else if characters[index] == "\"" {
                index += 1
                while index < characters.count, characters[index] != "\"", characters[index] != "\n" {
                    index += characters[index] == "\\" ? 2 : 1
                }
                index += 1
                output += "\"\""
            } else {
                output.append(characters[index])
                index += 1
            }
        }
        return output
    }

    /// `case "publish-agent":` 부터 다음 `default:` 앞까지.
    private static func publishAgentBranch(_ text: String) -> Substring? {
        guard let start = text.range(of: "case \"publish-agent\":") else { return nil }
        let end = text.range(of: "default:", range: start.upperBound..<text.endIndex)?.lowerBound ?? text.endIndex
        return text[start.upperBound..<end]
    }

    /// 분기 안에서 각 표지가 처음 나오는 자리. 없으면 nil.
    private static func positions(_ markers: [String], in branch: Substring) -> [String.Index]? {
        var found: [String.Index] = []
        for marker in markers {
            guard let hit = branch.range(of: marker) else { return nil }
            found.append(hit.lowerBound)
        }
        return found
    }

    /// O7 블록은 `["run"]` 조건 아래에서 지우기 → 재실행 순으로 서고, 환경 읽기와 동사 실행보다 앞선다.
    private static let o7Order = ["== [\"run\"]", unsetenvCall, execvCall, "ProcessInfo.processInfo.environment",
                                  "PublishAgentCommands.run("]

    private static func o7BlockLeads(_ text: String) -> Bool {
        guard let branch = publishAgentBranch(text), let found = positions(o7Order, in: branch) else { return false }
        return zip(found, found.dropFirst()).allSatisfy { $0 < $1 }
    }

    // MARK: - 스캔 배선

    @Test func targetFilesExistAndWereRead() throws {
        for path in [Self.cliEntry, Self.compositionRoot, Self.assembly] {
            #expect(!(try Self.read(path)).text.isEmpty, "\(path)")
        }
        let paths = Set(try Self.sources().map(\.path))
        #expect(paths.isSuperset(of: [Self.cliEntry, Self.compositionRoot, Self.assembly,
                                      Self.cliDirectory + "/UsageCommands.swift",
                                      Self.cliDirectory + "/LendingCommands.swift"]),
                "스캔 배선이 끊겼다: \(paths.sorted())")
        #expect(!(try Self.sources(in: Self.feedDirectory)).isEmpty)
    }

    // MARK: - 토큰과 환경 이름

    @Test func tokenNameLivesOnlyInTheCLIEntry() throws {
        #expect(Self.holders(of: Self.tokenName, in: try Self.sources()) == [Self.cliEntry])
    }

    @Test func userAndDiagnosticsNamesLiveOnlyInTheCLIEntry() throws {
        let sources = try Self.sources()
        for name in Self.environmentNames {
            #expect(Self.holders(of: name, in: sources) == [Self.cliEntry], "\(name)")
        }
    }

    // MARK: - 키체인 이름의 자리

    @Test func keychainNamesLiveOnlyInTheAssemblyFile() throws {
        let sources = try Self.sources()
        for word in Self.keychainWords + [Self.judgesName, Self.defaultPath] {
            let holders = Self.holders(of: word, in: sources)
            #expect(holders.allSatisfy { $0 == Self.assembly }, "\(word): \(holders)")
        }
        #expect(Self.holders(of: Self.judgesName, in: sources) == [Self.assembly])
        #expect(Self.holders(of: Self.defaultPath, in: sources) == [Self.assembly])
    }

    @Test func productionEntryIsCalledExactlyOnce() throws {
        let counts = try Self.sources().map { Self.occurrences(of: Self.production, in: $0.text) }
        #expect(counts.reduce(0, +) == 1)
        #expect(Self.occurrences(of: Self.production, in: try Self.read(Self.assembly).text) == 1)
    }

    @Test func noSourceSpellsTheLoginKeychainFile() throws {
        let sources = try Self.sources() + Self.sources(in: Self.feedDirectory)
        #expect(Self.holders(of: Self.loginKeychainFile, in: sources).isEmpty)
    }

    @Test func assemblyCarriesNoOtherKeychainUser() throws {
        let found = Self.offenses(try Self.read(Self.assembly), Self.otherKeychainUsers)
        #expect(found.isEmpty, "조립 파일이 다른 키체인 사용자를 담고 있다: \(found.joined(separator: ", "))")
    }

    @Test func compositionRootCarriesNoKeychainName() throws {
        let found = Self.offenses(try Self.read(Self.compositionRoot), Self.compositionForbidden)
        #expect(found.isEmpty, "합성 루트가 금지된 이름을 담고 있다: \(found.joined(separator: ", "))")
    }

    // MARK: - 기동 전 검사

    @Test func o7BlockIsTheFirstActOfTheRunBranch() throws {
        #expect(Self.o7BlockLeads(try Self.read(Self.cliEntry).text))
    }

    @Test func unsetenvIsCalledOnlyInTheO7Block() throws {
        let calls = try Self.sources().map { ($0.path, Self.occurrences(of: Self.unsetenvCall, in: Self.code($0.text))) }
            .filter { $0.1 > 0 }
        #expect(calls.map(\.0) == [Self.cliEntry] && calls.map(\.1) == [1], "\(calls)")
        // 처방 문자열 속 낱말은 호출이 아니다 — 지운 코드에는 없고 원문에는 있다.
        let root = try Self.read(Self.compositionRoot)
        #expect(root.text.contains("launchctl " + Self.unsetenvCall.dropLast()))
        #expect(Self.occurrences(of: Self.unsetenvCall, in: Self.code(root.text)) == 0)
    }

    // MARK: - 사용법 문구

    @Test func usageTextStatesTheResidentExitMeaning() throws {
        let text = try Self.read(Self.compositionRoot).text
        #expect(text.contains("계획된 수명 종료에 0"))
        #expect(text.contains("수명 잠금 실패와 감시견"))
        #expect(text.contains("종료 코드를 실행 줄에 남긴다"))
        #expect(!text.contains("usage publish 의 종료 코드를 그대로"))
    }

    // MARK: - 검사기 공허성

    /// 검사기 자신이 공허하지 않다 — 금지 낱말과 토큰 이름을 실제로 잡는다.
    @Test func scannerCatchesEachName() {
        for word in Self.compositionForbidden + Self.otherKeychainUsers {
            #expect(!Self.offenses(SourceFile(path: "probe", text: "let x = \(word)"), [word]).isEmpty, "\(word)")
        }
        let probe = [SourceFile(path: "a", text: "environment[\"\(Self.tokenName)\"]"), SourceFile(path: "b", text: "none")]
        #expect(Self.holders(of: Self.tokenName, in: probe) == ["a"])
        #expect(Self.occurrences(of: Self.production, in: "\(Self.production)a) \(Self.production)b)") == 2)
    }

    @Test func codeStripperSeparatesCallsFromTextAndComments() {
        let call = Self.unsetenvCall
        #expect(Self.occurrences(of: call, in: Self.code("_ = \(call)\"A\")")) == 1)
        #expect(Self.occurrences(of: call, in: Self.code("let s = \"launchctl \(call)x\"")) == 0)
        #expect(Self.occurrences(of: call, in: Self.code("let s = \"a\\\" \(call)\"")) == 0)
        #expect(Self.occurrences(of: call, in: Self.code("// \(call)\n/* \(call) */")) == 0)
        #expect(Self.occurrences(of: call, in: Self.code("let s = \"\"\"\n\(call)\n\"\"\"\n\(call)\"B\")")) == 1)
    }

    @Test func o7OrderCheckRejectsMisplacedBlocks() {
        let good = """
            case "publish-agent":
                if rest == ["run"] { \(Self.unsetenvCall)"V"); \(Self.execvCall)p, a) }
                let environment = ProcessInfo.processInfo.environment
                code = PublishAgentCommands.run(rest)
            default:
            """
        #expect(Self.o7BlockLeads(good))
        let late = """
            case "publish-agent":
                let environment = ProcessInfo.processInfo.environment
                if rest == ["run"] { \(Self.unsetenvCall)"V"); \(Self.execvCall)p, a) }
                code = PublishAgentCommands.run(rest)
            default:
            """
        #expect(!Self.o7BlockLeads(late))
        let missing = """
            case "publish-agent":
                let environment = ProcessInfo.processInfo.environment
                code = PublishAgentCommands.run(rest)
            default:
            """
        #expect(!Self.o7BlockLeads(missing))
        let elsewhere = """
            case "usage":
                if rest == ["run"] { \(Self.unsetenvCall)"V"); \(Self.execvCall)p, a) }
            case "publish-agent":
                let environment = ProcessInfo.processInfo.environment
                code = PublishAgentCommands.run(rest)
            default:
            """
        #expect(!Self.o7BlockLeads(elsewhere))
    }
}
