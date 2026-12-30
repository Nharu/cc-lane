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
            "c": UsageCollectionEntry(configDir: "/acct/c", lastSuccess: nil, lastAttemptAtEpoch: 1_800_000_020,
                                      lastReason: .credentialUnreadable, nextAttemptAtEpoch: 1_800_003_620,
                                      consecutiveFailures: 1, lastFailureKind: .untrustedAccess),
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
                                "next_attempt_at_epoch", "consecutive_failures", "last_failure_kind"])
        #expect(b["last_reason"] as? String == "rate-limited")
        #expect(b["last_success"] is NSNull)
        #expect(b["last_failure_kind"] is NSNull)
        let c = try #require(accounts["c"] as? [String: Any])
        #expect(c["last_failure_kind"] as? String == "untrusted-access")
        let a = try #require(accounts["a"] as? [String: Any])
        #expect(a["last_failure_kind"] is NSNull)
        let success = try #require(a["last_success"] as? [String: Any])
        #expect(Set(success.keys) == ["five_hour", "seven_day", "observed_at_epoch"])
        let week = try #require(success["seven_day"] as? [String: Any])
        #expect(week["resets_at_epoch"] is NSNull)
    }

    // MARK: - 거부와 멈춤

    @Test func rejectionsAndStopRoundTripUnderTheirKeys() throws {
        let state = UsageCollectionState(accounts: [
            "a": UsageCollectionEntry(configDir: "/acct/a", lastAttemptAtEpoch: 5, lastReason: .unauthorized,
                                      nextAttemptAtEpoch: 305, consecutiveFailures: 3, authRejections: 3,
                                      stoppedAtEpoch: 5, stoppedCredential: "0123456789abcdef"),
        ])
        let data = UsageCollectionStore.encode(state)
        #expect(UsageCollectionStore.decode(data) == state)
        #expect(state.accounts["a"]?.isStopped == true)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let a = try #require((object["accounts"] as? [String: Any])?["a"] as? [String: Any])
        #expect(a["auth_rejections"] as? Int == 3)
        #expect(a["stopped_at_epoch"] as? Int == 5)
        #expect(a["stopped_credential"] as? String == "0123456789abcdef")
    }

    private static func stored(_ extra: String) -> UsageCollectionEntry? {
        let text = """
            {"schema":"cc-lane-usage-collection v1","accounts":{"a":{"config_dir":"/acct/a","last_success":null,
              "last_attempt_at_epoch":1,"last_reason":"unauthorized","next_attempt_at_epoch":2,
              "consecutive_failures":3\(extra)}}}
            """
        return UsageCollectionStore.decode(Data(text.utf8)).accounts["a"]
    }

    /// 거부와 멈춤의 칸이 없는 옛 파일은 거부 없음과 멈추지 않음으로 읽는다.
    @Test func fileWithoutTheStopFieldsReadsAsNotStopped() throws {
        let entry = try #require(Self.stored(""))
        #expect(entry.authRejections == 0)
        #expect(entry.stoppedAtEpoch == nil)
        #expect(entry.stoppedCredential == nil)
        #expect(!entry.isStopped)
        #expect(entry.consecutiveFailures == 3)
    }

    /// 멈춘 시각과 지문 가운데 하나만 있으면 멈추지 않은 것이다.
    @Test(arguments: [",\"auth_rejections\":3,\"stopped_at_epoch\":1",
                      ",\"auth_rejections\":3,\"stopped_credential\":\"0123456789abcdef\""])
    func halfWrittenStopReadsAsNotStopped(_ extra: String) throws {
        let entry = try #require(Self.stored(extra))
        #expect(entry.authRejections == 3)
        #expect(entry.stoppedAtEpoch == nil)
        #expect(entry.stoppedCredential == nil)
        #expect(!entry.isStopped)
    }

    @Test func negativeRejectionsDropTheEntry() {
        #expect(Self.stored(",\"auth_rejections\":-1") == nil)
    }

    @Test func reasonSpellingsAreTheClosedList() {
        #expect(UsageCollectionReason.allCases.map(\.rawValue) == [
            "credential-missing", "credential-unreadable", "token-expired", "refresh-failed",
            "refresh-write-failed", "unauthorized", "rate-limited", "http-error", "network-error", "parse-error",
        ])
    }

    @Test func failureKindSpellingsAreTheClosedList() {
        #expect(CredentialReadFailureKind.allCases.map(\.rawValue) == [
            "untrusted-access", "interaction-not-allowed", "timed-out", "keychain-locked", "command-failed",
            "native-failure", "empty-result", "entry-missing", "slot-unresolved", "unrecognized",
        ])
        #expect(CredentialReadFailureKind.allCases.filter(\.isDenial) == [.untrustedAccess, .interactionNotAllowed])
    }

    private static func stored(_ fields: String, next: Int64) -> UsageCollectionEntry? {
        let text = """
            {"schema":"cc-lane-usage-collection v1","accounts":{
              "a":{"config_dir":"/acct/a","last_success":null,\(fields),
                   "next_attempt_at_epoch":\(next),"consecutive_failures":4}}}
            """
        return UsageCollectionStore.decode(Data(text.utf8)).accounts["a"]
    }

    /// 종류를 모르는 옛 읽기 실패는 마지막 시도 300초 뒤에 다시 고른다. 더 이른 시각이 적혔으면 그대로 둔다.
    @Test func unreadableEntriesWithoutAKnownKindRetrySoon() throws {
        let attempted = "\"last_attempt_at_epoch\":1000,\"last_reason\":\"credential-unreadable\""
        for kind in ["", ",\"last_failure_kind\":null", ",\"last_failure_kind\":\"weird\""] {
            let late = try #require(Self.stored(attempted + kind, next: 2800))
            #expect(late.nextAttemptAtEpoch == 1300, "\(kind)")
            #expect(late.lastReason == .credentialUnreadable)
            #expect(late.lastFailureKind == nil)
            #expect(late.consecutiveFailures == 4)
            #expect(Self.stored(attempted + kind, next: 1200)?.nextAttemptAtEpoch == 1200, "\(kind)")
        }
        let known = try #require(Self.stored(attempted + ",\"last_failure_kind\":\"entry-missing\"", next: 2800))
        #expect(known.nextAttemptAtEpoch == 2800)
        #expect(known.lastFailureKind == .entryMissing)
    }

    /// 그 규칙은 읽기 실패에만 걸린다. 마지막 시도 시각이 없으면 적힌 시각을 그대로 읽는다.
    @Test func otherEntriesKeepTheirStoredNextAttempt() {
        #expect(Self.stored("\"last_attempt_at_epoch\":1000,\"last_reason\":\"credential-missing\"", next: 2800)?
            .nextAttemptAtEpoch == 2800)
        #expect(Self.stored("\"last_attempt_at_epoch\":1000,\"last_reason\":null", next: 2800)?.nextAttemptAtEpoch == 2800)
        #expect(Self.stored("\"last_attempt_at_epoch\":null,\"last_reason\":\"credential-unreadable\"", next: 2800)?
            .nextAttemptAtEpoch == 2800)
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
