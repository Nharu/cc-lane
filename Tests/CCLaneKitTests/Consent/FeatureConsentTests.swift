import Foundation
import Testing
@testable import CCLaneKit

/// 동의 기록. 현재 판 이상의 기록만 동의이고, 쓰기는 다른 키를 보존한다.
@Suite(.offPool) struct FeatureConsentTests {
    private let trash = FixtureTrash()

    private func consentFile(_ text: String?) throws -> FeatureConsent {
        let dir = testTemporaryRoot
            .appendingPathComponent("cc-lane-feature-consent-\(UUID().uuidString)", isDirectory: true)
        trash.track(dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("cc-swap.config.json")
        if let text { try Data(text.utf8).write(to: file) }
        return FeatureConsent(file: file)
    }

    private func object(at url: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @Test func recordPreservesOtherKeysAndIsOwnerOnly() throws {
        let original = """
        {"interactiveReserve": 1, "lanes": {"cc": {"pool": [{"slug": "a", "priority": 1}]}},
         "borrow": {"enabled": true, "note": "keep"}, "menu": {"accountSort": "weeklyRoom"},
         "consent": {"borrow-start": {"version": 1, "acceptedAt": "2026-01-01T00:00:00Z"}}}
        """
        let subject = try consentFile(original)
        #expect(!subject.hasCurrent(.autoSwap))
        try subject.record(.autoSwap, at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(subject.hasCurrent(.autoSwap))
        #expect(subject.hasCurrent(.borrowStart))

        let written = try object(at: subject.file)
        #expect(written["interactiveReserve"] as? Int == 1)
        let pool = ((written["lanes"] as? [String: Any])?["cc"] as? [String: Any])?["pool"] as? [[String: Any]]
        #expect(pool?.first?["slug"] as? String == "a")
        let borrow = try #require(written["borrow"] as? [String: Any])
        #expect(borrow.count == 2)
        #expect(borrow["enabled"] as? Bool == true)
        #expect(borrow["note"] as? String == "keep")
        #expect(written["menu"] as? [String: String] == ["accountSort": "weeklyRoom"])
        let consent = try #require(written["consent"] as? [String: Any])
        let autoSwap = try #require(consent["auto-swap"] as? [String: Any])
        #expect(autoSwap["version"] as? Int == 1)
        #expect(autoSwap["acceptedAt"] as? String == "2027-01-15T08:00:00Z")
        #expect((consent["borrow-start"] as? [String: Any])?["acceptedAt"] as? String == "2026-01-01T00:00:00Z")

        let attributes = try FileManager.default.attributesOfItem(atPath: subject.file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func recordCreatesAMissingFile() throws {
        let subject = try consentFile(nil)
        try subject.record(.profileCheck, at: Date(timeIntervalSince1970: 0))
        #expect(subject.hasCurrent(.profileCheck))
        let written = try object(at: subject.file)
        #expect(Set(written.keys) == ["consent"])
    }

    /// 동의 시각은 UTC ISO 8601 이다.
    @Test func acceptedAtIsUTCISO8601() throws {
        let subject = try consentFile("{}")
        try subject.record(.autoLending, at: Date(timeIntervalSince1970: 1_700_000_000))
        let consent = try #require(try object(at: subject.file)["consent"] as? [String: Any])
        let stamp = try #require((consent["auto-lending"] as? [String: Any])?["acceptedAt"] as? String)
        #expect(stamp == "2023-11-14T22:13:20Z")
        #expect(ISO8601DateFormatter().date(from: stamp) == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test(arguments: [
        (0 as Int64, false),
        (1 as Int64, true),
        (2 as Int64, true),
    ])
    func onlyACurrentOrNewerVersionCounts(version: Int64, current: Bool) throws {
        #expect(RiskNotices.notice(.autoSwap).version == 1)
        let subject = try consentFile(#"{"consent":{"auto-swap":{"version":\#(version),"acceptedAt":"2026-01-01T00:00:00Z"}}}"#)
        #expect(subject.hasCurrent(.autoSwap) == current)
    }

    @Test(arguments: [
        #"{"consent":true}"#,
        #"{"consent":["auto-swap"]}"#,
        #"{"consent":{"auto-swap":true}}"#,
        #"{"consent":{"auto-swap":{"version":"1","acceptedAt":"2026-01-01T00:00:00Z"}}}"#,
        #"{"consent":{"auto-swap":{"version":1.5,"acceptedAt":"2026-01-01T00:00:00Z"}}}"#,
        #"{"consent":{"auto-swap":{"acceptedAt":"2026-01-01T00:00:00Z"}}}"#,
        #"{"consent":{"auto-swap":{"version":1}}}"#,
        #"{"consent":{"auto-swap":{"version":1,"acceptedAt":1}}}"#,
        #"{"consent":{"auto-lending":{"version":1,"acceptedAt":"2026-01-01T00:00:00Z"}}}"#,
        #"{"autoSwap":{"enabled":true}}"#,
        "[1]",
        "{ \"consent\": ",
    ])
    func malformedConsentIsAbsent(text: String) throws {
        #expect(!(try consentFile(text).hasCurrent(.autoSwap)))
    }

    @Test func missingOrUnreadableFileHasNoConsent() throws {
        #expect(!(try consentFile(nil).hasCurrent(.autoSwap)))
        let dir = testTemporaryRoot
            .appendingPathComponent("cc-lane-feature-consent-\(UUID().uuidString)", isDirectory: true)
        trash.track(dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 디렉터리는 파일로 읽을 수 없다.
        #expect(!FeatureConsent(file: dir).hasCurrent(.autoSwap))
    }

    /// 키를 보존하며 바꿀 수 없는 자리면 던지고 파일을 바꾸지 않는다.
    @Test(arguments: [
        (#"{"consent":true}"#, FeatureConfigError.notAnObject("consent")),
        (#"{"consent":{"auto-swap":1}}"#, .notAnObject("consent.auto-swap")),
        ("[1]", .notAJSONObject),
        ("{ \"lanes\": ", .notAJSONObject),
    ])
    func unwritableShapeThrowsAndLeavesTheFile(text: String, error: FeatureConfigError) throws {
        let subject = try consentFile(text)
        #expect(throws: error) { try subject.record(.autoSwap, at: Date(timeIntervalSince1970: 0)) }
        #expect(try Data(contentsOf: subject.file) == Data(text.utf8))
    }

    /// 다시 기록하면 같은 항목을 현재 판과 새 시각으로 바꾸고, 낮은 판의 기록도 현재 판으로 올린다.
    @Test func rerecordRaisesAnOlderVersion() throws {
        let subject = try consentFile(#"{"consent":{"auto-swap":{"version":0,"acceptedAt":"2020-01-01T00:00:00Z"}}}"#)
        #expect(!subject.hasCurrent(.autoSwap))
        try subject.record(.autoSwap, at: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(subject.hasCurrent(.autoSwap))
        let consent = try #require(try object(at: subject.file)["consent"] as? [String: Any])
        #expect((consent["auto-swap"] as? [String: Any])?["acceptedAt"] as? String == "2023-11-14T22:13:20Z")
    }

    /// 다섯 고지는 모두 1판이고, 공통 머리를 앞에 둔다.
    @Test func noticesCarryTheCommonHead() {
        #expect(RiskNotices.all.map(\.id) == RiskNoticeID.allCases)
        for notice in RiskNotices.all {
            #expect(notice.version == 1)
            #expect(Array(notice.lines.prefix(RiskNotices.common.count)) == RiskNotices.common)
            #expect(notice.lines.count == RiskNotices.common.count + 1)
            for banned in ["한도를 늘", "우회", "무제한"] {
                #expect(!notice.lines.contains { $0.contains(banned) })
            }
        }
        #expect(RiskNotices.notice(.profileCheck).lines.last?.contains("api/oauth/profile") == true)
    }
}
