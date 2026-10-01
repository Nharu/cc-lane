import Testing
import Foundation
@testable import CCLaneKit

/// 트래커 plist 인입. plist 는 전부 시험이 임시 디렉터리에 만든 픽스처다.
@Suite struct TrackerIngestTests {
    private let trash = FixtureTrash()

    private static let nowSeconds = Int64(UsageFixture.nowEpoch)

    private func read(_ fixture: UsageFixture, nowSeconds: Int64 = nowSeconds) -> TrackerReading {
        TrackerIngest(plist: fixture.trackerPlist).read(nowSeconds: nowSeconds)
    }

    // MARK: - 추출과 파싱

    @Test func dataPayloadIsParsedIntoRawValues() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeTracker("[\(UsageFixture.profile())]")
        let reading = read(fixture)
        #expect(reading.status == .ok)
        let row = try #require(reading.rows.first)
        #expect(reading.rows.count == 1)
        #expect(row.orgHash == OrgHash(organizationUUID: UsageFixture.orgA))
        #expect(row.weeklyPercentRaw == 45)
        #expect(row.sessionPercentRaw == 12.5)
        #expect(row.weeklyResetCocoa == UsageFixture.cocoa(UsageFixture.nowEpoch + 86_400))
        #expect(row.sessionResetCocoa == UsageFixture.cocoa(UsageFixture.nowEpoch + 3600))
        #expect(row.lastUpdatedCocoa == UsageFixture.cocoa(UsageFixture.nowEpoch - 60))
    }

    @Test func base64StringPayloadIsParsed() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeTracker("[\(UsageFixture.profile())]", asBase64String: true)
        let reading = read(fixture)
        #expect(reading.status == .ok)
        #expect(reading.rows.count == 1)
    }

    @Test func objectPayloadRowsAreItsValuesInOrder() {
        let payload = "{\"first\": \(UsageFixture.profile(org: UsageFixture.orgB)), "
            + "\"second\": \(UsageFixture.profile(org: UsageFixture.orgA))}"
        let rows = TrackerIngest.rows(Data(payload.utf8))
        #expect(rows?.map(\.orgHash) == [OrgHash(organizationUUID: UsageFixture.orgB),
                                         OrgHash(organizationUUID: UsageFixture.orgA)])
    }

    @Test func rowsWithoutNumericWeeklyPercentageAreSkipped() {
        let payload = "[\(UsageFixture.profile(org: UsageFixture.orgA, weekly: "\"45\"")), "
            + "\(UsageFixture.profile(org: UsageFixture.orgB)), {\"name\": \"no usage\"}]"
        let rows = TrackerIngest.rows(Data(payload.utf8))
        #expect(rows?.map(\.orgHash) == [OrgHash(organizationUUID: UsageFixture.orgB)])
    }

    @Test func missingSessionPercentageLeavesSessionRawAbsent() {
        let rows = TrackerIngest.rows(Data("[\(UsageFixture.profile(session: nil))]".utf8))
        #expect(rows?.count == 1)
        #expect(rows?.first?.sessionPercentRaw == nil)
    }

    /// 퍼센트는 나누지 않은 원시 `Double` 이다. 기대 비트는 구현이 아니라 따로 계산한 값이다.
    @Test func percentagesAreCarriedAsRawDoubles() {
        let cases: [(token: String, bits: UInt64)] = [
            ("45", 0x4046_8000_0000_0000), ("112.5", 0x405C_2000_0000_0000), ("100", 0x4059_0000_0000_0000),
            ("0", 0x0000_0000_0000_0000), ("33.3", 0x4040_A666_6666_6666), ("4.5e1", 0x4046_8000_0000_0000),
        ]
        for (token, bits) in cases {
            let rows = TrackerIngest.rows(Data("[\(UsageFixture.profile(weekly: token))]".utf8))
            #expect(rows?.first?.weeklyPercentRaw?.bitPattern == bits, "\(token)")
        }
    }

    // MARK: - 생존 판정

    @Test func staleBoundaryIsInclusiveAt1800Seconds() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeTracker("[\(UsageFixture.profile(org: UsageFixture.orgA, updatedAgo: 1800)), "
                                 + "\(UsageFixture.profile(org: UsageFixture.orgB, updatedAgo: 1801))]")
        let reading = read(fixture)
        #expect(reading.status == .ok)
        #expect(reading.rows.map(\.orgHash) == [OrgHash(organizationUUID: UsageFixture.orgA)])
    }

    /// 생존식은 오프셋을 `lastUpdated` 에 먼저 더한다. 참 나이가 1800 을 1e-7 초 넘는 행은 그 순서로는
    /// 나이가 정확히 1800 으로 반올림돼 살아 있고, 현재 시각에서 오프셋을 먼저 뺐다면 죽는다.
    @Test func livenessAddsTheOffsetToLastUpdatedFirst() throws {
        let fixture = try UsageFixture(trash: trash)
        let usage = "\"weeklyPercentage\": 10, \"lastUpdated\": 821690999.9999999"
        try fixture.writeTracker("[{\"organizationId\": \"\(UsageFixture.orgA)\", \"claudeUsage\": {\(usage)}}]")
        let reading = read(fixture)
        #expect(reading.status == .ok)
        #expect(reading.rows.count == 1)
        #expect(read(fixture, nowSeconds: Self.nowSeconds + 1).status == .parseError)
    }

    /// 트래커 시각은 2001-01-01 기준이다. 오프셋을 빠뜨리면 60초 전 갱신이 약 31년 전으로 읽혀 걸러진다.
    @Test func cocoaOffsetIsAppliedBeforeLiveness() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeTracker("[\(UsageFixture.profile(updatedAgo: 60))]")
        #expect(read(fixture).status == .ok)
        // 행은 트래커가 적은 Cocoa 원시 값을 그대로 든다 — 오프셋은 생존 판정과 창 구성에서만 더한다.
        let unixStamped = "[{\"organizationId\": \"\(UsageFixture.orgA)\", \"claudeUsage\": "
            + "{\"weeklyPercentage\": 45, \"lastUpdated\": \(Int64(UsageFixture.nowEpoch - 60))}}]"
        let rows = TrackerIngest.rows(Data(unixStamped.utf8))
        #expect(rows?.first?.lastUpdatedCocoa == UsageFixture.nowEpoch - 60)
    }

    @Test func rowWithoutLastUpdatedIsNeverAlive() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeTracker("[\(UsageFixture.profile(updatedAgo: nil))]", modifiedAgo: 3600)
        #expect(read(fixture) == .unavailable)
    }

    // MARK: - 네 실패, 두 이름

    @Test func missingPlistIsUnavailable() throws {
        let fixture = try UsageFixture(trash: trash)
        #expect(read(fixture) == .unavailable)
    }

    @Test func plistWithoutProfilesIsUnavailable() throws {
        let fixture = try UsageFixture(trash: trash)
        try FileManager.default.createDirectory(at: fixture.trackerPlist.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["other": 1], format: .xml, options: 0)
            .write(to: fixture.trackerPlist)
        #expect(read(fixture) == .unavailable)
    }

    @Test func fileThatIsNotAPlistIsUnavailable() throws {
        let fixture = try UsageFixture(trash: trash)
        try FileManager.default.createDirectory(at: fixture.trackerPlist.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("not a plist".utf8).write(to: fixture.trackerPlist)
        #expect(read(fixture) == .unavailable)
    }

    @Test func zeroNumericRowsIsParseError() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeTracker("[{\"name\": \"x\", \"claudeUsage\": {\"weeklyPercentage\": null}}]")
        #expect(read(fixture) == .parseError)
    }

    @Test func undecodablePayloadIsParseError() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeTracker("this is not json")
        #expect(read(fixture) == .parseError)
    }

    @Test func noLiveRowWithFreshPlistIsParseError() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeTracker("[\(UsageFixture.profile(updatedAgo: 7200))]", modifiedAgo: 10)
        #expect(read(fixture) == .parseError)
    }

    @Test func noLiveRowWithOldPlistIsUnavailable() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeTracker("[\(UsageFixture.profile(updatedAgo: 7200))]", modifiedAgo: 7200)
        #expect(read(fixture) == .unavailable)
    }
}
