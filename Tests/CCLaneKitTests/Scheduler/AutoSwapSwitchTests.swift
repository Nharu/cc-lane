import Foundation
import Testing
@testable import CCLaneKit

/// 자동 스왑 스위치. 기본 켜짐이고 명시적 `false` 만 끄며, 해석할 수 없으면 꺼짐에 설정 문제다.
@Suite struct AutoSwapSwitchTests {
    private let trash = FixtureTrash()

    private func directory() throws -> URL {
        let url = testTemporaryRoot
            .appendingPathComponent("cc-lane-auto-swap-switch-\(UUID().uuidString)", isDirectory: true)
        trash.track(url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func switchFile(_ text: String?) throws -> AutoSwapSwitch {
        let file = try directory().appendingPathComponent("cc-swap.config.json")
        if let text { try Data(text.utf8).write(to: file) }
        return AutoSwapSwitch(file: file)
    }

    @Test(arguments: [
        (#"{}"#, AutoSwapSetting.enabled),
        (#"{"lanes":{},"borrow":{"enabled":false}}"#, .enabled),
        (#"{"autoSwap":{}}"#, .enabled),
        (#"{"autoSwap":{"note":"x"}}"#, .enabled),
        (#"{"autoSwap":{"enabled":true}}"#, .enabled),
        (#"{"autoSwap":{"enabled":false}}"#, .disabled),
        (#"{"lanes":{},"autoSwap":{"enabled":false,"note":"x"}}"#, .disabled),
        (#"{"autoSwap":{"enabled":1}}"#, .invalid(.enabledNotABool)),
        (#"{"autoSwap":{"enabled":0}}"#, .invalid(.enabledNotABool)),
        (#"{"autoSwap":{"enabled":"false"}}"#, .invalid(.enabledNotABool)),
        (#"{"autoSwap":{"enabled":null}}"#, .invalid(.enabledNotABool)),
        (#"{"autoSwap":false}"#, .invalid(.autoSwapNotAnObject)),
        (#"{"autoSwap":null}"#, .invalid(.autoSwapNotAnObject)),
        (#"{"autoSwap":[]}"#, .invalid(.autoSwapNotAnObject)),
        (#"[{"autoSwap":{"enabled":true}}]"#, .invalid(.notAJSONObject)),
        ("{ \"autoSwap\": ", .invalid(.notAJSONObject)),
        ("", .invalid(.notAJSONObject)),
    ])
    func polarity(text: String, expected: AutoSwapSetting) throws {
        #expect(try switchFile(text).read() == expected)
    }

    @Test func missingFileIsOn() throws {
        #expect(try switchFile(nil).read() == .enabled)
    }

    @Test func unreadableFileIsOffWithAProblem() throws {
        // 디렉터리는 파일로 읽을 수 없다.
        #expect(AutoSwapSwitch(file: try directory()).read() == .invalid(.readFailed))
    }

    @Test func onlyEnabledReadsAsOn() {
        #expect(AutoSwapSetting.enabled.isEnabled)
        #expect(!AutoSwapSetting.disabled.isEnabled)
        #expect(!AutoSwapSetting.invalid(.readFailed).isEnabled)
    }

    /// 매번 디스크에서 새로 읽는다.
    @Test func readsTheFileAfresh() throws {
        let subject = try switchFile(#"{"autoSwap":{"enabled":false}}"#)
        #expect(subject.read() == .disabled)
        try Data(#"{"autoSwap":{"enabled":true}}"#.utf8).write(to: subject.file)
        #expect(subject.read() == .enabled)
    }
}
