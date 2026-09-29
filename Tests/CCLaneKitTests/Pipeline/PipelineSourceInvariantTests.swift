import Testing
import Foundation
@testable import CCLaneKit

/// 「fork 없이」의 기계적 강제. 센서스 소스가 프로세스를 만들지 않고, 닫힌 분기를 포괄 절로 접지
/// 않으며, 커널·파일 시스템 호출을 한 파일에 가두는지를 텍스트로 잰다.
///
/// 주석만 있는 줄은 건너뛴다 — 산문이 금지 단어를 말하는 것은 코드가 아니다. 코드 뒤에 붙은
/// 주석은 건너뛰지 않으므로 그런 줄은 여전히 검사된다. 술어가 스스로 맞는지는
/// `bansFireOnSamplesAndNotOnLegitimateNames` 가 양성·음성 표본으로 잰다.
@Suite struct PipelineSourceInvariantTests {
    static let bannedIdentifiers: Set<String> = [
        "Process", "NSTask", "fork", "vfork", "popen", "kill", "killpg", "environ",
        "ChildProcessSpawning", "BoundChildSpawner", "ProcessGroupSpawner", "SecuritySpawn", "SecuritySpawner",
    ]
    static let bannedTokenPrefixes = ["posix_spawn", "execl", "execv"]
    static let bannedCalls = ["system("]
    static let confinedCalls = ["sysctl(", "proc_pidpath(", "realpath(", "getuid("]
    static let confinementFile = "DarwinProcessTable.swift"

    private var pipelineDirectory: URL {
        packageRootDirectory()
            .appendingPathComponent("Sources")
            .appendingPathComponent("CCLaneKit")
            .appendingPathComponent("Pipeline")
    }

    private func pipelineSources() throws -> [(name: String, text: String)] {
        try FileManager.default.contentsOfDirectory(at: pipelineDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    // MARK: - 술어

    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_")
    }

    /// 주석만 있는 줄이 아닌 줄과 그 줄 번호.
    static func codeLines(_ text: String) -> [(number: Int, line: String)] {
        text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().compactMap { index, line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? nil : (index + 1, String(line))
        }
    }

    /// 식별자 문자의 최대 연속.
    static func tokens(_ line: String) -> [Substring] {
        var result: [Substring] = []
        var start: String.Index?
        for index in line.indices {
            if isIdentifierCharacter(line[index]) {
                if start == nil { start = index }
            } else if let begin = start {
                result.append(line[begin..<index])
                start = nil
            }
        }
        if let begin = start { result.append(line[begin...]) }
        return result
    }

    /// `needle` 이 식별자 경계에서 시작하는 출현이 있는가.
    static func containsAtBoundary(_ line: String, _ needle: String) -> Bool {
        var searchStart = line.startIndex
        while let range = line.range(of: needle, range: searchStart..<line.endIndex) {
            if range.lowerBound == line.startIndex || !isIdentifierCharacter(line[line.index(before: range.lowerBound)]) {
                return true
            }
            searchStart = line.index(after: range.lowerBound)
        }
        return false
    }

    /// 프로세스를 만들거나 신호를 보내는 표면.
    static func startsProcess(_ line: String) -> Bool {
        for token in tokens(line) {
            if bannedIdentifiers.contains(String(token)) { return true }
            if bannedTokenPrefixes.contains(where: { token.hasPrefix($0) }) { return true }
        }
        return bannedCalls.contains { containsAtBoundary(line, $0) }
    }

    /// 포괄 분기: `default:`, `@unknown default`, `case _:`, `case let x:`/`case var x:`.
    static func isCatchAll(_ line: String) -> Bool {
        let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        let collapsed = words.joined(separator: " ")
        if collapsed.contains("@unknown default") { return true }
        // 다듬은 줄의 시작에서만 잡는다. 줄 가운데의 `default:` 는 사전 첨자 라벨
        // (`[key, default: []]`)이고 분기가 아니다.
        if collapsed.hasPrefix("default:") || collapsed.hasPrefix("default :") { return true }
        if collapsed.hasPrefix("case _:") || collapsed.hasPrefix("case _ :") { return true }
        for binder in ["case let ", "case var "] where collapsed.hasPrefix(binder) {
            let rest = collapsed.dropFirst(binder.count)
            let name = rest.prefix(while: isIdentifierCharacter)
            let tail = rest.dropFirst(name.count).drop { $0 == " " }
            if !name.isEmpty, tail.first == ":" { return true }
        }
        return false
    }

    /// 한정 파일 밖의 커널·파일 시스템 호출.
    static func escapesConfinement(file: String, _ line: String) -> Bool {
        file != confinementFile && confinedCalls.contains { containsAtBoundary(line, $0) }
    }

    /// 파일 하나에서 술어가 걸린 줄.
    static func violations(file: String, text: String) -> [String] {
        codeLines(text).compactMap { number, line in
            let hit = startsProcess(line) || isCatchAll(line) || escapesConfinement(file: file, line)
            return hit ? "\(file):\(number)" : nil
        }
    }

    // MARK: - 실제 파일

    /// 경로가 빗나가면 아래 검사가 아무것도 읽지 않고 통과한다. 그래서 먼저 파일 수를 잰다.
    @Test func pipelineSourcesAreReachableFromTests() throws {
        let files = try pipelineSources()
        #expect(files.count >= 6, "센서스 소스를 찾지 못했다 — 경로 유도가 빗나갔다: \(pipelineDirectory.path)")
        #expect(files.contains { $0.name == Self.confinementFile })
    }

    @Test func pipelineStartsNoProcess() throws {
        var offenders: [String] = []
        for (name, text) in try pipelineSources() {
            for (number, line) in Self.codeLines(text) where Self.startsProcess(line) {
                offenders.append("\(name):\(number)")
            }
        }
        #expect(offenders.isEmpty, "센서스 소스가 프로세스 생성·신호 표면을 쓴다: \(offenders)")
    }

    @Test func pipelineSwitchesHaveNoCatchAll() throws {
        var offenders: [String] = []
        for (name, text) in try pipelineSources() {
            for (number, line) in Self.codeLines(text) where Self.isCatchAll(line) {
                offenders.append("\(name):\(number)")
            }
        }
        #expect(offenders.isEmpty, "센서스 소스에 포괄 분기가 있다 — 새 케이스가 조용히 접힌다: \(offenders)")
    }

    @Test func syscallsAreConfinedToDarwinProcessTable() throws {
        var offenders: [String] = []
        for (name, text) in try pipelineSources() {
            for (number, line) in Self.codeLines(text) where Self.escapesConfinement(file: name, line) {
                offenders.append("\(name):\(number)")
            }
        }
        #expect(offenders.isEmpty, "\(Self.confinementFile) 밖에서 시스템 호출을 부른다: \(offenders)")
    }

    // MARK: - 술어 자기 시험

    /// 정당한 이름 가운데 금지 토큰을 대소문자 무시 부분 문자열로 품은 것. 고정 목록에 더해 실제
    /// 소스에서 그런 식별자를 모두 모아 음성 표본으로 쓴다 — 새 이름이 생기면 저절로 표본이 된다.
    private func legitimateNamesContainingBannedTokens() throws -> Set<String> {
        let needles = (Self.bannedIdentifiers.map { $0.lowercased() } + Self.bannedTokenPrefixes + ["system"])
        var names: Set<String> = []
        for (_, text) in try pipelineSources() {
            for (_, line) in Self.codeLines(text) {
                for token in Self.tokens(line) {
                    let lowered = token.lowercased()
                    if needles.contains(where: { lowered.contains($0) }) { names.insert(String(token)) }
                }
            }
        }
        return names
    }

    @Test func bansFireOnSamplesAndNotOnLegitimateNames() throws {
        let fixedNegatives = [
            "ProcessTableSource", "ProcessTableEntry", "ProcessStartTime", "DarwinProcessTable", "UndeterminedProcess",
            "processTableUnreadable", "environmentHidden", "environmentDenied", "execPath", "RealpathResolver",
            "case .defaulted:", "case process(UndeterminedProcess)", "/// fork 없이 읽는다",
            "groups[key, default: [:]][spelling, default: []].append(pid)",
        ]
        let derived = try legitimateNamesContainingBannedTokens()
        #expect(!derived.isEmpty, "실제 소스에서 뽑은 음성 표본이 없다 — 표본 유도가 빗나갔다")
        for sample in fixedNegatives + derived.sorted() {
            #expect(Self.violations(file: "Sample.swift", text: sample).isEmpty, "정당한 이름에 걸렸다: \(sample)")
        }

        let positives = [
            "let task = Process()", "let task = NSTask()", "let pid = fork()", "let pid = vfork()",
            "let pipe = popen(command, \"r\")", "kill(pid, 9)", "killpg(group, 9)", "let table = environ",
            "let spawner: any ChildProcessSpawning", "let spawner = BoundChildSpawner()",
            "let spawner = ProcessGroupSpawner()", "SecuritySpawn.run()", "let spawner = SecuritySpawner()",
            "posix_spawn(&pid, path, nil, nil, argv, envp)", "posix_spawnp(&pid, name, nil, nil, argv, envp)",
            "execl(path, arg, nil)", "execve(path, argv, envp)", "execvp(name, argv)", "_ = system(\"ls\")",
            "let x = 1 // fork",
            "default:", "    default: break", "@unknown default:", "case _:", "case let other:", "case var other :",
        ]
        for sample in positives {
            #expect(!Self.violations(file: "Sample.swift", text: sample).isEmpty, "금지 표본이 통과했다: \(sample)")
        }

        for call in Self.confinedCalls {
            let line = "let result = \(call)argument)"
            #expect(Self.escapesConfinement(file: "Other.swift", line), "한정 밖 호출이 통과했다: \(call)")
            #expect(!Self.escapesConfinement(file: Self.confinementFile, line), "한정 파일 안의 호출에 걸렸다: \(call)")
        }
        #expect(Self.violations(file: "Other.swift", text: "/// 묶기 열쇠는 Darwin realpath(3) 이다").isEmpty,
                "주석만 있는 줄에 걸렸다")
    }
}
