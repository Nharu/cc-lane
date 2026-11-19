import Testing
import Foundation
@testable import CCLaneKit

/// cc-cmds 게이트가 쓰는 시각 고정 기록 디렉터리의 읽기 전용 판독. 디렉터리와 런 디렉터리는 모두 시험 임시
/// 디렉터리 아래의 픽스처다.
@Suite(.offPool) struct VisualPinTableTests {
    private let trash = FixtureTrash()

    /// 두 레포의 시험이 바이트까지 같게 쓰는 고정 예시(끝 줄바꿈 포함 파일 전체). cc-cmds 쪽은
    /// `plugins/cc-cmds/orchestrator/route.sh` 의 `visual-pin-put` 이 같은 입력으로 이 본문을 내는지 비교한다. 쓰는
    /// 쪽 모양이 바뀌면 함께 고친다.
    private static let golden = "{\"schema\":\"cc-cmds-visual-pin v1\",\"run_id\":\"20261022-5ac0f2a9\","
        + "\"account\":\"u7\",\"run_dir\":\"/Users/example/.local/state/cc-cmds/run/20261022-5ac0f2a9\","
        + "\"pinned_at_epoch\":1792682789}\n"

    /// 픽스처 루트. `visual-pins` 는 아직 만들지 않는다.
    private func root() -> URL {
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-visual-pins-\(UUID().uuidString)",
                                                            isDirectory: true)
        trash.track(root)
        return root
    }

    private func pins(_ root: URL) -> URL { root.appendingPathComponent("visual-pins", isDirectory: true) }

    /// 끝나지 않은 런 디렉터리를 만든다.
    private func runDirectory(_ root: URL, _ run: String) throws -> URL {
        let url = root.appendingPathComponent("run/\(run)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func body(run: String = "run-1", account: String = "u7", runDir: String,
                             pinnedAt: String = "1792682789", omit: String? = nil,
                             schema: String = VisualPinTable.schema) -> String {
        let fields: [(String, String)] = [
            ("schema", "\"\(schema)\""), ("run_id", "\"\(run)\""), ("account", "\"\(account)\""),
            ("run_dir", "\"\(runDir)\""), ("pinned_at_epoch", pinnedAt),
        ]
        return "{" + fields.filter { $0.0 != omit }.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}\n"
    }

    private func put(_ root: URL, _ name: String, _ text: String) throws {
        try FileManager.default.createDirectory(at: pins(root), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: pins(root).appendingPathComponent(name))
    }

    private func read(_ root: URL) -> [VisualPinRecord]? { VisualPinTable(directory: pins(root)).livePins() }

    // MARK: - 디렉터리

    @Test func absentDirectoryIsEmpty() {
        #expect(read(root()) == [])
    }

    @Test func unreadableDirectoryIsNil() throws {
        let root = root()
        try put(root, "run-1.pin", Self.body(runDir: try runDirectory(root, "run-1").path))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: pins(root).path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pins(root).path) }
        #expect(read(root) == nil)
    }

    // MARK: - 본문

    /// 고정 예시는 유효한 기록 하나로 해석된다. 본문 해석만 보고, 예시의 런 디렉터리는 열지 않는다.
    @Test func goldenExampleParsesAsOneValidRecord() throws {
        let record = try #require(VisualPinTable.parse(Data(Self.golden.utf8)))
        #expect(record == VisualPinRecord(runID: "20261022-5ac0f2a9", account: "u7",
                                          runDirectory: "/Users/example/.local/state/cc-cmds/run/20261022-5ac0f2a9",
                                          pinnedAtEpoch: 1_792_682_789))
    }

    /// 고정 예시와 같은 꼴의 파일을 살아 있는 런 디렉터리로 바꿔 두면 그대로 하나의 고정으로 읽힌다.
    @Test func goldenShapeUnderALiveRunIsOneLivePin() throws {
        let root = root()
        let run = try runDirectory(root, "20261022-5ac0f2a9")
        let text = Self.golden.replacingOccurrences(
            of: "/Users/example/.local/state/cc-cmds/run/20261022-5ac0f2a9", with: run.path)
        try put(root, "20261022-5ac0f2a9.pin", text)
        #expect(read(root) == [VisualPinRecord(runID: "20261022-5ac0f2a9", account: "u7", runDirectory: run.path,
                                               pinnedAtEpoch: 1_792_682_789)])
    }

    /// 유효하지 않은 파일은 그 파일만 건너뛰고, 같은 디렉터리의 유효한 기록은 그대로 읽힌다.
    @Test func invalidFilesAreSkippedOneByOne() throws {
        let root = root()
        let run = try runDirectory(root, "run-1").path
        try put(root, "good.pin", Self.body(account: "good", runDir: run))
        try put(root, "schema.pin", Self.body(account: "schema", runDir: run, schema: "cc-cmds-visual-pin v2"))
        try put(root, "hold-schema.pin", Self.body(account: "hold-schema", runDir: run, schema: "cc-cmds-hold v1"))
        try put(root, "empty-account.pin", Self.body(account: "", runDir: run))
        try put(root, "missing-run.pin", Self.body(account: "missing-run", runDir: run, omit: "run_id"))
        try put(root, "relative-run.pin", Self.body(account: "relative-run", runDir: "run/run-1"))
        try put(root, "string-epoch.pin", Self.body(account: "string-epoch", runDir: run, pinnedAt: "\"1792682789\""))
        try put(root, "fraction-epoch.pin", Self.body(account: "fraction-epoch", runDir: run, pinnedAt: "1792682789.5"))
        try put(root, "missing-epoch.pin", Self.body(account: "missing-epoch", runDir: run, omit: "pinned_at_epoch"))
        try put(root, "oversize.pin", String(repeating: " ", count: VisualPinTable.readLimit + 1))
        try put(root, "not-json.pin", "{")
        #expect(read(root)?.map(\.account) == ["good"])
    }

    /// 쓰는 쪽의 임시 파일 이름(`.` 으로 시작하거나 `.pin` 으로 끝나지 않음)과 다른 표의 이름은 읽지 않는다.
    @Test func temporaryAndForeignNamesAreNotRead() throws {
        let root = root()
        let run = try runDirectory(root, "run-1").path
        try put(root, "run-1.pin", Self.body(account: "named", runDir: run))
        try put(root, ".run-1.pin", Self.body(account: "dot", runDir: run))
        try put(root, ".run-1.pin.tmp", Self.body(account: "dot-tmp", runDir: run))
        try put(root, "run-1.pin.tmp", Self.body(account: "suffix", runDir: run))
        try put(root, "run-1.hold", Self.body(account: "hold", runDir: run))
        #expect(read(root)?.map(\.account) == ["named"])
    }

    /// 상한 안이면 같은 본문이 뒤 공백과 함께여도 읽힌다 — 상한 시험이 공백 때문에 떨어진 것이 아니다.
    @Test func paddedRecordWithinLimitIsRead() throws {
        let root = root()
        let run = try runDirectory(root, "run-1").path
        let body = Self.body(runDir: run)
        try put(root, "padded.pin", body + String(repeating: " ", count: VisualPinTable.readLimit - body.utf8.count))
        #expect(read(root)?.map(\.account) == ["u7"])
    }

    /// 이름 사전순으로 읽는다.
    @Test func recordsAreReadInNameOrder() throws {
        let root = root()
        let first = try runDirectory(root, "20261118-a").path
        let second = try runDirectory(root, "20261119-b").path
        try put(root, "20261119-b.pin", Self.body(run: "20261119-b", account: "u5", runDir: second))
        try put(root, "20261118-a.pin", Self.body(run: "20261118-a", account: "u7", runDir: first))
        #expect(read(root)?.map(\.runID) == ["20261118-a", "20261119-b"])
    }

    // MARK: - 생존

    /// 빈 `done` 은 산다. 내용이 있는 `done` 은 끝난 런이다.
    @Test func doneMarkerDecidesLiveness() throws {
        let root = root()
        let ended = try runDirectory(root, "ended")
        let open = try runDirectory(root, "open")
        try Data("done\n".utf8).write(to: ended.appendingPathComponent("done"))
        try Data().write(to: open.appendingPathComponent("done"))
        try put(root, "ended.pin", Self.body(run: "ended", account: "ended", runDir: ended.path))
        try put(root, "open.pin", Self.body(run: "open", account: "open", runDir: open.path))
        #expect(read(root)?.map(\.account) == ["open"])
    }

    @Test func missingRunDirectoryIsDead() throws {
        let root = root()
        let gone = root.appendingPathComponent("run/gone", isDirectory: true)
        try put(root, "gone.pin", Self.body(run: "gone", runDir: gone.path))
        #expect(read(root) == [])
        // 디렉터리가 아닌 같은 이름의 파일도 런 디렉터리가 아니다.
        try FileManager.default.createDirectory(at: gone.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: gone.path))
        #expect(read(root) == [])
    }

    /// 판독기 디렉터리는 임대 표의 형제 `visual-pins` 다.
    @Test func directoryIsTheLeaseTableSibling() throws {
        let environment = try InventoryEnvironment.resolve(home: "/Users/example", xdgConfigHome: nil,
                                                           xdgStateHome: nil)
        #expect(environment.visualPinsDirectory.path == "/Users/example/.local/state/cc-cmds/pace/visual-pins")
    }
}
