import Foundation
import Testing

/// 상주 발행 소스는 키체인·판정 근거·비밀·오류 값을 이름으로 부르지 않는다.
///
/// 판정기를 만드는 쪽은 실행 타깃의 조립 파일 하나이고, 이 디렉터리는 그것이 넘긴 판정 이음매와 닫힌
/// 토큰만 다룬다. carry 는 기록 형식과 복원 입구로만 만들고, 수명 잠금은 close-on-exec 으로 열며, 주기는
/// 숫자로 다시 적지 않는다. 사용량 파일의 `.claude.json` 판정 출처를 고르는 파일도 고정한다.
@Suite struct LoginFeedSourceInvariantTests {
    private struct SourceFile {
        let name: String
        let text: String
    }

    private static let root = packageRootDirectory()
    private static let feedDirectory = "Sources/CCLaneKit/LoginFeed"

    /// 스캔이 반드시 읽어야 하는 파일.
    private static let requiredFiles: Set<String> = [
        "LoginFeed.swift", "LoginFeedLedger.swift", "LoginFeedLoop.swift", "LoginFeedSchedule.swift",
        "LoginFeedSnapshot.swift", "LoginFeedLock.swift",
    ]

    /// 부분 문자열로 찾는 금지 낱말.
    private static let forbidden = [
        "Keychain", "SecItem", "import Security", "LoginJudges", ".verdict", "slotService", "Credentials-",
        "URL(fileURLWithPath", "print(", "\\(error)", "String(describing: error)", "KeychainStores",
        "SecurityCLIKeychain", "KeychainBorrowMechanism", "BorrowWiring", "LoginCarry(", "LoginReadSuspension(",
    ]

    /// 주기 정수 리터럴. 틱·간격·배치 마감·그 합은 어디서도, 수명·나이 창·감시견은 일정 파일 밖에서 적지
    /// 않는다.
    private static let periodLiterals: Set<String> = ["60", "120", "600", "720"]
    private static let scheduleLiterals: Set<String> = ["3600", "300", "180"]
    private static let scheduleFile = "LoginFeedSchedule.swift"

    /// `.claudeJSON` 을 쓰는 파일. 이 규칙만 Kit 과 실행 타깃 전체를 잰다.
    private static let claudeJSONFiles: Set<String> = ["UsageLogin.swift", "UsageCommands.swift"]

    private static func sources() throws -> [SourceFile] {
        let directory = root.appendingPathComponent(feedDirectory, isDirectory: true)
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
            .map { SourceFile(name: $0, text: try String(contentsOf: directory.appendingPathComponent($0),
                                                            encoding: .utf8)) }
    }

    private static func allSources() throws -> [SourceFile] {
        var found: [SourceFile] = []
        for top in ["Sources/CCLaneKit", "Sources/cc-lane"] {
            let directory = root.appendingPathComponent(top, isDirectory: true)
            let enumerator = try #require(FileManager.default.enumerator(atPath: directory.path))
            while let relative = enumerator.nextObject() as? String {
                guard relative.hasSuffix(".swift") else { continue }
                let url = directory.appendingPathComponent(relative)
                found.append(SourceFile(name: url.lastPathComponent, text: try String(contentsOf: url, encoding: .utf8)))
            }
        }
        return found
    }

    private static func offenses(_ file: SourceFile) -> [String] {
        forbidden.filter { file.text.contains($0) }.map { "[\(file.name) 의 \($0)]" }
    }

    /// 주석을 뺀 코드에서 정수 리터럴을 모은다. 앞뒤가 숫자·밑줄·점·영문자가 아닌 숫자열만 — `0o600` 과
    /// `1_000_000` 은 하나의 리터럴로 읽힌다.
    private static func integerLiterals(_ text: String) -> [String] {
        let code = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
            guard let comment = line.range(of: "//") else { return line }
            return line[..<comment.lowerBound]
        }.joined(separator: "\n")
        func joins(_ character: Character?) -> Bool {
            guard let character else { return false }
            return character.isLetter || character.isNumber || character == "_" || character == "."
        }
        var literals: [String] = []
        let characters = Array(code)
        var index = 0
        while index < characters.count {
            // 식별자·소수·`0o` 꼴의 한 토큰은 통째로 건너뛴다.
            guard joins(characters[index]) else {
                index += 1
                continue
            }
            let start = index
            while index < characters.count, joins(characters[index]) { index += 1 }
            let token = String(characters[start..<index])
            if token.first?.isNumber == true, token.allSatisfy({ $0.isNumber || $0 == "_" }) {
                literals.append(token.replacingOccurrences(of: "_", with: ""))
            }
        }
        return literals
    }

    private static func periodOffenses(_ file: SourceFile) -> [String] {
        let banned = file.name == scheduleFile ? periodLiterals : periodLiterals.union(scheduleLiterals)
        return integerLiterals(file.text).filter(banned.contains).map { "[\(file.name) 의 \($0)]" }
    }

    // MARK: - 스캔 배선

    @Test func everyFeedFileWasRead() throws {
        let sources = try Self.sources()
        let names = Set(sources.map(\.name))
        #expect(Self.requiredFiles.isSubset(of: names),
                "스캔이 읽지 못한 파일: \(Self.requiredFiles.subtracting(names).sorted())")
        #expect(sources.allSatisfy { !$0.text.isEmpty })
        let all = try Self.allSources()
        #expect(all.count > 100, "Kit 과 실행 타깃을 다 찾지 못했다: \(all.count)")
        #expect(Set(all.map(\.name)).isSuperset(of: names))
    }

    // MARK: - 금지 낱말

    @Test func feedSourcesCarryNoForbiddenName() throws {
        let found = try Self.sources().flatMap(Self.offenses)
        #expect(found.isEmpty, "상주 발행 소스가 금지된 이름을 담고 있다: \(found.joined(separator: ", "))")
    }

    @Test func scannerCatchesEachForbiddenName() {
        for word in Self.forbidden {
            #expect(!Self.offenses(SourceFile(name: "probe", text: "let x = \(word)")).isEmpty, "\(word)")
        }
        #expect(Self.offenses(SourceFile(name: "probe", text: "LoginCarry.restored LoginCarryRecord")).isEmpty)
    }

    // MARK: - 잠금

    @Test func lockOpensCloseOnExec() throws {
        let lock = try #require(try Self.sources().first { $0.name == "LoginFeedLock.swift" })
        let opens = lock.text.split(separator: "\n").filter { $0.contains("open(") && !$0.contains("//") }
        #expect(!opens.isEmpty)
        #expect(opens.allSatisfy { $0.contains("O_CLOEXEC") }, "\(opens)")
    }

    // MARK: - 주기 리터럴

    @Test func feedSourcesSpellNoPeriodLiteral() throws {
        let sources = try Self.sources()
        let found = sources.flatMap(Self.periodOffenses)
        #expect(found.isEmpty, "주기를 숫자로 다시 적었다: \(found.joined(separator: ", "))")
        // 일정 파일의 상수는 실제로 읽힌다 — 규칙이 빈 집합을 재지 않는다.
        let schedule = try #require(sources.first { $0.name == Self.scheduleFile })
        #expect(Set(Self.integerLiterals(schedule.text)).isSuperset(of: Self.scheduleLiterals))
    }

    @Test func periodScannerCatchesLiteralsAndSkipsLookalikes() {
        let probe = SourceFile(name: "probe", text: "let a = 60\nlet b = .seconds(600)\nlet c = 3600")
        #expect(Self.periodOffenses(probe) == ["[probe 의 60]", "[probe 의 600]", "[probe 의 3600]"])
        let schedule = SourceFile(name: Self.scheduleFile, text: "let a = 3600\nlet b = 720")
        #expect(Self.periodOffenses(schedule) == ["[\(Self.scheduleFile) 의 720]"])
        let lookalikes = SourceFile(name: "probe", text: "open(p, 0o600)\nlet x = 1_000_000\nlet y = 6.0\n// 60")
        #expect(Self.periodOffenses(lookalikes).isEmpty)
        #expect(Self.integerLiterals("let x = 1_200") == ["1200"])
    }

    // MARK: - .claudeJSON 출처

    @Test func onlyTheNamedFilesUseTheClaudeJSONSource() throws {
        let users = Set(try Self.allSources().filter { $0.text.contains(".claudeJSON") }.map(\.name))
        #expect(users == Self.claudeJSONFiles)
        #expect(!users.isEmpty)
    }
}
