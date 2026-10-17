import Darwin
import Foundation
import Testing
@testable import CCLaneKit

/// `FixtureTrash` 의 정리와 보고. 각 시험은 기록을 모으는 트래시를 `do {}` 안에서만 쥐어, 범위를
/// 벗어날 때 해제되게 한다.
@Suite(.offPool) struct FixtureTrashTests {
    /// 보고된 `fixture-fault` 줄을 모은다.
    private final class FaultLines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []

        func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private static func fixture() throws -> URL {
        let url = testTemporaryRoot.appendingPathComponent("cc-lane-trash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 같은 부모 아래에 남은 `<이름>.retired-*` 형제.
    private static func retiredSiblings(of url: URL) throws -> [URL] {
        let parent = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".retired-"
        return try FileManager.default.contentsOfDirectory(atPath: parent.path)
            .filter { $0.hasPrefix(prefix) }
            .map { parent.appendingPathComponent($0, isDirectory: true) }
    }

    /// 해제 뒤 옛 경로로 들어온 원자 쓰기는 디렉터리를 되살리지 못하고 던진다.
    @Test func retiredDirectoryRejectsLatePathWrites() throws {
        let faults = FaultLines()
        let directory = try Self.fixture()
        do {
            let trash = FixtureTrash(report: faults.append)
            trash.track(directory)
            try Data("ledger".utf8).write(to: directory.appendingPathComponent("login-carry.json"))
        }
        #expect(throws: (any Error).self) {
            try StoreIO.writeAtomic(Data("late".utf8), to: directory.appendingPathComponent("login-carry.json"))
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(try Self.retiredSiblings(of: directory).isEmpty)
        #expect(faults.lines.isEmpty)
    }

    /// 해제 뒤 생존 표지를 거친 쓰기는 던지고, 경로와 이 시험의 이름을 담은 한 줄로 보고된다.
    @Test func lateWriteThroughTheLivenessIsReportedWithPathAndTest() throws {
        let faults = FaultLines()
        let directory = try Self.fixture()
        let liveness: FixtureTrash.Liveness
        do {
            let trash = FixtureTrash(report: faults.append)
            liveness = trash.liveness
            trash.track(directory)
            #expect(!liveness.isRetired)
        }
        #expect(liveness.isRetired)
        let target = directory.appendingPathComponent("login-carry.json")
        #expect(throws: FixtureTrash.Liveness.LateWrite.self) { try liveness.checkWrite(path: target.path) }
        #expect(faults.lines.count == 1)
        let line = try #require(faults.lines.first)
        #expect(line.hasPrefix("fixture-fault kind=late-write "))
        #expect(line.contains("path=\(target.path) "))
        #expect(line.contains("lateWriteThroughTheLivenessIsReportedWithPathAndTest"))
    }

    /// 지울 수 없는 내용이 남으면 그 실패를 삼키지 않고 경로·오류와 함께 보고한다.
    @Test func failedRemovalIsReportedNotSwallowed() throws {
        let faults = FaultLines()
        let directory = try Self.fixture()
        let locked = directory.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        try Data("pinned".utf8).write(to: locked.appendingPathComponent("pinned"))
        #expect(chmod(locked.path, 0o500) == 0)
        do {
            let trash = FixtureTrash(report: faults.append)
            trash.track(directory)
        }
        let retired = try Self.retiredSiblings(of: directory)
        if retired.isEmpty {
            Issue.record("삭제가 실패하지 않았다 — 읽기 전용 하위 디렉터리가 삭제를 막는다는 전제가 깨졌다")
        }
        #expect(faults.lines.count == 1)
        if let line = faults.lines.first {
            #expect(line.hasPrefix("fixture-fault kind=cleanup-failed "))
            #expect(line.contains("path=\(directory.path) "))
            #expect(line.contains(" retired=\(directory.path).retired-"))
            #expect(line.contains(" error="))
        }
        // 남은 은퇴 디렉터리는 모드를 되돌려 기록 없는 트래시로 치운다.
        let cleanup = FixtureTrash(report: { _ in })
        for url in retired {
            _ = chmod(url.appendingPathComponent("locked").path, 0o700)
            cleanup.track(url)
        }
    }

    /// 시험이 먼저 지운 경로는 정리 실패가 아니다.
    @Test func missingTrackedPathIsNotAFault() throws {
        let faults = FaultLines()
        let directory = try Self.fixture()
        do {
            let trash = FixtureTrash(report: faults.append)
            trash.track(directory)
            try FileManager.default.removeItem(at: directory)
        }
        #expect(try Self.retiredSiblings(of: directory).isEmpty)
        #expect(faults.lines.isEmpty)
    }
}
