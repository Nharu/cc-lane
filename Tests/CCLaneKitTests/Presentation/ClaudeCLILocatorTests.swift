import Testing
import Foundation

/// 등록 창의 `claude` 위치 찾기 — 고정 후보 순서, 실행 가능한 일반 파일만, 셸 질의는 후보가 모두 없을 때 한 번.
@Suite(.offPool) struct ClaudeCLILocatorTests {
    private static let home = "/Users/fixture"

    /// 셸 질의를 부른 횟수.
    private final class QueryCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func bump() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private func locator(executable: Set<String>, answer: String?, count: QueryCount) -> ClaudeCLILocator {
        ClaudeCLILocator(home: Self.home, isExecutableFile: { executable.contains($0) },
                         loginShellQuery: { count.bump(); return answer })
    }

    @Test func picksTheFirstExecutableCandidateInOrder() {
        let candidates = ClaudeCLILocator.candidates(home: Self.home)
        #expect(candidates == [Self.home + "/.local/bin/claude", "/opt/homebrew/bin/claude",
                               "/usr/local/bin/claude", Self.home + "/.claude/local/claude"])
        let count = QueryCount()
        #expect(locator(executable: Set(candidates), answer: nil, count: count).locate() == candidates[0])
        #expect(locator(executable: Set(candidates.dropFirst(2)), answer: nil, count: count).locate()
                    == candidates[2])
    }

    @Test func skipsDirectoriesAndFilesWithoutTheExecuteBit() throws {
        let root = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("dir", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let plain = root.appendingPathComponent("plain")
        try Data("x".utf8).write(to: plain)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plain.path)
        let runnable = root.appendingPathComponent("runnable")
        try Data("#!/bin/sh\n".utf8).write(to: runnable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runnable.path)

        #expect(!ClaudeCLILocator.isExecutableRegularFile(directory.path))
        #expect(!ClaudeCLILocator.isExecutableRegularFile(plain.path))
        #expect(!ClaudeCLILocator.isExecutableRegularFile(root.appendingPathComponent("absent").path))
        #expect(ClaudeCLILocator.isExecutableRegularFile(runnable.path))

        // 앞 두 후보가 검사에 떨어지면 셋째를 고른다.
        let candidates = ClaudeCLILocator.candidates(home: Self.home)
        let count = QueryCount()
        let found = ClaudeCLILocator(home: Self.home, isExecutableFile: { path in
            switch path {
            case candidates[0]: return ClaudeCLILocator.isExecutableRegularFile(directory.path)
            case candidates[1]: return ClaudeCLILocator.isExecutableRegularFile(plain.path)
            case candidates[2]: return ClaudeCLILocator.isExecutableRegularFile(runnable.path)
            default: return false
            }
        }, loginShellQuery: { count.bump(); return nil }).locate()
        #expect(found == candidates[2])
        #expect(count.value == 0)
    }

    @Test func doesNotAskTheShellWhenACandidateMatches() {
        let count = QueryCount()
        let last = ClaudeCLILocator.candidates(home: Self.home).last!
        #expect(locator(executable: [last], answer: "/elsewhere/claude", count: count).locate() == last)
        #expect(count.value == 0)
    }

    @Test func asksTheShellOnceAndUsesOnlyAnExecutableAbsolutePath() {
        let shellPath = "/elsewhere/bin/claude"
        for (answer, expected) in [
            ("\(shellPath)\n", shellPath as String?),
            ("profile noise\n\(shellPath)\n", shellPath),
            ("", nil),
            ("claude\n", nil),
            ("bin/claude\n", nil),
            ("/not/executable/claude\n", nil),
        ] as [(String?, String?)] + [(nil, nil)] {
            let count = QueryCount()
            let found = locator(executable: [shellPath], answer: answer, count: count).locate()
            #expect(found == expected, "\(String(describing: answer))")
            #expect(count.value == 1, "\(String(describing: answer))")
        }
    }
}
