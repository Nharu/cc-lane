import Testing
import Foundation

/// watchdog 소스는 동시성 선언과 효과를 쓰지 않는다.
///
/// watchdog 은 자기 직렬 큐의 타이머에서 잠금만 잡고 돈다. 액터 선언, 기다림, 새 태스크가 소스에
/// 나타나는 순간 멈춘 변형 뒤에 함께 멈출 길이 생긴다. 낱말 목록으로 걸면 감사 호출의 `actor:` 레이블이나
/// 큐의 `.async {` 처럼 이 디렉터리가 꼭 써야 하는 코드가 걸리므로, 선언과 효과의 모양만 건다.
@Suite struct WatchdogSourceInvariantTests {
    private struct SourceFile {
        let name: String
        let text: String
    }

    private static let root = packageRootDirectory()
    private static let watchdogDirectory = "Sources/CCLaneKit/Watchdog"

    /// 스캔이 반드시 읽어야 하는 파일. 하나라도 없으면 스캔 배선이 끊긴 것이다.
    private static let requiredFiles: Set<String> = [
        "SchedulerPaths.swift", "SchedulerClocks.swift", "SafeIdleLatchStore.swift", "SafeIdleGate.swift",
        "TickHeartbeat.swift", "InteractiveNotice.swift", "InteractiveWatchdog.swift",
    ]

    /// 액터 선언, `.` 이 앞에 붙지 않은 낱말 기다림·비동기, 새 태스크.
    static let pattern =
        #"(^|[^.A-Za-z0-9_])(await|async)([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])actor[[:space:]]+[A-Z]|Task[[:space:]]*\{|Task\(|Task\.detached"#

    private static let regex: NSRegularExpression = {
        do {
            return try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        } catch {
            fatalError("금지 패턴을 컴파일하지 못했다: \(error)")
        }
    }()

    private static func sources() throws -> [SourceFile] {
        let directory = root.appendingPathComponent(watchdogDirectory, isDirectory: true)
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
            .map { SourceFile(name: $0, text: try String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8)) }
    }

    /// 적중한 줄 번호. 주석 줄도 검사한다 — 주석이라고 면제하면 검사기가 문맥을 해석해야 한다.
    static func hits(in text: String) -> [Int] {
        text.components(separatedBy: "\n").enumerated().compactMap { index, line in
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            return regex.firstMatch(in: line, range: range) == nil ? nil : index + 1
        }
    }

    @Test func everyWatchdogFileWasRead() throws {
        let sources = try Self.sources()
        let names = Set(sources.map(\.name))
        #expect(Self.requiredFiles.isSubset(of: names),
                "스캔이 읽지 못한 파일: \(Self.requiredFiles.subtracting(names).sorted())")
        #expect(sources.allSatisfy { !$0.text.isEmpty })
    }

    @Test func watchdogSourcesCarryNoConcurrencyDeclarationOrEffect() throws {
        let found = try Self.sources().flatMap { file in Self.hits(in: file.text).map { "\(file.name):\($0)" } }
        #expect(found.isEmpty, "Watchdog/ 소스가 금지된 모양을 담고 있다: \(found.joined(separator: ", "))")
    }

    /// 검사기 자신. 이 디렉터리가 써야 하는 허용 표본은 0건, 금지 표본은 모두 적중한다.
    @Test func scannerPassesAllowedSamplesAndCatchesForbiddenOnes() {
        let allowed = [
            "ioQueue.async { self.writeLatchFile(incident) }",
            #"audit.append(event: "scheduler_safe_idle_latched", actor: .watchdog, fields: [:])"#,
            "package func release(acknowledging id: UUID, by actor: AuditActor, completion: @escaping @Sendable (LatchRelease) -> Void) {",
            "package func report(_ outcome: MutationOutcome, from actor: AuditActor) {",
        ]
        let forbidden = [
            "actor LatchBox {}",
            "package func release(acknowledging id: UUID) async -> LatchRelease {",
            "let outcome = await handle.outcome",
            "Task { check() }",
            "Task.detached { check() }",
        ]
        #expect(Self.hits(in: allowed.joined(separator: "\n")).isEmpty)
        #expect(Self.hits(in: forbidden.joined(separator: "\n")) == [1, 2, 3, 4, 5])
    }
}
