import Testing
import Foundation
@testable import CCLaneKit

/// 주기는 Kit 의 상수 하나다.
///
/// plist 의 `StartInterval`, 발행기가 봉투에 싣는 `publish_interval_s`, 봉투 확인이 같은 값을 읽어야
/// 판독기의 낡음 판정이 깜박이지 않는다. 그래서 값이 맞는지와 함께, 값을 정수 리터럴로 적는 곳이 그
/// 상수 정의 한 곳뿐인지를 소스로 본다.
@Suite struct PublishScheduleTests {
    private let trash = FixtureTrash()

    // MARK: 주기 고정

    @Test func startIntervalEnvelopeAndCheckShareTheConstant() throws {
        let fixture = try RunnerFixture(trash: trash)
        let interval = PublishSchedule.intervalSeconds

        let spec = try fixture.spec(interval: interval)
        let object = try PropertyListSerialization.propertyList(from: spec.render(), options: [], format: nil)
        let root = try #require(object as? [String: Any])
        #expect((root["StartInterval"] as? NSNumber)?.int64Value == interval)

        // 기본값이 리터럴이라 생략하면 상수가 바뀌어도 통과하므로 상수를 명시해 넘긴다.
        _ = try fixture.usage.publisher(interval: interval).publishOnce(now: RunnerFixture.now)
        let bytes = try #require(try fixture.usage.usageBytes())
        let document = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect((document["publish_interval_s"] as? NSNumber)?.int64Value == interval)

        let failures = UsageEnvelopeCheck.check(file: fixture.usage.usageFile, expectedInterval: interval,
                                                ownerUid: getuid(), now: RunnerFixture.nowEpoch, mode: .status)
        #expect(failures.isEmpty, "\(failures.map(\.message))")
    }

    // MARK: 주기 출처 불변식

    private struct SourceFile {
        let path: String
        let text: String
    }

    private static let root = packageRootDirectory()
    private static let sourcesDirectory = "Sources"
    private static let scheduleOwner = "Sources/CCLaneKit/Runner/PublishSchedule.swift"
    private static let definitionLine = "static let intervalSeconds: Int64 = \(PublishSchedule.intervalSeconds)"

    /// (가) `publishIntervalSeconds` 선언이 선택적 타입 표기 뒤 `=` 로 숫자 리터럴을 받는 꼴.
    private static let literalDeclaration = "publishIntervalSeconds[ \\t]*(:[ \\t]*[A-Za-z0-9_.]+[ \\t]*)?=(?!=)[ \\t]*-?[0-9]"
    /// (나) 인자 자리 `publishIntervalSeconds:` 뒤에 숫자 리터럴이 오는 꼴.
    private static let literalArgument = "publishIntervalSeconds[ \\t]*:[ \\t]*-?[0-9]"

    private static func sources() throws -> [SourceFile] {
        let directory = root.appendingPathComponent(sourcesDirectory, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(atPath: directory.path) else { return [] }
        var found: [SourceFile] = []
        for case let name as String in enumerator where name.hasSuffix(".swift") {
            let url = directory.appendingPathComponent(name)
            found.append(SourceFile(path: sourcesDirectory + "/" + name,
                                    text: try String(contentsOf: url, encoding: .utf8)))
        }
        return found.sorted { $0.path < $1.path }
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            Issue.record("정규식이 잘못됐다: \(pattern)")
            return false
        }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func literalPeriods(_ file: SourceFile) -> [String] {
        file.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().compactMap { index, line in
            let text = String(line)
            guard matches(literalDeclaration, in: text) || matches(literalArgument, in: text) else { return nil }
            return "\(file.path):\(index + 1)"
        }
    }

    @Test func everyScannedFileWasRead() throws {
        let files = try Self.sources()
        let paths = Set(files.map(\.path))
        #expect(paths.contains("Sources/cc-lane/UsageCommands.swift"), "스캔이 LF 동사 파일을 읽지 못했다")
        #expect(paths.contains(Self.scheduleOwner), "스캔이 주기 상수 파일을 읽지 못했다")
        #expect(files.count > 50, "소스를 다 찾지 못했다 — 스캔 배선이 끊겼다: \(files.count)")
        #expect(files.allSatisfy { !$0.text.isEmpty })
    }

    @Test func noPublishIntervalTakesAnIntegerLiteral() throws {
        let found = try Self.sources().flatMap(Self.literalPeriods)
        #expect(found.isEmpty, "주기를 정수 리터럴로 받는 자리: \(found.joined(separator: ", "))")
    }

    @Test func periodLiteralIsDefinedOnlyInTheSchedule() throws {
        let holders = try Self.sources().filter { $0.text.contains(Self.definitionLine) }.map(\.path)
        #expect(holders == [Self.scheduleOwner])
    }

    /// 검사기 자신이 공허하지 않다 — 두 꼴을 잡고, 식별자를 받는 꼴은 잡지 않는다.
    @Test func scannerCatchesBothShapes() {
        let caught = [
            "    static let publishIntervalSeconds: Int64 = 60",
            "let publishIntervalSeconds = 120",
            "UsagePublisher(environment: e, publishIntervalSeconds: 60)",
            "f(publishIntervalSeconds : 30)",
        ]
        for line in caught {
            #expect(!Self.literalPeriods(SourceFile(path: "probe", text: line)).isEmpty, "\(line)")
        }
        let passed = [
            "    static let publishIntervalSeconds: Int64 = PublishSchedule.intervalSeconds",
            "UsagePublisher(environment: e, publishIntervalSeconds: publishIntervalSeconds)",
            "UsagePublisher(environment: e, publishIntervalSeconds: interval)",
            "if publishIntervalSeconds == 60 { }",
        ]
        for line in passed {
            #expect(Self.literalPeriods(SourceFile(path: "probe", text: line)).isEmpty, "\(line)")
        }
    }
}
