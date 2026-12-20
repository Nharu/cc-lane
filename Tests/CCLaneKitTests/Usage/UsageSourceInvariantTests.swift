import Testing
import Foundation

/// 사용량 발행 소스는 키체인·판정기·프로세스 환경·자식 프로세스를 이름으로 부르지 않는다.
///
/// 발행은 `.claude.json`, 수집 상태 파일, 사람이 쓴 리셋권 기록만 읽는다. 판정은 비동기이고 발행 경로 밖에서 돌아야 하므로
/// 판정 결과는 스냅숏 값으로만 들어오고, 환경은 조립 지점이 읽어 주입한다. 이름이 소스에 나타나는 순간
/// 그 경계가 깨진 것이다.
///
/// 두 CLI 기록자의 `login` 은 상주 발행의 같은 스냅숏 함수에서 나온다 — 수동 발행은 원장 읽기 입구를,
/// 상주 동사는 루프 입구를 부르고, 그 스냅숏 함수를 부르는 곳은 그 두 입구뿐이다.
@Suite struct UsageSourceInvariantTests {
    private struct SourceFile {
        let name: String
        let text: String
    }

    private static let root = packageRootDirectory()
    private static let usageDirectory = "Sources/CCLaneKit/Usage"
    private static let commandFile = "Sources/cc-lane/UsageCommands.swift"
    private static let agentFile = "Sources/cc-lane/PublishAgentCommands.swift"
    private static let kitDirectory = "Sources/CCLaneKit"

    /// 조각으로 조립한다 — 이 파일 자신이 걸리지 않게.
    private static let claudeJSONSource = ".claude" + "JSON"
    private static let snapshotEntry = "LoginFeed" + ".snapshot("
    private static let loopEntry = "LoginFeed" + ".start("
    private static let snapshotFunction = "LoginFeedSnapshot" + ".source("
    private static let snapshotCallers: Set<String> = ["LoginFeed.swift", "LoginFeedLoop.swift"]

    private static func text(_ relative: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    /// Kit 의 모든 소스를 하위 디렉터리까지.
    private static func kitSources() throws -> [SourceFile] {
        let directory = root.appendingPathComponent(kitDirectory, isDirectory: true)
        let enumerator = try #require(FileManager.default.enumerator(atPath: directory.path))
        var found: [SourceFile] = []
        while let relative = enumerator.nextObject() as? String {
            guard relative.hasSuffix(".swift") else { continue }
            let url = directory.appendingPathComponent(relative)
            found.append(SourceFile(name: url.lastPathComponent, text: try String(contentsOf: url, encoding: .utf8)))
        }
        return found
    }

    /// 스캔이 반드시 읽어야 하는 파일. 하나라도 없으면 스캔 배선이 끊긴 것이다.
    private static let requiredUsageFiles: Set<String> = [
        "UsageLogin.swift", "UsagePublisher.swift", "BoundedFileRead.swift",
        "UsageHistory.swift", "WeeklyResetRecorder.swift", "RouteObserveLog.swift", "ObservationReport.swift",
        "WeeklyResetBackfill.swift",
    ]

    /// 부분 문자열로 찾는 금지 낱말.
    private static let forbidden = [
        "SecItem", "Keychain", "kSecClass", "import Security", "accessToken", "refreshToken", "Process(",
        "LoginJudges", "LoginCarry", "getenv", "ProcessInfo",
    ]
    /// 낱말 경계로 찾는 금지 낱말 — `LoginJudgment` 와 가른다.
    private static let forbiddenWords = ["LoginJudge"]

    private static func sources() throws -> [SourceFile] {
        let directory = root.appendingPathComponent(usageDirectory, isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
        var found = try names.map {
            SourceFile(name: $0, text: try String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8))
        }
        let command = root.appendingPathComponent(commandFile)
        found.append(SourceFile(name: command.lastPathComponent,
                                text: try String(contentsOf: command, encoding: .utf8)))
        return found
    }

    private static func offenses(_ file: SourceFile) -> [String] {
        var found = forbidden.filter { file.text.contains($0) }
        for word in forbiddenWords {
            var searchRange = file.text.startIndex..<file.text.endIndex
            while let hit = file.text.range(of: word, range: searchRange) {
                let before = hit.lowerBound == file.text.startIndex ? nil : file.text[file.text.index(before: hit.lowerBound)]
                let after = hit.upperBound == file.text.endIndex ? nil : file.text[hit.upperBound]
                if !isIdentifier(before) && !isIdentifier(after) {
                    found.append(word)
                    break
                }
                searchRange = hit.upperBound..<file.text.endIndex
            }
        }
        return found.map { "[\(file.name) 의 \($0)]" }
    }

    private static func isIdentifier(_ character: Character?) -> Bool {
        guard let character else { return false }
        return character.isLetter || character.isNumber || character == "_"
    }

    @Test func everyScannedFileWasRead() throws {
        let sources = try Self.sources()
        let names = Set(sources.map(\.name))
        #expect(Self.requiredUsageFiles.isSubset(of: names),
                "스캔이 읽지 못한 파일: \(Self.requiredUsageFiles.subtracting(names).sorted())")
        #expect(names.contains("UsageCommands.swift"))
        #expect(sources.count >= 11, "사용량 소스를 다 찾지 못했다 — 스캔 배선이 끊겼다: \(sources.count)")
        #expect(sources.allSatisfy { !$0.text.isEmpty })
    }

    @Test func usageSourcesCarryNoForbiddenName() throws {
        let found = try Self.sources().flatMap(Self.offenses)
        #expect(found.isEmpty, "사용량 소스가 금지된 이름을 담고 있다: \(found.joined(separator: ", "))")
    }

    /// 검사기 자신이 공허하지 않다 — 금지 낱말과 낱말 경계를 실제로 잡는다.
    @Test func scannerCatchesEachForbiddenName() {
        for word in Self.forbidden + Self.forbiddenWords {
            let file = SourceFile(name: "probe", text: "let x = \(word)")
            #expect(!Self.offenses(file).isEmpty, "\(word)")
        }
        #expect(Self.offenses(SourceFile(name: "probe", text: "LoginJudgment LoginJudged")).isEmpty)
    }

    // MARK: - 트래커 판독 없음

    /// 트래커 plist 를 읽는 경로가 제품 소스 어디에도 남지 않는다. 낱말은 조각으로 조립한다.
    private static let trackerNames = [
        "Tracker" + "Ingest", "tracker" + "Plist", "tracker" + "Defect", "tracker" + "_defect", "Hamed" + "Elfayome",
        "profiles" + "_v3", "978" + "_307_200", "978" + "307200",
    ]

    @Test func productSourcesCarryNoTrackerReading() throws {
        var found: [String] = []
        for directory in ["Sources/CCLaneKit", "Sources/cc-lane", "Sources/CCLaneApp"] {
            let base = Self.root.appendingPathComponent(directory, isDirectory: true)
            let enumerator = try #require(FileManager.default.enumerator(atPath: base.path))
            while let relative = enumerator.nextObject() as? String {
                guard relative.hasSuffix(".swift") else { continue }
                let text = try String(contentsOf: base.appendingPathComponent(relative), encoding: .utf8)
                found += Self.trackerNames.filter { text.contains($0) }.map { "[\(directory)/\(relative) 의 \($0)]" }
            }
        }
        #expect(found.isEmpty, "트래커 판독이 남았다: \(found.joined(separator: ", "))")
        let usage = Self.root.appendingPathComponent(Self.usageDirectory, isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: usage.appendingPathComponent("Tracker" + "Ingest.swift").path))
    }

    // MARK: - 레인 디렉터리 표

    /// 레인 디렉터리 표를 만드는 곳은 하나다. 자리마다 따로 만들면 한 자리가 `cci` 를 빠뜨려 수집과 발행이 같은
    /// 계정을 다른 위치로 읽는다.
    @Test func laneDirectoryTableIsBuiltInOnePlace() throws {
        let literal = "\".claude" + "-cci\""
        var holders: [String] = []
        for directory in ["Sources/CCLaneKit", "Sources/cc-lane", "Sources/CCLaneApp"] {
            let base = Self.root.appendingPathComponent(directory, isDirectory: true)
            let enumerator = try #require(FileManager.default.enumerator(atPath: base.path))
            while let relative = enumerator.nextObject() as? String {
                guard relative.hasSuffix(".swift") else { continue }
                let text = try String(contentsOf: base.appendingPathComponent(relative), encoding: .utf8)
                if text.contains(literal) { holders.append("\(directory)/\(relative)") }
            }
        }
        #expect(holders == ["Sources/CCLaneKit/Env/EngineEnv.swift"])
    }

    // MARK: - 같은 스냅숏 함수

    @Test func manualPublishWritesInJudgedMode() throws {
        #expect(!(try Self.text(Self.commandFile)).contains(Self.claudeJSONSource))
    }

    @Test func bothCLIWritersReachTheSameSnapshotFunction() throws {
        #expect(try Self.text(Self.commandFile).contains(Self.snapshotEntry))
        #expect(try Self.text(Self.agentFile).contains(Self.loopEntry))
        let kit = try Self.kitSources()
        #expect(kit.count > 100, "Kit 소스를 다 찾지 못했다: \(kit.count)")
        let callers = Set(kit.filter { $0.text.contains(Self.snapshotFunction) }.map(\.name))
        #expect(callers == Self.snapshotCallers)
        // 두 입구가 실제로 그 함수를 부른다 — 입구 이름만 맞고 다른 출처를 고르는 배선을 가른다.
        let feed = try #require(kit.first { $0.name == "LoginFeed.swift" })
        #expect(feed.text.contains("static func snapshot(") && feed.text.contains("static func start("))
    }
}
