import Foundation
import Testing
@testable import CCLaneKit

/// 현재 판 `auto-swap` 동의를 담은 최상위 항목.
private let consent = #""consent":{"auto-swap":{"version":1,"acceptedAt":"2026-01-01T00:00:00Z"}}"#

/// 자동 스왑 스위치. 명시적 `true` 와 현재 판 `auto-swap` 동의가 함께 있을 때만 켜짐이고, 스위치를 해석할 수
/// 없으면 동의와 무관하게 꺼짐에 설정 문제다.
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
        (#"{}"#, AutoSwapSetting.disabled),
        (#"{\#(consent)}"#, .disabled),
        (#"{"lanes":{},"borrow":{"enabled":true}}"#, .disabled),
        (#"{"autoSwap":{},\#(consent)}"#, .disabled),
        (#"{"autoSwap":{"note":"x"},\#(consent)}"#, .disabled),
        (#"{"autoSwap":{"enabled":true}}"#, .disabled),
        (#"{"autoSwap":{"enabled":true},\#(consent)}"#, .enabled),
        (#"{"lanes":{},"autoSwap":{"enabled":true,"note":"x"},\#(consent)}"#, .enabled),
        (#"{"autoSwap":{"enabled":true},"consent":{"auto-swap":{"version":0,"acceptedAt":"2026-01-01T00:00:00Z"}}}"#,
         .disabled),
        (#"{"autoSwap":{"enabled":true},"consent":{"auto-lending":{"version":1,"acceptedAt":"2026-01-01T00:00:00Z"}}}"#,
         .disabled),
        (#"{"autoSwap":{"enabled":true},"consent":true}"#, .disabled),
        (#"{"autoSwap":{"enabled":true},"consent":{"auto-swap":"yes"}}"#, .disabled),
        (#"{"autoSwap":{"enabled":true},"consent":{"auto-swap":{"version":"1","acceptedAt":"2026-01-01T00:00:00Z"}}}"#,
         .disabled),
        (#"{"autoSwap":{"enabled":false},\#(consent)}"#, .disabled),
        (#"{"lanes":{},"autoSwap":{"enabled":false,"note":"x"}}"#, .disabled),
        (#"{"autoSwap":{"enabled":1}}"#, .invalid(.enabledNotABool)),
        (#"{"autoSwap":{"enabled":1},\#(consent)}"#, .invalid(.enabledNotABool)),
        (#"{"autoSwap":{"enabled":0}}"#, .invalid(.enabledNotABool)),
        (#"{"autoSwap":{"enabled":"false"}}"#, .invalid(.enabledNotABool)),
        (#"{"autoSwap":{"enabled":null},\#(consent)}"#, .invalid(.enabledNotABool)),
        (#"{"autoSwap":false}"#, .invalid(.autoSwapNotAnObject)),
        (#"{"autoSwap":null,\#(consent)}"#, .invalid(.autoSwapNotAnObject)),
        (#"{"autoSwap":[]}"#, .invalid(.autoSwapNotAnObject)),
        (#"{"autoSwap":true,"consent":true}"#, .invalid(.autoSwapNotAnObject)),
        (#"[{"autoSwap":{"enabled":true}}]"#, .invalid(.notAJSONObject)),
        ("{ \"autoSwap\": ", .invalid(.notAJSONObject)),
        ("", .invalid(.notAJSONObject)),
    ])
    func polarity(text: String, expected: AutoSwapSetting) throws {
        #expect(try switchFile(text).read() == expected)
        #expect(AutoSwapSwitch.setting(Data(text.utf8)) == expected)
    }

    @Test func missingFileIsOff() throws {
        #expect(try switchFile(nil).read() == .disabled)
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
        try Data(#"{"autoSwap":{"enabled":true},\#(consent)}"#.utf8).write(to: subject.file)
        #expect(subject.read() == .enabled)
        try Data(#"{"autoSwap":{"enabled":true}}"#.utf8).write(to: subject.file)
        #expect(subject.read() == .disabled)
    }

    /// `FeatureConsent` 로 기록한 동의와 `FeatureSwitch` 로 켠 스위치를 이 해석기가 켜짐으로 읽는다.
    @Test func consentAndSwitchWrittenByTheKitTurnItOn() throws {
        let subject = try switchFile(nil)
        try FeatureSwitch(feature: .autoSwap, file: subject.file).setEnabled(true)
        #expect(subject.read() == .disabled)
        try FeatureConsent(file: subject.file).record(.autoSwap, at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(subject.read() == .enabled)
        try FeatureSwitch(feature: .autoSwap, file: subject.file).setEnabled(false)
        #expect(subject.read() == .disabled)
    }
}
