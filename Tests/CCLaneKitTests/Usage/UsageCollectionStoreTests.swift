import Foundation
import Testing
@testable import CCLaneKit

/// 수집 상태 파일. 임시 디렉터리 안에서만 쓰고 읽는다.
@Suite struct UsageCollectionStoreTests {
    private static func sample() -> UsageCollectionState {
        UsageCollectionState(accounts: [
            "a": UsageCollectionEntry(
                configDir: "/acct/a",
                lastSuccess: UsageCollectionSuccess(
                    fiveHour: UsageCollectionWindow(utilization: 0.25, resetsAtEpoch: 1_800_003_600),
                    sevenDay: UsageCollectionWindow(utilization: 0.5, resetsAtEpoch: nil),
                    observedAtEpoch: 1_800_000_000),
                lastAttemptAtEpoch: 1_800_000_000, lastReason: nil, nextAttemptAtEpoch: 1_800_000_300,
                consecutiveFailures: 0),
            "b": UsageCollectionEntry(configDir: "/acct/b/", lastSuccess: nil, lastAttemptAtEpoch: 1_800_000_010,
                                      lastReason: .rateLimited, nextAttemptAtEpoch: 1_800_000_610,
                                      consecutiveFailures: 2),
        ])
    }

    @Test func roundTripsThroughTheFile() throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let file = directory.appendingPathComponent(UsageCollectionStore.fileName)
        try UsageCollectionStore.write(Self.sample(), to: file)
        #expect(UsageCollectionStore.load(from: file) == Self.sample())
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func fileCarriesTheSchemaAndSnakeCaseKeys() throws {
        let data = UsageCollectionStore.encode(Self.sample())
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["schema"] as? String == "cc-lane-usage-collection v1")
        let accounts = try #require(object["accounts"] as? [String: Any])
        let b = try #require(accounts["b"] as? [String: Any])
        #expect(Set(b.keys) == ["config_dir", "last_success", "last_attempt_at_epoch", "last_reason",
                                "next_attempt_at_epoch", "consecutive_failures"])
        #expect(b["last_reason"] as? String == "rate-limited")
        #expect(b["last_success"] is NSNull)
        let a = try #require(accounts["a"] as? [String: Any])
        let success = try #require(a["last_success"] as? [String: Any])
        #expect(Set(success.keys) == ["five_hour", "seven_day", "observed_at_epoch"])
        let week = try #require(success["seven_day"] as? [String: Any])
        #expect(week["resets_at_epoch"] is NSNull)
    }

    @Test func reasonSpellingsAreTheClosedList() {
        #expect(UsageCollectionReason.allCases.map(\.rawValue) == [
            "credential-missing", "credential-unreadable", "token-expired", "refresh-failed",
            "refresh-write-failed", "unauthorized", "rate-limited", "http-error", "network-error", "parse-error",
        ])
    }

    @Test func entriesThatNoLongerMatchTheInventoryAreDropped() {
        let inventory = [
            BorrowPolicyFixture.account("a", configDir: "/acct/a"),
            BorrowPolicyFixture.account("b", configDir: "/acct/b"),
        ]
        let reconciled = Self.sample().reconciled(with: inventory)
        #expect(Set(reconciled.accounts.keys) == ["a"])
        #expect(Self.sample().reconciled(with: []).accounts.isEmpty)
    }

    @Test func unknownReasonDropsOnlyThatEntry() {
        let text = """
            {"schema":"cc-lane-usage-collection v1","accounts":{
              "a":{"config_dir":"/acct/a","last_success":null,"last_attempt_at_epoch":1,"last_reason":"weird",
                   "next_attempt_at_epoch":2,"consecutive_failures":1},
              "b":{"config_dir":"/acct/b","last_success":null,"last_attempt_at_epoch":1,"last_reason":"parse-error",
                   "next_attempt_at_epoch":2,"consecutive_failures":1}}}
            """
        let state = UsageCollectionStore.decode(Data(text.utf8))
        #expect(Set(state.accounts.keys) == ["b"])
        #expect(state.accounts["b"]?.lastReason == .parseError)
    }

    @Test(arguments: [
        "",
        "not json",
        "[]",
        "{\"schema\":\"cc-lane-usage-collection v2\",\"accounts\":{}}",
        "{\"accounts\":{}}",
        "{\"schema\":\"cc-lane-usage-collection v1\",\"accounts\":{\"a\":{\"config_dir\":1}}}",
    ])
    func brokenFilesStartEmpty(_ text: String) {
        #expect(UsageCollectionStore.decode(Data(text.utf8)).accounts.isEmpty)
    }

    @Test func missingFileStartsEmpty() throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        #expect(UsageCollectionStore.load(from: directory.appendingPathComponent("absent.json")).accounts.isEmpty)
    }
}
