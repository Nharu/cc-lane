import Foundation
import Testing
@testable import CCLaneKit

/// 기능 스위치. 명시적 `true` 와 현재 판 동의가 함께 있을 때만 켜짐이고, 쓰기는 다른 키를 보존한다.
@Suite(.offPool) struct FeatureSwitchTests {
    private let trash = FixtureTrash()

    private func directory() throws -> URL {
        let url = testTemporaryRoot
            .appendingPathComponent("cc-lane-feature-switch-\(UUID().uuidString)", isDirectory: true)
        trash.track(url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func configFile(_ text: String?) throws -> URL {
        let file = try directory().appendingPathComponent("cc-swap.config.json")
        if let text { try Data(text.utf8).write(to: file) }
        return file
    }

    private static func consent(_ feature: Feature, version: Int64 = 1) -> String {
        #""consent":{"\#(feature.id)":{"version":\#(version),"acceptedAt":"2026-01-01T00:00:00Z"}}"#
    }

    private func object(at url: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @Test(arguments: Feature.allCases)
    func onlyAnExplicitTrueWithCurrentConsentIsOn(feature: Feature) throws {
        let key = feature.rawValue
        let cases: [(String?, FeatureState)] = [
            (nil, .off),
            ("{}", .off),
            (#"{\#(Self.consent(feature))}"#, .off),
            (#"{"\#(key)":{},\#(Self.consent(feature))}"#, .off),
            (#"{"\#(key)":{"enabled":false},\#(Self.consent(feature))}"#, .off),
            (#"{"\#(key)":{"enabled":1},\#(Self.consent(feature))}"#, .off),
            (#"{"\#(key)":{"enabled":"true"},\#(Self.consent(feature))}"#, .off),
            (#"{"\#(key)":true,\#(Self.consent(feature))}"#, .off),
            (#"{"\#(key)":{"enabled":true}}"#, .consentRequired),
            (#"{"\#(key)":{"enabled":true},\#(Self.consent(feature, version: 0))}"#, .consentRequired),
            (#"{"\#(key)":{"enabled":true},"consent":true}"#, .consentRequired),
            (#"{"\#(key)":{"enabled":true},\#(Self.consent(feature))}"#, .on),
            (#"{"\#(key)":{"enabled":true},\#(Self.consent(feature, version: 2))}"#, .on),
            ("[1]", .off),
            ("{ \"\(key)\": ", .off),
        ]
        for (text, expected) in cases {
            let subject = FeatureSwitch(feature: feature, file: try configFile(text))
            #expect(subject.state() == expected, "\(text ?? "(파일 없음)")")
            #expect(subject.isEffective() == (expected == .on))
            if let text { #expect(FeatureSwitch.state(of: feature, in: Data(text.utf8)) == expected) }
        }
    }

    /// 다른 기능의 동의는 이 기능을 켜지 않는다.
    @Test func consentIsPerFeature() throws {
        let file = try configFile(#"{"autoLending":{"enabled":true},\#(Self.consent(.autoSwap))}"#)
        #expect(FeatureSwitch(feature: .autoLending, file: file).state() == .consentRequired)
    }

    @Test func unreadableFileIsOff() throws {
        // 디렉터리는 파일로 읽을 수 없다.
        #expect(FeatureSwitch(feature: .autoSwap, file: try directory()).state() == .off)
    }

    /// 스위치 쓰기는 기능의 `enabled` 하나만 바꾸고 동의를 포함한 나머지를 보존한다.
    @Test(arguments: Feature.allCases)
    func writePreservesOtherKeys(feature: Feature) throws {
        let original = """
        {"interactiveReserve": 1, "borrow": {"enabled": true}, "menu": {"accountSort": "weeklyRoom"},
         "\(feature.rawValue)": {"note": "keep"}, \(Self.consent(feature))}
        """
        let file = try configFile(original)
        let subject = FeatureSwitch(feature: feature, file: file)
        #expect(subject.state() == .off)
        try subject.setEnabled(true)
        #expect(subject.state() == .on)

        let written = try object(at: file)
        #expect(written["interactiveReserve"] as? Int == 1)
        #expect((written["borrow"] as? [String: Any])?["enabled"] as? Bool == true)
        #expect(written["menu"] as? [String: String] == ["accountSort": "weeklyRoom"])
        let entry = try #require(written[feature.rawValue] as? [String: Any])
        #expect(entry["note"] as? String == "keep")
        #expect(entry["enabled"] as? Bool == true)
        let consent = try #require(written["consent"] as? [String: Any])
        #expect((consent[feature.id] as? [String: Any])?["version"] as? Int == 1)
        #expect(FeatureConsent(file: file).hasCurrent(feature.notice))

        try subject.setEnabled(false)
        #expect(subject.state() == .off)
        #expect(FeatureConsent(file: file).hasCurrent(feature.notice))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func writeCreatesAMissingFile() throws {
        let file = try configFile(nil)
        let subject = FeatureSwitch(feature: .profileCheck, file: file)
        try subject.setEnabled(true)
        #expect(subject.state() == .consentRequired)
        #expect(Set(try object(at: file).keys) == ["profileCheck"])
    }

    /// 기능 항목이 객체가 아니거나 문서가 객체가 아니면 던지고 파일을 바꾸지 않는다.
    @Test(arguments: [
        (#"{"autoSwap":true}"#, FeatureConfigError.notAnObject("autoSwap")),
        (#"{"autoSwap":[]}"#, .notAnObject("autoSwap")),
        ("[1]", .notAJSONObject),
        ("{ \"lanes\": ", .notAJSONObject),
    ])
    func unwritableShapeThrowsAndLeavesTheFile(text: String, error: FeatureConfigError) throws {
        let file = try configFile(text)
        #expect(throws: error) { try FeatureSwitch(feature: .autoSwap, file: file).setEnabled(true) }
        #expect(try Data(contentsOf: file) == Data(text.utf8))
    }

    /// 동의와 스위치를 루트 편집 함수로 묶으면 한 번의 쓰기로 켜진다.
    @Test func consentAndSwitchCombineInOneDocument() throws {
        var root = JSONObject()
        try FeatureConsent.record(.autoSwap, at: Date(timeIntervalSince1970: 0), in: &root)
        try FeatureSwitch.setEnabled(.autoSwap, true, in: &root)
        #expect(FeatureSwitch.state(of: .autoSwap, in: root) == .on)
        #expect(FeatureSwitch.state(of: .autoLending, in: root) == .off)
    }

    @Test func featureIDsFollowTheirNotices() {
        #expect(Feature.allCases.map(\.rawValue) == ["autoSwap", "autoLending", "profileCheck"])
        #expect(Feature.allCases.map(\.id) == ["auto-swap", "auto-lending", "profile-check"])
        #expect(Feature.allCases.map(\.notice) == [.autoSwap, .autoLending, .profileCheck])
    }

    // MARK: - 설정 파일 위치

    /// 위치 함수는 어느 계정 홈에서든 `<계정 홈>/.claude-cc/cc-swap.config.json` 을 내고, 마지막 성분은 앱의 설정
    /// 디렉터리 감시가 보는 이름과 같다.
    @Test(arguments: ["/Users/someone", "/tmp/fixture home", "/var/folders/x/y/z"])
    func policyConfigFileSitsUnderTheLaneDirectory(home: String) {
        let url = FeatureSwitch.policyConfigFile(accountHome: URL(fileURLWithPath: home, isDirectory: true))
        #expect(url.path == home + "/.claude-cc/cc-swap.config.json")
        #expect(url.lastPathComponent == AppLayout.configFileName)
        #expect(url.deletingLastPathComponent().lastPathComponent == ".claude-cc")
    }

    /// 앱의 경로 해석은 홈에 설정 파일 이름을 이어 붙이지 않고 위치 함수를 부른다. 앱 타깃은 시험 타깃이 링크하지
    /// 않으므로 소스를 읽어 잰다.
    @Test func appPathsTakeTheConfigFileFromTheLocationFunction() throws {
        let source = try String(
            contentsOf: packageRootDirectory().appendingPathComponent("Sources/CCLaneApp/AppPaths.swift"),
            encoding: .utf8)
        #expect(source.contains("FeatureSwitch.policyConfigFile("))
        #expect(!source.contains("cc-swap.config.json"))
        #expect(!source.contains("AppLayout.configFileName"))
    }
}
