import Testing
import Foundation
@testable import CCLaneKit

/// 감시자가 알릴 때마다 config 를 새로 읽어 관측한 토글 값을 모은다.
private final class ObservedToggles: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool?] = []

    func record(_ value: Bool?) { lock.lock(); values.append(value); lock.unlock() }

    /// 상한 안에 `expected` 가 관측되면 `true`. 무계 대기는 실패가 아니라 hang 이 되므로 유계로 둔다.
    func waitFor(_ expected: Bool, upTo seconds: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if contains(expected) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return contains(expected)
    }

    func reset() { lock.lock(); values.removeAll(); lock.unlock() }

    private func contains(_ expected: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return values.contains(expected)
    }
}

// 설정 파일이 원자 재작성(임시 파일 + rename)된 뒤에도 감시가 살아 있는지.
@Suite struct ConfigDirectoryWatcherTests {
    private func writeToggle(_ shown: Bool, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: ["accounts": ["a": ["showInMenuBar": shown]]])
        try FileSystemAtomicWriter().writeAtomic(data, to: url)
    }

    @Test func watchSurvivesRepeatedAtomicRewrites() async throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(AppLayout.configFileName)
        try writeToggle(true, to: url)
        let inodeBefore = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int

        let observed = ObservedToggles()
        let document = PolicyConfigDocument(url: url)
        let watcher = ConfigDirectoryWatcher(file: url, queue: DispatchQueue(label: "test.config-watch")) {
            observed.record((try? document.load())?.menuBarToggles["a"])
        }
        try watcher.start()
        defer { watcher.cancel() }
        #expect(watcher.isWatching)

        // 세 번 연달아 원자 교체한다. 파일 fd 에 묶인 감시라면 첫 교체 뒤로 귀머거리가 된다.
        for value in [false, true, false] {
            observed.reset()
            try writeToggle(value, to: url)
            #expect(await observed.waitFor(value), "원자 재작성 뒤 값 \(value) 을 관측하지 못했다")
        }
        let inodeAfter = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int
        #expect(inodeBefore != inodeAfter, "재작성이 inode 를 바꾸지 않았다 — 시험의 전제가 서지 않는다")
    }

    /// 편집기가 제자리에서 고쳐 inode 가 그대로여도 듣는다.
    @Test func watchHearsInPlaceEdits() async throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(AppLayout.configFileName)
        try writeToggle(true, to: url)

        let observed = ObservedToggles()
        let document = PolicyConfigDocument(url: url)
        let watcher = ConfigDirectoryWatcher(file: url, queue: DispatchQueue(label: "test.config-watch")) {
            observed.record((try? document.load())?.menuBarToggles["a"])
        }
        try watcher.start()
        defer { watcher.cancel() }

        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: JSONSerialization.data(
            withJSONObject: ["accounts": ["a": ["showInMenuBar": false]]]))
        try handle.close()
        #expect(await observed.waitFor(false), "제자리 편집을 관측하지 못했다")
    }

    /// 파일이 아직 없는 디렉터리를 감시하다가 파일이 생기면 듣는다.
    @Test func watchHearsFileCreation() async throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(AppLayout.configFileName)

        let observed = ObservedToggles()
        let document = PolicyConfigDocument(url: url)
        let watcher = ConfigDirectoryWatcher(file: url, queue: DispatchQueue(label: "test.config-watch")) {
            observed.record((try? document.load())?.menuBarToggles["a"])
        }
        try watcher.start()
        defer { watcher.cancel() }

        try writeToggle(false, to: url)
        #expect(await observed.waitFor(false))
    }

    @Test func missingDirectoryFailsToStart() {
        let url = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/cc-swap.config.json")
        let watcher = ConfigDirectoryWatcher(file: url, queue: DispatchQueue(label: "test.config-watch")) {}
        #expect(throws: ConfigDirectoryWatcher.WatchError.self) { try watcher.start() }
        #expect(!watcher.isWatching)
    }
}
