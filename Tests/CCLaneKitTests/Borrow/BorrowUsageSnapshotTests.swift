import Foundation
import Testing
@testable import CCLaneKit

/// 사용량 디코더. 봉투와 행을 날것으로 내보내고, 결측은 `nil`, 모르는 키는 무시, 스키마가 다르면 실패다.
@Suite struct BorrowUsageSnapshotTests {
    private static func decode(_ text: String) -> BorrowUsageSnapshot? {
        BorrowUsageSnapshot.decode(Data(text.utf8))
    }

    @Test func decodesEnvelopeAndRows() throws {
        let snapshot = try #require(Self.decode("""
        {"schema":"cc-lane-usage v1","written_at_epoch":1800000000,"publish_interval_s":60,"accounts":[
          {"id":"cc","config_dir":"/home/.claude-cc","org_hash":"aaaa","login":"ok","status":null,
           "exhausted_until_epoch":null,
           "windows":{"five_hour":{"utilization":0.42,"resets_at_epoch":1800003600.5,
                                   "observed_at_epoch":1799999970,"source":"oauth-usage"},
                      "seven_day":{"utilization":1.07,"resets_at_epoch":null,
                                   "observed_at_epoch":1799999971.25,"source":"oauth-usage"}}}]}
        """))
        #expect(snapshot.writtenAtEpoch == 1_800_000_000)
        #expect(snapshot.publishIntervalSeconds == 60)
        #expect(snapshot.rows.count == 1)
        let row = try #require(snapshot.rows.first)
        #expect(row.id == "cc")
        #expect(row.configDir == "/home/.claude-cc")
        #expect(row.orgHash == "aaaa")
        #expect(row.fiveHour == BorrowUsageWindow(utilization: 0.42, observedAtEpoch: 1_799_999_970,
                                                  resetsAtEpoch: 1_800_003_600.5))
        #expect(row.sevenDay == BorrowUsageWindow(utilization: 1.07, observedAtEpoch: 1_799_999_971.25,
                                                  resetsAtEpoch: nil))
    }

    @Test func emptyWindowsAndNullOrgDecodeToNil() throws {
        let snapshot = try #require(Self.decode("""
        {"schema":"cc-lane-usage v1","written_at_epoch":5,"publish_interval_s":60,"accounts":[
          {"id":"u1","config_dir":"/acct/u1","org_hash":null,"windows":{"five_hour":null,"seven_day":null}},
          {"id":"u2","config_dir":"/acct/u2","org_hash":"","windows":{"five_hour":{"source":"oauth-usage"}}},
          {"id":"u3"}]}
        """))
        #expect(snapshot.rows.count == 3)
        #expect(snapshot.rows[0].orgHash == nil)
        #expect(snapshot.rows[0].fiveHour == nil)
        #expect(snapshot.rows[0].sevenDay == nil)
        #expect(snapshot.rows[1].orgHash == nil)
        #expect(snapshot.rows[1].fiveHour == BorrowUsageWindow(utilization: nil, observedAtEpoch: nil, resetsAtEpoch: nil))
        #expect(snapshot.rows[1].sevenDay == nil)
        #expect(snapshot.rows[2].configDir == nil)
        #expect(snapshot.rows[2].fiveHour == nil)
    }

    @Test func missingOrMistypedEnvelopeFieldsAreNil() throws {
        let missing = try #require(Self.decode(#"{"schema":"cc-lane-usage v1","accounts":[]}"#))
        #expect(missing.writtenAtEpoch == nil)
        #expect(missing.publishIntervalSeconds == nil)
        let mistyped = try #require(Self.decode(
            #"{"schema":"cc-lane-usage v1","written_at_epoch":"5","publish_interval_s":60.5,"accounts":{}}"#))
        #expect(mistyped.writtenAtEpoch == nil)
        #expect(mistyped.publishIntervalSeconds == nil)
        #expect(mistyped.rows.isEmpty)
    }

    @Test func schemaMismatchAndNonObjectFailDecode() {
        #expect(Self.decode(#"{"schema":"cc-lane-usage v2","written_at_epoch":5,"accounts":[]}"#) == nil)
        #expect(Self.decode(#"{"written_at_epoch":5,"accounts":[]}"#) == nil)
        #expect(Self.decode(#"[1,2]"#) == nil)
        #expect(Self.decode("not json") == nil)
    }

    @Test func unknownKeysAreIgnored() throws {
        let snapshot = try #require(Self.decode("""
        {"schema":"cc-lane-usage v1","extra":{"x":1},"written_at_epoch":7,"publish_interval_s":60,"accounts":[
          {"id":"u1","config_dir":"/acct/u1","org_hash":"bb","future":[1],
           "windows":{"five_hour":{"utilization":0.1,"observed_at_epoch":6,"resets_at_epoch":9,"extra":true},
                      "hourly":{"utilization":0.9}}}, 3]}
        """))
        #expect(snapshot.writtenAtEpoch == 7)
        #expect(snapshot.rows.count == 1)
        #expect(snapshot.rows[0].fiveHour == BorrowUsageWindow(utilization: 0.1, observedAtEpoch: 6, resetsAtEpoch: 9))
        #expect(snapshot.rows[0].sevenDay == nil)
    }

    @Test func fiveHourUnlimitedReadsOnlyTheUnlimitedState() throws {
        let snapshot = try #require(Self.decode("""
        {"schema":"cc-lane-usage v1","written_at_epoch":5,"publish_interval_s":60,"accounts":[
          {"id":"u1","windows":{"five_hour":null,"seven_day":null},
           "five_hour_limit":{"state":"unlimited","source":"auto"}},
          {"id":"u2","five_hour_limit":{"state":"limited","source":"manual"}},
          {"id":"u3","five_hour_limit":{"state":"unknown","source":"auto"}},
          {"id":"u4"},
          {"id":"u5","five_hour_limit":"unlimited"},
          {"id":"u6","five_hour_limit":{"state":true,"source":"auto"}},
          {"id":"u7","five_hour_limit":{"source":"manual"}}]}
        """))
        #expect(snapshot.rows.map(\.fiveHourUnlimited) == [true, false, false, false, false, false, false])
    }

    @Test func fixtureEncodingRoundTripsTheUnlimitedFlag() throws {
        let original = BorrowPolicyFixture.snapshot(writtenAt: 9, [
            BorrowPolicyFixture.row("u1", org: "a", five: nil, seven: nil, fiveHourUnlimited: true),
            BorrowPolicyFixture.row("u2", org: "b", five: nil, seven: nil),
        ])
        let decoded = try #require(BorrowUsageSnapshot.decode(BorrowPolicyFixture.encode(original)))
        #expect(decoded.rows.map(\.fiveHourUnlimited) == [true, false])
    }

    @Test func ccRowPrefersLaneDirectoryThenInventoryID() {
        let snapshot = BorrowPolicyFixture.snapshot(writtenAt: 1, [
            BorrowPolicyFixture.row("cc", org: "id", five: nil, seven: nil, configDir: "/elsewhere"),
            BorrowPolicyFixture.row("x", org: "dir", five: nil, seven: nil, configDir: "/lane"),
        ])
        #expect(snapshot.ccRow(laneConfigDir: "/lane")?.orgHash == "dir")
        #expect(snapshot.ccRow(laneConfigDir: "/missing")?.orgHash == "id")
        #expect(snapshot.ccRow(laneConfigDir: nil)?.orgHash == "id")
    }

    /// 레인에 든 계정을 알면 그 id 의 행만 답하고, 행이 없어도 레인 디렉터리 행으로 대신하지 않는다. 묶임이
    /// 없으면 레인 디렉터리 행, 풀을 읽지 못하면 행이 없다.
    @Test func laneRowFollowsTheAccountInTheLane() {
        let snapshot = BorrowPolicyFixture.snapshot(writtenAt: 1, [
            BorrowPolicyFixture.row("cc", org: "lane", five: nil, seven: nil, configDir: "/lane"),
            BorrowPolicyFixture.row("r1", org: "bound", five: nil, seven: nil, configDir: "/acct/r1"),
        ])
        func row(_ pool: PoolFile?) -> String?? {
            snapshot.laneRow(LaneOccupant(pool: pool, lane: .cc), laneConfigDir: "/lane").map(\.orgHash)
        }
        func pool(_ lane: String, _ slug: String) -> PoolFile {
            PoolFile(bindings: [PoolFile.Binding(lane: lane, slug: slug, generation: 1)])
        }
        #expect(row(pool("cc", "r1")) == "bound")
        #expect(row(pool("cc", "gone")) == nil)
        #expect(row(PoolFile()) == "lane")
        #expect(row(pool("other", "r1")) == "lane")
        #expect(row(nil) == nil)
    }
}
