import Testing
import Foundation
import CCLaneKit

@Suite struct StoreIOTests {
    private let trash = FixtureTrash()

    private func tmpDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cc-lane-storeio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return trash.track(dir)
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

    /// **원자 쓰기에는 부분 쓰기가 없다.** 교체가 도는 동안 독자는 언제 읽어도 전부-옛 또는
    /// 전부-새만 본다 — 섞인 바이트도, 길이가 모자란 판본도 관측되지 않는다.
    ///
    /// 두 판본의 길이를 다르게 두는 것이 요건이다. 같은 길이면 rename이 아니라 제자리 덮어쓰기로
    /// 구현이 바뀌어도 이 테스트가 통과한다.
    @Test func atomicWriteNeverExposesPartialContent() throws {
        let dir = try tmpDir()
        let target = dir.appendingPathComponent("state.json")
        let small = Data(repeating: UInt8(ascii: "A"), count: 256 * 1024)
        let large = Data(repeating: UInt8(ascii: "B"), count: 1024 * 1024)
        try StoreIO.writeAtomic(small, to: target)

        let tally = PartialWriteTally()
        let writer = Thread {
            for _ in 0..<12 {
                try? StoreIO.writeAtomic(large, to: target)
                try? StoreIO.writeAtomic(small, to: target)
            }
            tally.finish()
        }
        writer.name = "cc-lane.test.atomic-writer"
        writer.start()

        while !tally.isFinished {
            if let data = try? StoreIO.readData(at: target) {
                tally.observe(complete: data == small || data == large, size: data.count)
            }
        }

        #expect(tally.samples > 0, "전제 불성립: 교체가 도는 동안 한 번도 읽지 못했다")
        #expect(tally.violations == 0, "부분 판본이 \(tally.violations)회 관측됐다(표본 \(tally.samples)) — 마지막 크기 \(tally.lastBadSize)")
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

/// 부분 판본 관측 집계.
final class PartialWriteTally: @unchecked Sendable {
    private let lock = NSLock()
    private var sampleCount = 0
    private var violationCount = 0
    private var finished = false
    private var badSize = 0

    func observe(complete: Bool, size: Int) {
        lock.lock()
        sampleCount += 1
        if !complete { violationCount += 1; badSize = size }
        lock.unlock()
    }

    func finish() { lock.lock(); finished = true; lock.unlock() }

    var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
    var samples: Int { lock.lock(); defer { lock.unlock() }; return sampleCount }
    var violations: Int { lock.lock(); defer { lock.unlock() }; return violationCount }
    var lastBadSize: Int { lock.lock(); defer { lock.unlock() }; return badSize }
}
