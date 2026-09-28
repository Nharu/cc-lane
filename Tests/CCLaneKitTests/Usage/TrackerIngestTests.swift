import Testing
import Foundation
@testable import CCLaneKit

/// 트래커 plist 인입. plist 는 전부 시험이 임시 디렉터리에 만든 픽스처다.
@Suite struct TrackerIngestTests {
    private let trash = FixtureTrash()

    private func read(_ fixture: UsageFixture) -> TrackerReading {
        TrackerIngest(plist: fixture.trackerPlist).read(now: UsageFixture.now)
    }

    private func decimal(_ text: String) -> Decimal { Decimal(string: text)! }

    // MARK: - 추출과 파싱

    @Test func dataPayloadIsParsed() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeTracker("[\(UsageFixture.profile())]")
        let reading = read(fixture)
        #expect(reading.status == .ok)
        let row = try #require(reading.rows.first)
        #expect(reading.rows.count == 1)
        #expect(row.orgHash == OrgHash(organizationUUID: UsageFixture.orgA))
        #expect(row.weekly == TrackerWindow(utilization: decimal("0.45"),
                                            resetsAtEpoch: UsageFixture.nowEpoch + 86_400))
        #expect(row.session == TrackerWindow(utilization: decimal("0.125"),
                                             resetsAtEpoch: UsageFixture.nowEpoch + 3600))
        #expect(row.lastUpdatedEpoch == UsageFixture.nowEpoch - 60)
    }

    @Test func base64StringPayloadIsParsed() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeTracker("[\(UsageFixture.profile())]", asBase64String: true)
        let reading = read(fixture)
        #expect(reading.status == .ok)
        #expect(reading.rows.count == 1)
    }

    @Test func objectPayloadRowsAreItsValuesInOrder() throws {
        let payload = "{\"first\": \(UsageFixture.profile(org: UsageFixture.orgB)), "
            + "\"second\": \(UsageFixture.profile(org: UsageFixture.orgA))}"
        let rows = TrackerIngest.rows(Data(payload.utf8))
        #expect(rows.map(\.orgHash) == [OrgHash(organizationUUID: UsageFixture.orgB),
                                        OrgHash(organizationUUID: UsageFixture.orgA)])
    }

    @Test func rowsWithoutNumericWeeklyPercentageAreDropped() {
        let payload = "[\(UsageFixture.profile(org: UsageFixture.orgA, weekly: "\"45\"")), "
            + "\(UsageFixture.profile(org: UsageFixture.orgB)), {\"name\": \"no usage\"}, 7]"
        let rows = TrackerIngest.rows(Data(payload.utf8))
        #expect(rows.map(\.orgHash) == [OrgHash(organizationUUID: UsageFixture.orgB)])
    }

    @Test func missingSessionPercentageLeavesSessionWindowAbsent() {
        let rows = TrackerIngest.rows(Data("[\(UsageFixture.profile(session: nil))]".utf8))
        #expect(rows.count == 1)
        #expect(rows.first?.session == nil)
    }

    @Test func percentagesBecomeExactUnclampedFractions() {
        let cases: [(token: String, fraction: String)] = [
            ("45", "0.45"), ("112.5", "1.125"), ("100", "1"), ("0", "0"), ("33.3", "0.333"), ("4.5e1", "0.45"),
        ]
        for (token, fraction) in cases {
            let rows = TrackerIngest.rows(Data("[\(UsageFixture.profile(weekly: token))]".utf8))
            #expect(rows.first?.weekly.utilization == decimal(fraction), "\(token)")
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

    /// 트래커 시각은 2001-01-01 기준이다. 오프셋을 빠뜨리면 60초 전 갱신이 약 31년 전으로 읽혀 걸러진다.
    @Test func cocoaOffsetIsAppliedBeforeLiveness() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeTracker("[\(UsageFixture.profile(updatedAgo: 60))]")
        #expect(read(fixture).status == .ok)
        // 유닉스 epoch 를 그대로 적은 행은 오프셋이 한 번 더 더해져 미래가 되므로, 생존 비교가
        // 오프셋을 뺀 원값이 아니라 오프셋을 더한 값으로 이뤄지는지 반대 방향으로도 본다.
        let unixStamped = "[{\"organizationId\": \"\(UsageFixture.orgA)\", \"claudeUsage\": "
            + "{\"weeklyPercentage\": 45, \"lastUpdated\": \(Int64(UsageFixture.nowEpoch - 60))}}]"
        let rows = TrackerIngest.rows(Data(unixStamped.utf8))
        #expect(rows.first?.lastUpdatedEpoch == UsageFixture.nowEpoch - 60 + TrackerIngest.cocoaEpochOffset)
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
