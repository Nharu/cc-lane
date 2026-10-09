import Testing
import Foundation

/// 정책·스케줄러·watchdog 소스는 프로세스를 띄우지 않고, 네트워크와 키체인에 닿지 않는다.
///
/// 유휴 경로의 비용이 파일 읽기와 센서스뿐이라는 것은 이 세 디렉터리에 그런 API 가 없다는 데 기댄다.
/// 조립 파일 하나만 예외다 — 키체인 저장소와 차용 메커니즘을 만들려면 스포너와 키체인 타입을 이름으로 불러야 한다.
@Suite struct SchedulerSourceInvariantTests {
    private struct SourceFile {
        let path: String
        let text: String
    }

    private static let root = packageRootDirectory()
    private static let directories = ["Sources/CCLaneKit/Policy", "Sources/CCLaneKit/Scheduler",
                                      "Sources/CCLaneKit/Watchdog"]

    /// 금지 목록. 프로세스 기동·fork, 네트워크, 키체인.
    static let forbidden = ["SecuritySpawn", "ProcessGroupSpawner", "posix_spawn", "Process(", "URLSession",
                            "KeychainStore", "SecItem"]

    /// 면제는 조립 파일 하나뿐이다.
    static let exempt: Set<String> = ["Sources/CCLaneKit/Scheduler/InteractiveLaneRuntime.swift"]

    /// 스캔이 반드시 읽어야 하는 파일. 하나라도 없으면 스캔 배선이 끊긴 것이다.
    private static let requiredFiles: Set<String> = [
        "Sources/CCLaneKit/Policy/PolicyTypes.swift",
        "Sources/CCLaneKit/Policy/InteractiveSwapPolicy.swift",
        "Sources/CCLaneKit/Scheduler/InteractiveScheduler.swift",
        "Sources/CCLaneKit/Scheduler/InteractiveLaneRuntime.swift",
        "Sources/CCLaneKit/Scheduler/SchedulerFactsGatherer.swift",
        "Sources/CCLaneKit/Watchdog/InteractiveWatchdog.swift",
    ]

    private static func sources() throws -> [SourceFile] {
        try directories.flatMap { directory -> [SourceFile] in
            let url = root.appendingPathComponent(directory, isDirectory: true)
            return try FileManager.default.contentsOfDirectory(atPath: url.path)
                .filter { $0.hasSuffix(".swift") }
                .sorted()
                .map { name in
                    SourceFile(path: "\(directory)/\(name)",
                               text: try String(contentsOf: url.appendingPathComponent(name), encoding: .utf8))
                }
        }
    }

    /// 금지어마다 앞에 식별자 글자가 붙지 않은 출현만 건다. 붙은 것까지 걸면 fault 경우
    /// `.lockHeldByOtherProcess(` 가 `Process(` 로 읽힌다.
    private static let wordPatterns: [(String, NSRegularExpression)] = forbidden.map { word in
        do {
            return (word, try NSRegularExpression(
                pattern: "(^|[^A-Za-z0-9_])" + NSRegularExpression.escapedPattern(for: word)))
        } catch {
            fatalError("금지어 패턴을 컴파일하지 못했다: \(error)")
        }
    }

    /// 적중한 `(금지어, 줄 번호)`. 주석 줄도 검사한다 — 주석이라고 면제하면 검사기가 문맥을 해석해야 한다.
    static func hits(in text: String) -> [(String, Int)] {
        text.components(separatedBy: "\n").enumerated().flatMap { index, line in
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            return wordPatterns.filter { $0.1.firstMatch(in: line, range: range) != nil }.map { ($0.0, index + 1) }
        }
    }

    private static let literalInterval: NSRegularExpression = {
        do {
            return try NSRegularExpression(pattern: #"publishIntervalSeconds:[[:space:]]*[-+]?[0-9.]"#)
        } catch {
            fatalError("패턴을 컴파일하지 못했다: \(error)")
        }
    }()

    @Test func everyScannedFileWasRead() throws {
        let sources = try Self.sources()
        let paths = Set(sources.map(\.path))
        #expect(Self.requiredFiles.isSubset(of: paths),
                "스캔이 읽지 못한 파일: \(Self.requiredFiles.subtracting(paths).sorted())")
        #expect(Self.exempt.isSubset(of: paths), "면제 파일이 스캔 범위에 없다")
        #expect(sources.allSatisfy { !$0.text.isEmpty })
    }

    @Test func forbiddenAPIsAppearOnlyInTheExemptFile() throws {
        let found = try Self.sources()
            .filter { !Self.exempt.contains($0.path) }
            .flatMap { file in Self.hits(in: file.text).map { "\(file.path):\($0.1) \($0.0)" } }
        #expect(found.isEmpty, "금지된 API: \(found.joined(separator: ", "))")
    }

    /// 면제 집합은 정확히 조립 파일 하나이고, 그 파일은 실제로 면제가 필요하다 — 낡은 면제가 남지 않는다.
    @Test func exemptionIsExactlyTheAssemblyFile() throws {
        #expect(Self.exempt == ["Sources/CCLaneKit/Scheduler/InteractiveLaneRuntime.swift"])
        let needing = Set(try Self.sources().filter { !Self.hits(in: $0.text).isEmpty }.map(\.path))
        #expect(needing == Self.exempt)
    }

    @Test func noPublishIntervalLiteral() throws {
        let found = try Self.sources().flatMap { file in
            file.text.components(separatedBy: "\n").enumerated().compactMap { index, line -> String? in
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                return Self.literalInterval.firstMatch(in: line, range: range) == nil ? nil : "\(file.path):\(index + 1)"
            }
        }
        #expect(found.isEmpty, "발행 주기 숫자 리터럴: \(found.joined(separator: ", "))")
    }

    /// 조립 파일의 주석 아닌 줄들.
    private static func assemblyCodeLines() throws -> [String] {
        let path = "Sources/CCLaneKit/Scheduler/InteractiveLaneRuntime.swift"
        let file = try #require(try sources().first { $0.path == path })
        return file.text.components(separatedBy: "\n").filter {
            !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//")
        }
    }

    /// 조립은 조정자를 직접 만들지 않고 운영 팩토리를 부른다. `Sources/` 에서 조정자를 만드는 자리는
    /// `BorrowAssembly.swift` 하나다.
    @Test func assemblyBuildsTheCoordinatorThroughTheProductionFactory() throws {
        let lines = try Self.assemblyCodeLines()
        #expect(!lines.contains { $0.contains("MutationCoordinator(") })
        #expect(lines.contains { $0.contains("MutationCoordinator.production(") })
    }

    /// 조립은 사용량 발행자를 만들지 않는다. LaunchAgent 가 `usage.json` 의 유일한 기록자다.
    @Test func assemblyDoesNotBuildAUsagePublisher() throws {
        let lines = try Self.assemblyCodeLines()
        #expect(!lines.contains { $0.contains("UsagePublisher(") })
    }

    /// 검사기 자신. 허용 표본은 0건, 금지 표본은 모두 적중한다.
    @Test func scannerPassesAllowedSamplesAndCatchesForbiddenOnes() {
        let allowed = [
            "let census = DirLivenessCensus(accountHome: accountHome)",
            "case .present(let writtenAt, let interval, _):",
            "process.liveness(of: members)",
            "case .lockHeldByOtherProcess(let contention):",
        ]
        #expect(Self.hits(in: allowed.joined(separator: "\n")).isEmpty)
        for word in Self.forbidden {
            #expect(Self.hits(in: "let x = \(word)").map(\.0) == [word], "\(word)")
            #expect(Self.hits(in: word).map(\.0) == [word], "줄 머리의 \(word)")
        }
        let range = { (line: String) in NSRange(line.startIndex..<line.endIndex, in: line) }
        let literal = "usage: .present(writtenAtEpoch: w, publishIntervalSeconds: 60, accounts: [])"
        let named = "usage: .present(writtenAtEpoch: w, publishIntervalSeconds: interval, accounts: [])"
        #expect(Self.literalInterval.firstMatch(in: literal, range: range(literal)) != nil)
        #expect(Self.literalInterval.firstMatch(in: named, range: range(named)) == nil)
    }
}
