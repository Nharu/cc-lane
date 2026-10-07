import Testing
import Foundation
import Darwin
@testable import CCLaneKit

/// 래치 파일 저장소. 유효한 파일만 `.valid` 이고, ENOENT 말고는 무엇이든 `.unreadable` 로 닫는다.
@Suite struct SafeIdleLatchStoreTests {
    private let trash = FixtureTrash()

    private func makePaths() throws -> SchedulerPaths {
        let vault = testTemporaryRoot.appendingPathComponent("cc-lane-latch-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        trash.track(vault)
        return SchedulerPaths(vaultRoot: vault)
    }

    /// 시험은 `.full` 배리어를 재지 않는다. 원자적 교체만 남긴다.
    private func makeStore(_ paths: SchedulerPaths) -> SafeIdleLatchStore {
        SafeIdleLatchStore(paths: paths, writeData: { data, url in try data.write(to: url, options: .atomic) })
    }

    private func record(_ id: UUID = UUID(), kind: LatchKind = .stuckMutation) -> LatchFileRecord {
        LatchFileRecord(incident: id, kind: kind, evidenceKey: "stuck_mutation:1", latchedAt: 1_700_000_000,
                        pid: 42, bootEpoch: 1_699_000_000,
                        detail: LatchDetail(inFlightSince: 1_699_999_900, pendingTarget: "alpha"))
    }

    private func writeRaw(_ data: Data, _ paths: SchedulerPaths) throws {
        try paths.ensureDirectory()
        try data.write(to: paths.latchFile)
    }

    @Test func absentFileReadsAbsent() throws {
        let paths = try makePaths()
        #expect(makeStore(paths).read() == .absent)
    }

    @Test func validRecordRoundTrips() throws {
        let paths = try makePaths()
        let store = makeStore(paths)
        let written = record()
        try store.write(written)
        #expect(store.read() == .valid(written))
    }

    @Test func writeCreatesOwnerOnlyDirectory() throws {
        let paths = try makePaths()
        try makeStore(paths).write(record())
        let attributes = try FileManager.default.attributesOfItem(atPath: paths.directory.path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o700)
    }

    @Test func encodedKeysAreSnakeCase() throws {
        let data = try SafeIdleLatchStore.encode(record())
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"evidence_key\""))
        #expect(text.contains("\"latched_at\""))
        #expect(text.contains("\"in_flight_since\""))
        #expect(text.contains("\"schema\":\"cc-lane-safe-idle v1\""))
    }

    @Test func oversizeFileIsUnreadable() throws {
        let paths = try makePaths()
        try writeRaw(Data(repeating: 0x20, count: SafeIdleLatchStore.readLimit + 1), paths)
        #expect(makeStore(paths).read() == .unreadable(.oversize))
    }

    @Test func nonJSONFileIsUnreadable() throws {
        let paths = try makePaths()
        try writeRaw(Data("not json".utf8), paths)
        #expect(makeStore(paths).read() == .unreadable(.notJSON))
    }

    @Test func schemaMismatchIsUnreadable() throws {
        let paths = try makePaths()
        var object = try #require(try JSONSerialization.jsonObject(with: SafeIdleLatchStore.encode(record())) as? [String: Any])
        object["schema"] = "cc-lane-safe-idle v2"
        try writeRaw(try JSONSerialization.data(withJSONObject: object), paths)
        #expect(makeStore(paths).read() == .unreadable(.schemaMismatch))
    }

    @Test func missingFieldIsMalformed() throws {
        let paths = try makePaths()
        var object = try #require(try JSONSerialization.jsonObject(with: SafeIdleLatchStore.encode(record())) as? [String: Any])
        object["incident"] = nil
        try writeRaw(try JSONSerialization.data(withJSONObject: object), paths)
        #expect(makeStore(paths).read() == .unreadable(.malformed))
    }

    @Test func otherLaneIsMalformed() throws {
        let paths = try makePaths()
        var object = try #require(try JSONSerialization.jsonObject(with: SafeIdleLatchStore.encode(record())) as? [String: Any])
        object["lane"] = "cci"
        try writeRaw(try JSONSerialization.data(withJSONObject: object), paths)
        #expect(makeStore(paths).read() == .unreadable(.malformed))
    }

    @Test func unreadableDirectoryIsUnreadable() throws {
        let paths = try makePaths()
        let store = makeStore(paths)
        try store.write(record())
        #expect(chmod(paths.directory.path, 0o000) == 0)
        defer { _ = chmod(paths.directory.path, 0o700) }
        #expect(store.read() == .unreadable(.openFailed(errno: EACCES)))
    }

    @Test func unlinkRemovesOnlyTheSameIncident() throws {
        let paths = try makePaths()
        let store = makeStore(paths)
        let mine = UUID()
        let theirs = UUID()
        try store.write(record(theirs))
        #expect(store.unlink(ifIncident: mine) == .otherIncident(theirs))
        #expect(store.read() == .valid(record(theirs)))
        try store.write(record(mine))
        #expect(store.unlink(ifIncident: mine) == .removed)
        #expect(store.read() == .absent)
        #expect(store.unlink(ifIncident: mine) == .absent)
    }

    @Test func unlinkLeavesUnreadableFileInPlace() throws {
        let paths = try makePaths()
        try writeRaw(Data("{".utf8), paths)
        #expect(makeStore(paths).unlink(ifIncident: UUID()) == .unreadable(.notJSON))
        #expect(FileManager.default.fileExists(atPath: paths.latchFile.path))
    }

    @Test func injectedWriteFailureThrowsAndLeavesNoFile() throws {
        struct Injected: Error {}
        let paths = try makePaths()
        let store = SafeIdleLatchStore(paths: paths, writeData: { _, _ in throw Injected() })
        #expect(throws: Injected.self) { try store.write(record()) }
        #expect(store.read() == .absent)
    }
}
