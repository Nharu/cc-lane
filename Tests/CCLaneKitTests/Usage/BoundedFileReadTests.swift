import Testing
import Foundation
@testable import CCLaneKit

/// 상한 판독기. 파일은 전부 시험 임시 루트 아래에 만든다.
@Suite struct BoundedFileReadTests {
    private let trash = FixtureTrash()

    private func directory() throws -> URL {
        let root = testTemporaryRoot
            .appendingPathComponent("cc-lane-bounded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        return root
    }

    /// 요청량을 언제나 다 채우는 이음매. 받은 요청을 순서대로 남긴다.
    private final class FillingSource {
        var requests: [Int] = []
        func next(_ maxCount: Int) -> ChunkResult {
            requests.append(maxCount)
            return .bytes(Data(repeating: 0x61, count: maxCount))
        }
    }

    // MARK: - 이음매

    @Test func alwaysFullSourceStopsAtLimitPlusOne() {
        let source = FillingSource()
        let result = BoundedFileRead.read(limit: 10, next: source.next)
        #expect(result == .oversize)
        #expect(source.requests.reduce(0, +) == 11)
        #expect(source.requests == [11])
    }

    @Test func shortChunksNeverRequestPastLimitPlusOne() {
        var requests: [Int] = []
        let result = BoundedFileRead.read(limit: 10) { maxCount in
            requests.append(maxCount)
            return .bytes(Data(repeating: 0x61, count: min(3, maxCount)))
        }
        #expect(result == .oversize)
        #expect(requests == [11, 8, 5, 2])
    }

    @Test func endOfFileAtOrBelowLimitIsContents() {
        var served = false
        let result = BoundedFileRead.read(limit: 4) { _ in
            if served { return .endOfFile }
            served = true
            return .bytes(Data("abcd".utf8))
        }
        #expect(result == .contents(Data("abcd".utf8)))
    }

    @Test func emptyChunkIsUnavailableWithoutAnotherCall() {
        var calls = 0
        let result = BoundedFileRead.read(limit: 10) { _ in
            calls += 1
            return .bytes(Data())
        }
        #expect(result == .unavailable)
        #expect(calls == 1)
    }

    @Test func chunkLongerThanRequestIsUnavailable() {
        let result = BoundedFileRead.read(limit: 4) { maxCount in
            .bytes(Data(repeating: 0x61, count: maxCount + 1))
        }
        #expect(result == .unavailable)
    }

    @Test func failedChunkIsUnavailable() {
        #expect(BoundedFileRead.read(limit: 4) { _ in .failed } == .unavailable)
    }

    // MARK: - 파일

    @Test func fileOfExactlyTheTrackerLimitIsContentsAndOneMoreByteIsOversize() throws {
        let root = try directory()
        let limit = BoundedFileRead.trackerPlistLimit
        #expect(limit == 4 * 1024 * 1024)
        let atLimit = root.appendingPathComponent("at-limit")
        try Data(repeating: 0x62, count: limit).write(to: atLimit)
        guard case .contents(let data) = BoundedFileRead.read(atLimit, limit: limit) else {
            Issue.record("상한 크기의 파일이 내용으로 읽히지 않았다"); return
        }
        #expect(data.count == limit)
        let overLimit = root.appendingPathComponent("over-limit")
        try Data(repeating: 0x62, count: limit + 1).write(to: overLimit)
        #expect(BoundedFileRead.read(overLimit, limit: limit) == .oversize)
    }

    @Test func emptyFileIsEmptyContents() throws {
        let file = try directory().appendingPathComponent("empty")
        try Data().write(to: file)
        #expect(BoundedFileRead.read(file, limit: 8) == .contents(Data()))
    }

    @Test func missingPathIsUnavailable() throws {
        let missing = try directory().appendingPathComponent("does-not-exist")
        #expect(BoundedFileRead.read(missing, limit: 8) == .unavailable)
    }

    @Test func directoryIsUnavailable() throws {
        #expect(BoundedFileRead.read(try directory(), limit: 8) == .unavailable)
    }
}
