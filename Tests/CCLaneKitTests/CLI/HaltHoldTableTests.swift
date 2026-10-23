import Testing
import Foundation
@testable import CCLaneKit

/// cc-cmds 게이트가 쓰는 보호 기록 디렉터리의 읽기 전용 판독. 디렉터리와 런 디렉터리는 모두 시험 임시
/// 디렉터리 아래의 픽스처다.
@Suite struct HaltHoldTableTests {
    private let trash = FixtureTrash()

    /// 두 레포의 시험이 바이트까지 같게 쓰는 고정 예시. cc-cmds 쪽은 `plugins/cc-cmds/orchestrator/route.sh` 의
    /// `halt-hold-put` 이 같은 입력으로 이 본문을 내는지 비교한다. 쓰는 쪽 모양이 바뀌면 함께 고친다.
    private static let golden = "{\"schema\":\"cc-cmds-hold v1\",\"run_id\":\"20261022-5ac0f2a9\",\"key\":\"D1\","
        + "\"lineage\":\"B:D1#1\",\"account\":\"u6\",\"config_dir\":\"/Users/example/.claude-u6\","
        + "\"session_id\":\"00000000-0000-4000-8000-000000000000\","
        + "\"run_dir\":\"/Users/example/.local/state/cc-cmds/run/20261022-5ac0f2a9\",\"halted_at_epoch\":1792682789}"

    /// 픽스처 루트. `holds` 는 아직 만들지 않는다.
    private func root() -> URL {
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-halt-holds-\(UUID().uuidString)", isDirectory: true)
        trash.track(root)
        return root
    }

    private func holds(_ root: URL) -> URL { root.appendingPathComponent("holds", isDirectory: true) }

    /// 끝나지 않은 런 디렉터리를 만든다.
    private func runDirectory(_ root: URL, _ run: String) throws -> URL {
        let url = root.appendingPathComponent("run/\(run)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func body(run: String = "run-1", key: String = "D1", account: String = "u6",
                              configDir: String = "/acct/u6", runDir: String,
                              omit: String? = nil, schema: String = HaltHoldTable.schema) -> String {
        let fields: [(String, String)] = [
            ("schema", "\"\(schema)\""), ("run_id", "\"\(run)\""), ("key", "\"\(key)\""),
            ("lineage", "\"B:\(key)#1\""), ("account", "\"\(account)\""), ("config_dir", "\"\(configDir)\""),
            ("session_id", "\"00000000-0000-4000-8000-000000000000\""), ("run_dir", "\"\(runDir)\""),
            ("halted_at_epoch", "1792682789"),
        ]
        return "{" + fields.filter { $0.0 != omit }.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}\n"
    }

    private func put(_ root: URL, _ name: String, _ text: String) throws {
        try FileManager.default.createDirectory(at: holds(root), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: holds(root).appendingPathComponent(name))
    }

    private func read(_ root: URL) -> [HaltHoldRecord]? { HaltHoldTable(directory: holds(root)).liveHolds() }

    // MARK: - 디렉터리

    @Test func absentDirectoryIsEmpty() {
        #expect(read(root()) == [])
    }

    @Test func unreadableDirectoryIsNil() throws {
        let root = root()
        try put(root, "run-1+D1.hold", Self.body(runDir: try runDirectory(root, "run-1").path))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: holds(root).path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: holds(root).path) }
        #expect(read(root) == nil)
    }

    // MARK: - 본문

    @Test func validRecordIsOneLiveHold() throws {
        let root = root()
        let run = try runDirectory(root, "run-1")
        try put(root, "run-1+D1.hold", Self.body(runDir: run.path))
        #expect(read(root) == [HaltHoldRecord(runID: "run-1", key: "D1", lineage: "B:D1#1", account: "u6",
                                              configDir: "/acct/u6",
                                              sessionID: "00000000-0000-4000-8000-000000000000",
                                              runDirectory: run.path, haltedAtEpoch: 1_792_682_789)])
    }

    /// 고정 예시는 유효한 기록 하나로 해석된다. 본문 해석만 보고, 예시의 런 디렉터리는 열지 않는다.
    @Test func goldenExampleParsesAsOneValidRecord() throws {
        let record = try #require(HaltHoldTable.parse(Data(Self.golden.utf8)))
        #expect(record == HaltHoldRecord(runID: "20261022-5ac0f2a9", key: "D1", lineage: "B:D1#1", account: "u6",
                                         configDir: "/Users/example/.claude-u6",
                                         sessionID: "00000000-0000-4000-8000-000000000000",
                                         runDirectory: "/Users/example/.local/state/cc-cmds/run/20261022-5ac0f2a9",
                                         haltedAtEpoch: 1_792_682_789))
    }

    /// 유효하지 않은 파일은 그 파일만 건너뛰고, 같은 디렉터리의 유효한 기록은 그대로 읽힌다.
    @Test func invalidFilesAreSkippedOneByOne() throws {
        let root = root()
        let run = try runDirectory(root, "run-1").path
        try put(root, "good.hold", Self.body(account: "good", runDir: run))
        try put(root, "schema.hold", Self.body(account: "schema", runDir: run, schema: "cc-cmds-hold v2"))
        try put(root, "missing.hold", Self.body(account: "missing", runDir: run, omit: "key"))
        try put(root, "relative-run.hold", Self.body(account: "relative-run", runDir: "run/run-1"))
        try put(root, "relative-config.hold", Self.body(account: "relative-config", configDir: "acct/u6", runDir: run))
        try put(root, "oversize.hold", String(repeating: " ", count: HaltHoldTable.readLimit + 1))
        try put(root, ".dot.hold", Self.body(account: "dot", runDir: run))
        try put(root, "suffix.hold.tmp", Self.body(account: "suffix", runDir: run))
        try put(root, "not-json.hold", "{")
        #expect(read(root)?.map(\.account) == ["good"])
    }

    /// 상한 안이면 같은 본문이 앞뒤 공백과 함께여도 읽힌다 — 상한 시험이 공백 때문에 떨어진 것이 아니다.
    @Test func paddedRecordWithinLimitIsRead() throws {
        let root = root()
        let run = try runDirectory(root, "run-1").path
        let body = Self.body(runDir: run)
        try put(root, "padded.hold", body + String(repeating: " ", count: HaltHoldTable.readLimit - body.utf8.count))
        #expect(read(root)?.map(\.account) == ["u6"])
    }

    // MARK: - 생존

    @Test func doneMarkerDecidesLiveness() throws {
        let root = root()
        let ended = try runDirectory(root, "ended")
        let open = try runDirectory(root, "open")
        try Data("done\n".utf8).write(to: ended.appendingPathComponent("done"))
        try Data().write(to: open.appendingPathComponent("done"))
        try put(root, "ended+D1.hold", Self.body(run: "ended", account: "ended", runDir: ended.path))
        try put(root, "open+D1.hold", Self.body(run: "open", account: "open", runDir: open.path))
        #expect(read(root)?.map(\.account) == ["open"])
    }

    @Test func missingRunDirectoryIsDead() throws {
        let root = root()
        let gone = root.appendingPathComponent("run/gone", isDirectory: true)
        try put(root, "gone+D1.hold", Self.body(run: "gone", runDir: gone.path))
        #expect(read(root) == [])
        // 디렉터리가 아닌 같은 이름의 파일도 런 디렉터리가 아니다.
        try FileManager.default.createDirectory(at: gone.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: gone.path))
        #expect(read(root) == [])
    }
}
