import Foundation
import Testing
@testable import CCLaneKit

/// 차용 스위치. 명시적 `true` 만 켜짐이고, 쓰기는 다른 키를 보존한다.
@Suite struct BorrowSwitchTests {
    private let trash = FixtureTrash()

    private func directory() throws -> URL {
        let url = testTemporaryRoot
            .appendingPathComponent("cc-lane-borrow-switch-\(UUID().uuidString)", isDirectory: true)
        trash.track(url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func switchFile(_ text: String?) throws -> (BorrowSwitch, URL) {
        let dir = try directory()
        let file = dir.appendingPathComponent("cc-swap.config.json")
        if let text { try Data(text.utf8).write(to: file) }
        return (BorrowSwitch(file: file), dir)
    }

    @Test(arguments: [
        (#"{"borrow":{"enabled":true}}"#, true),
        (#"{"lanes":{},"borrow":{"enabled":true,"note":"x"}}"#, true),
        (#"{"borrow":{"enabled":false}}"#, false),
        (#"{"borrow":{"enabled":1}}"#, false),
        (#"{"borrow":{"enabled":"true"}}"#, false),
        (#"{"borrow":true}"#, false),
        (#"{"borrow":{}}"#, false),
        (#"{"lanes":{}}"#, false),
        (#"[{"borrow":{"enabled":true}}]"#, false),
        ("{ \"borrow\": ", false),
    ])
    func onlyExplicitTrueIsOn(text: String, enabled: Bool) throws {
        let (subject, dir) = try switchFile(text)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(subject.isEnabled() == enabled)
    }

    @Test func missingFileIsOff() throws {
        let (subject, dir) = try switchFile(nil)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(!subject.isEnabled())
    }

    @Test func unreadableFileIsOff() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 디렉터리는 파일로 읽을 수 없다.
        #expect(!BorrowSwitch(file: dir).isEnabled())
    }

    @Test func writePreservesOtherKeys() throws {
        let original = """
        {"interactiveReserve": 1, "lanes": {"cc": {"pool": [{"slug": "a", "priority": 1}]}},
         "accounts": {"a": {"showInMenuBar": false}}, "borrow": {"note": "keep"}}
        """
        let (subject, dir) = try switchFile(original)
        defer { try? FileManager.default.removeItem(at: dir) }
        try subject.setEnabled(true)
        #expect(subject.isEnabled())
        let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: subject.file)) as? [String: Any])
        #expect(written["interactiveReserve"] as? Int == 1)
        let pool = ((written["lanes"] as? [String: Any])?["cc"] as? [String: Any])?["pool"] as? [[String: Any]]
        #expect(pool?.first?["slug"] as? String == "a")
        #expect(((written["accounts"] as? [String: Any])?["a"] as? [String: Any])?["showInMenuBar"] as? Bool == false)
        let borrow = try #require(written["borrow"] as? [String: Any])
        #expect(borrow["note"] as? String == "keep")
        #expect(borrow["enabled"] as? Bool == true)

        try subject.setEnabled(false)
        #expect(!subject.isEnabled())
    }

    @Test func writeCreatesMissingFile() throws {
        let (subject, dir) = try switchFile(nil)
        defer { try? FileManager.default.removeItem(at: dir) }
        try subject.setEnabled(true)
        #expect(subject.isEnabled())
    }

    @Test func brokenDocumentIsNotOverwritten() throws {
        let broken = "{ \"lanes\": "
        let (subject, dir) = try switchFile(broken)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: BorrowSwitchError.notAJSONObject) { try subject.setEnabled(true) }
        #expect(try String(contentsOf: subject.file, encoding: .utf8) == broken)
    }
}
