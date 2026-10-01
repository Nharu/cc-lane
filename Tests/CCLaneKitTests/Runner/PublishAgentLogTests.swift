import Testing
import Foundation
@testable import CCLaneKit

/// 실행 줄 형식, 회전, 줄 찾기, 준비.
@Suite struct PublishAgentLogTests {
    private let trash = FixtureTrash()
    private static let limit = PublishAgentLog.defaultRotateAtBytes
    private static let tokenA = RunnerFixture.tokenA
    private static let tokenB = RunnerFixture.tokenB

    private func directory() throws -> URL {
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-runner-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        return root.appendingPathComponent("log", isDirectory: true)
    }

    private func log(rotateAt: Int = limit, seam: @escaping @Sendable () -> Void = {}) throws -> PublishAgentLog {
        PublishAgentLog(directory: try directory(), rotateAtBytes: rotateAt, afterThresholdCheck: seam)
    }

    private func fill(_ url: URL, bytes: Int) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: bytes).write(to: url)
    }

    private func size(_ url: URL) -> Int? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? Int(info.st_size) : nil
    }

    private func line(_ epoch: Int64, exit: Int32 = 0, token: String?) -> String {
        RunnerFixture.runnerLine(at: epoch, exit: exit, token: token)
    }

    // MARK: 실행 줄

    @Test func formatIsSecondsInUTCWithToken() {
        let date = Date(timeIntervalSince1970: 1_800_000_000.9)
        #expect(PublishAgentLog.format(at: date, exit: 0, token: Self.tokenA)
                == "2027-01-15T08:00:00Z publish-agent run exit=0 token=\(Self.tokenA)")
        #expect(PublishAgentLog.format(at: date, exit: 4, token: nil)
                == "2027-01-15T08:00:00Z publish-agent run exit=4 token=-")
        #expect(PublishAgentLog.format(at: date, exit: 1, token: "SHELL-VALUE")
                == "2027-01-15T08:00:00Z publish-agent run exit=1 token=-")
    }

    @Test func runnerLineRoundTrips() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(PublishAgentLog.parse(PublishAgentLog.format(at: date, exit: 4, token: Self.tokenA))
                == PublishAgentLog.RunnerLine(epoch: 1_800_000_000, exit: 4, token: Self.tokenA))
        #expect(PublishAgentLog.parse(PublishAgentLog.format(at: date, exit: 0, token: nil))
                == PublishAgentLog.RunnerLine(epoch: 1_800_000_000, exit: 0, token: nil))
    }

    @Test func malformedLinesAreNotRunnerLines() {
        let stamp = "2027-01-15T08:00:00"
        #expect(PublishAgentLog.parse("\(stamp).123Z publish-agent run exit=0 token=-") == nil)
        #expect(PublishAgentLog.parse("\(stamp)Z publish-agent run exit=0") == nil)
        #expect(PublishAgentLog.parse("\(stamp)Z publish-agent run exit=x token=-") == nil)
        #expect(PublishAgentLog.parse("\(stamp)Z publish-agent run exit=0 token=\(Self.tokenA.uppercased())") == nil)
        #expect(PublishAgentLog.parse("2027-13-15T08:00:00Z publish-agent run exit=0 token=-") == nil)
        #expect(PublishAgentLog.parse("summary: published 1 account") == nil)
        #expect(PublishAgentLog.parse("") == nil)
    }

    // MARK: LF 줄 고르기

    @Test func picksTheLFLinesBeforeTheRunnerLine() throws {
        let log = try log()
        try RunnerFixture.append(["summary one", line(100, token: Self.tokenB),
                                  "summary two", "warning: tracker defect", line(200, exit: 4, token: Self.tokenA)],
                                 to: log)
        let found = try #require(log.findRunnerLine(notBefore: 150, token: Self.tokenA))
        #expect(found.precedingLines == ["summary two", "warning: tracker defect"])
        #expect(found.line.exit == 4)
        #expect(found.file == log.path)
    }

    @Test func picksOnlyTheSummaryAndManyRefusals() throws {
        let log = try log()
        try RunnerFixture.append(["summary only", line(100, token: Self.tokenA),
                                  "refused: a", "refused: b", "refused: c", line(200, exit: 1, token: Self.tokenB)],
                                 to: log)
        #expect(log.findRunnerLine(notBefore: 0, token: Self.tokenA)?.precedingLines == ["summary only"])
        #expect(log.findRunnerLine(notBefore: 0, token: Self.tokenB)?.precedingLines
                == ["refused: a", "refused: b", "refused: c"])
    }

    // MARK: 줄 찾기

    @Test func ignoresOtherTokensDashAndEarlierLines() throws {
        let log = try log()
        try RunnerFixture.append([line(300, token: Self.tokenB), line(300, token: nil), line(99, token: Self.tokenA)],
                                 to: log)
        #expect(log.findRunnerLine(notBefore: 100, token: Self.tokenA) == nil)
        try RunnerFixture.append([line(100, token: Self.tokenA)], to: log)
        #expect(log.findRunnerLine(notBefore: 100, token: Self.tokenA)?.line.epoch == 100)
    }

    @Test func findsInRotatedFileRightAfterRotation() throws {
        let log = try log(rotateAt: 64)
        try RunnerFixture.append(["summary", line(100, token: Self.tokenA)], to: log)
        log.rotateRidingOutTransientHolders(threshold: 64)
        #expect(size(log.path) == nil)
        let found = try #require(log.findRunnerLine(notBefore: 100, token: Self.tokenA))
        #expect(found.file == log.rotatedPath)
        #expect(found.precedingLines == ["summary"])
        try RunnerFixture.append([line(200, token: Self.tokenB)], to: log)
        #expect(log.lastRunnerLine()?.line.token == Self.tokenB)
        #expect(log.lastRunnerLine(token: Self.tokenA)?.file == log.rotatedPath)
    }

    // MARK: 회전

    @Test func boundaryBelowLimitStays() throws {
        let log = try log()
        try fill(log.path, bytes: Self.limit - 1)
        log.rotateIfNeeded()
        #expect(size(log.path) == Self.limit - 1)
        #expect(size(log.rotatedPath) == nil)
    }

    @Test func boundaryAtLimitRotates() throws {
        let log = try log()
        try fill(log.path, bytes: Self.limit)
        log.rotateRidingOutTransientHolders(threshold: Self.limit)
        #expect(size(log.path) == nil)
        #expect(size(log.rotatedPath) == Self.limit)
    }

    @Test func rotationReplacesTheOldGeneration() throws {
        let log = try log(rotateAt: 64)
        try fill(log.rotatedPath, bytes: 10)
        try fill(log.path, bytes: 100)
        log.rotateRidingOutTransientHolders(threshold: 64)
        #expect(size(log.rotatedPath) == 100)
        let names = try FileManager.default.contentsOfDirectory(atPath: log.directory.path)
        #expect(!names.contains(PublishAgentLog.fileName + ".2"))
    }

    @Test func nonRegularFileIsNotRotated() throws {
        let log = try log(rotateAt: 64)
        let target = log.directory.appendingPathComponent("elsewhere")
        try fill(target, bytes: 100)
        #expect(symlink(target.path, log.path.path) == 0)
        log.rotateIfNeeded()
        #expect(size(log.rotatedPath) == nil)

        let other = try self.log(rotateAt: 0)
        try FileManager.default.createDirectory(at: other.path, withIntermediateDirectories: true)
        other.rotateIfNeeded()
        #expect(size(other.rotatedPath) == nil)
    }

    @Test func heldLockSkipsThenRotatesAfterRelease() throws {
        let log = try log(rotateAt: 64)
        try fill(log.path, bytes: 100)
        let holder = open(log.lockPath.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(holder >= 0)
        #expect(flock(holder, LOCK_EX | LOCK_NB) == 0)
        log.rotateIfNeeded()
        #expect(size(log.path) == 100)
        #expect(size(log.rotatedPath) == nil)
        close(holder)
        log.rotateRidingOutTransientHolders(threshold: 64)
        #expect(size(log.rotatedPath) == 100)
    }

    @Test func recheckInsideLockKeepsTheRotatedGeneration() throws {
        let directory = try directory()
        let path = directory.appendingPathComponent(PublishAgentLog.fileName)
        let rotated = directory.appendingPathComponent(PublishAgentLog.fileName + ".1")
        // 한도 확인 뒤 다른 실행이 먼저 돌리고 새 로그에 짧은 줄을 쓴 모양.
        let log = PublishAgentLog(directory: directory, rotateAtBytes: 64, afterThresholdCheck: {
            _ = rename(path.path, rotated.path)
            try? Data("short\n".utf8).write(to: path)
        })
        try fill(path, bytes: 100)
        log.rotateIfNeeded()
        #expect(size(rotated) == 100)
        #expect(size(path) == 6)
    }

    // MARK: 준비

    @Test func prepareCreatesPrivateDirectoryAndFile() throws {
        let log = try log()
        guard case .opened(let fd) = log.prepare() else {
            Issue.record("준비 실패")
            return
        }
        close(fd)
        var info = stat()
        #expect(stat(log.directory.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
        #expect(stat(log.path.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
    }

    @Test func prepareFailureIsReturnedAsValue() throws {
        let log = try log()
        try fill(log.directory, bytes: 1)
        #expect(log.prepare() == .failed(stage: .directory, errno: ENOTDIR))
    }

    @Test func directoryAtLockPathOnlySkipsRotation() throws {
        let log = try log(rotateAt: 64)
        try fill(log.path, bytes: 100)
        try FileManager.default.createDirectory(at: log.lockPath, withIntermediateDirectories: true)
        guard case .opened(let fd) = log.prepare() else {
            Issue.record("준비 실패")
            return
        }
        close(fd)
        #expect(size(log.path) == 100)
        #expect(size(log.rotatedPath) == nil)
    }
}
