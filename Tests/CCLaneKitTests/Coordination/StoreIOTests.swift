import Testing
import Foundation
import CCLaneKit

@Suite struct StoreIOTests {
    private func tmpDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cc-lane-storeio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func atomicReplaceReplacesContentAndConsumesTemp() throws {
        let dir = try tmpDir()
        let target = dir.appendingPathComponent("state.json")
        try Data("old-content".utf8).write(to: target)
        try StoreIO.writeAtomic(Data("new-content".utf8), to: target)
        #expect(try StoreIO.readData(at: target) == Data("new-content".utf8))
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(entries.allSatisfy { !$0.hasPrefix("tmp.") })   // temp 소비 확인
    }

    @Test func fullDurabilityWrites() throws {
        let dir = try tmpDir()
        let target = dir.appendingPathComponent("state.json")
        try StoreIO.writeAtomic(Data("durable".utf8), to: target, durability: .full)
        #expect(try StoreIO.readData(at: target) == Data("durable".utf8))
    }

    @Test func readAbsentReturnsNil() throws {
        let dir = try tmpDir()
        #expect(try StoreIO.readData(at: dir.appendingPathComponent("missing")) == nil)
    }

    @Test func writtenFilePermissionsAreOwnerReadWrite() throws {
        let dir = try tmpDir()
        let target = dir.appendingPathComponent("f")
        try StoreIO.writeAtomic(Data("x".utf8), to: target)
        let attrs = try FileManager.default.attributesOfItem(atPath: target.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.uint16Value == 0o600)
    }

    @Test func ensureDirectoryCreatesNested() throws {
        let dir = try tmpDir()
        let nested = dir.appendingPathComponent("a/b/c")
        try StoreIO.ensureDirectory(at: nested)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: nested.path, isDirectory: &isDir))
        #expect(isDir.boolValue)
    }

    @Test func storeErrorCodeParity() {
        #expect(StoreError.writeFailed(errno: 5).code == "IO_FAILED")
        #expect(StoreError.renameFailed(errno: 5).code == "IO_FAILED")
        #expect(StoreError.decodeFailed(reason: "bad").code == "JSON_PARSE_FAILED")
    }
}
