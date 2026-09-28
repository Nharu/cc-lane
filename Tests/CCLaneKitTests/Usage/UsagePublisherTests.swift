import Testing
import Foundation
@testable import CCLaneKit

/// 사용량 발행기. 인벤토리·계정 디렉터리·트래커 plist·사용량 파일이 전부 임시 홈 아래에 있다.
@Suite struct UsagePublisherTests {
    private let trash = FixtureTrash()

    /// 계정 둘 — `work` 는 로그인했고 트래커 행이 있으며, `spare` 는 디렉터리만 있고 로그인 기록이 없다.
    private func standard() throws -> UsageFixture {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        let spare = try fixture.account("spare", org: nil)
        try fixture.writeInventory([("work", work), ("spare", spare)])
        try fixture.writeTracker("[\(UsageFixture.profile(org: UsageFixture.orgB, weekly: "90")), "
                                 + "\(UsageFixture.profile(org: UsageFixture.orgA))]")
        return fixture
    }

    private func golden(_ fixture: UsageFixture) -> String {
        let prefix = fixture.inventory.prefix
        return """
        {
          "schema": "cc-lane-usage v1",
          "written_at_epoch": 1800000000,
          "publish_interval_s": 60,
          "accounts": [
            {
              "id": "work",
              "config_dir": "\(prefix)work",
              "org_hash": "\(UsageFixture.orgAHash)",
              "login": "ok",
              "status": null,
              "exhausted_until_epoch": null,
              "windows": {
                "five_hour": {
                  "utilization": 0.125,
                  "resets_at_epoch": 1800003600,
                  "observed_at_epoch": 1799999940,
                  "source": "tracker"
                },
                "seven_day": {
                  "utilization": 0.45,
                  "resets_at_epoch": 1800086400,
                  "observed_at_epoch": 1799999940,
                  "source": "tracker"
                }
              }
            },
            {
              "id": "spare",
              "config_dir": "\(prefix)spare",
              "org_hash": null,
              "login": "unknown",
              "status": null,
              "exhausted_until_epoch": null,
              "windows": {
                "five_hour": null,
                "seven_day": null
              }
            }
          ]
        }

        """
    }

    private func text(_ fixture: UsageFixture) throws -> String {
        String(decoding: try #require(try fixture.usageBytes()), as: UTF8.self)
    }

    // MARK: - 스키마 직렬화

    @Test func publishesCanonicalGoldenBytes() throws {
        let fixture = try standard()
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(try text(fixture) == golden(fixture))
        #expect(report == UsagePublishReport(trackerStatus: "ok", accountCount: 2, observedAccountCount: 1))
    }

    @Test func republishingSameInputIsByteIdentical() throws {
        let fixture = try standard()
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let first = try fixture.usageBytes()
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(try fixture.usageBytes() == first)
    }

    @Test func envelopeAndAccountKeysAreInContractOrder() throws {
        let fixture = try standard()
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        guard case .object(let envelope) = try CanonJSON.parse(try #require(try fixture.usageBytes())) else {
            Issue.record("봉투가 객체가 아니다"); return
        }
        #expect(envelope.keys == ["schema", "written_at_epoch", "publish_interval_s", "accounts"])
        guard case .present(.array(let accounts)) = envelope.get("accounts"),
              case .object(let account)? = accounts.first,
              case .present(.object(let windows)) = account.get("windows"),
              case .present(.object(let window)) = windows.get("five_hour")
        else { Issue.record("계정 모양이 다르다"); return }
        #expect(account.keys == ["id", "config_dir", "org_hash", "login", "status", "exhausted_until_epoch", "windows"])
        #expect(windows.keys == ["five_hour", "seven_day"])
        #expect(window.keys == ["utilization", "resets_at_epoch", "observed_at_epoch", "source"])
    }

    // MARK: - 원자적 기록

    @Test func writeReplacesExistingFileAtomicallyWithMode600() throws {
        let fixture = try standard()
        try FileManager.default.createDirectory(at: fixture.environment.usageDirectory,
                                                withIntermediateDirectories: true)
        try Data("stale content\n".utf8).write(to: fixture.usageFile)
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(try text(fixture) == golden(fixture))
        let entries = try FileManager.default.contentsOfDirectory(atPath: fixture.environment.usageDirectory.path)
        #expect(entries.sorted() == [".usage.json.lock", "usage.json"])
        #expect(try fixture.inventory.permissions(fixture.usageFile.path) == 0o600)
    }

    // MARK: - 조직 식별

    @Test func rawOrganizationUUIDNeverReachesTheFile() throws {
        let fixture = try standard()
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let written = try text(fixture)
        #expect(!written.contains(UsageFixture.orgA))
        #expect(!written.contains(UsageFixture.orgB))
        #expect(!written.contains("fixture@example.invalid"))
        #expect(written.contains("\"org_hash\": \"\(UsageFixture.orgAHash)\""))
        #expect(!written.contains("quota_group"))
    }

    // MARK: - 창 채우기

    @Test func overFullUtilizationIsUnclampedAndSetsExhaustedUntil() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        try fixture.writeTracker("[\(UsageFixture.profile(weekly: "112.5", session: "100"))]")
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let written = try text(fixture)
        #expect(written.contains("\"utilization\": 1.125,"))
        #expect(written.contains("\"utilization\": 1,"))
        // 두 창이 모두 소진이면 더 늦은 리셋(주간)까지 소진이다.
        #expect(written.contains("\"exhausted_until_epoch\": 1800086400,"))
    }

    @Test func exhaustedUntilFollowsTheOnlyExhaustedWindow() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        try fixture.writeTracker("[\(UsageFixture.profile(weekly: "40", session: "101"))]")
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(try text(fixture).contains("\"exhausted_until_epoch\": 1800003600,"))
    }

    @Test func unavailableTrackerLeavesWindowsNull() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report.trackerStatus == "unavailable")
        #expect(report.observedAccountCount == 0)
        let written = try text(fixture)
        #expect(written.contains("\"five_hour\": null,"))
        #expect(written.contains("\"seven_day\": null"))
        #expect(written.contains("\"login\": \"ok\","))
    }

    @Test func accountWithoutMatchingRowLeavesWindowsNull() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgB)
        try fixture.writeInventory([("work", work)])
        try fixture.writeTracker("[\(UsageFixture.profile(org: UsageFixture.orgA))]")
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report.trackerStatus == "ok")
        #expect(report.observedAccountCount == 0)
        #expect(try text(fixture).contains("\"seven_day\": null"))
    }

    @Test func loggedOutAccountHasNoOrgHash() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: nil)
        try Data("{\"numStartups\": 1}\n".utf8).write(to: AccountIdentity.file(configDir: work))
        try fixture.writeInventory([("work", work)])
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let written = try text(fixture)
        #expect(written.contains("\"login\": \"logged-out\","))
        #expect(written.contains("\"org_hash\": null,"))
    }

    /// `config_dir` 는 인벤토리의 문자열 그대로 싣고, 그 문자열 그대로의 디렉터리에서 신원을 읽는다.
    @Test func configDirIsCarriedVerbatim() throws {
        let fixture = try UsageFixture(trash: trash)
        let spaced = try fixture.account("Work Space", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", spaced)])
        try fixture.writeTracker("[\(UsageFixture.profile())]")
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let written = try text(fixture)
        #expect(written.contains("\"config_dir\": \"\(fixture.inventory.prefix)Work Space\","))
        #expect(written.contains("\"login\": \"ok\","))
    }

    // MARK: - 인벤토리 세 상태

    @Test func absentInventoryWritesNothing() throws {
        let fixture = try UsageFixture(trash: trash)
        #expect(throws: UsagePublishError.inventoryAbsent(path: fixture.inventory.inventory.path)) {
            try fixture.publisher().publishOnce(now: UsageFixture.now)
        }
        #expect(try fixture.usageBytes() == nil)
    }

    @Test func unreadableInventoryLeavesExistingFileUntouched() throws {
        let fixture = try standard()
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let before = try fixture.usageBytes()
        try fixture.inventory.write("{ not json")
        #expect(throws: UsagePublishError.self) {
            try fixture.publisher().publishOnce(now: UsageFixture.now.addingTimeInterval(60))
        }
        #expect(try fixture.usageBytes() == before)
    }

    @Test func invalidInventoryIsRefused() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work + "/")])
        #expect(throws: UsagePublishError.inventoryInvalid(
            path: fixture.inventory.inventory.path,
            violations: [.init(reason: .configDirTrailingSlash, account: "work")])) {
            try fixture.publisher().publishOnce(now: UsageFixture.now)
        }
        #expect(try fixture.usageBytes() == nil)
    }

    @Test func nonPositiveIntervalIsRefused() throws {
        let fixture = try standard()
        #expect(throws: UsagePublishError.invalidInterval(0)) {
            try fixture.publisher(interval: 0).publishOnce(now: UsageFixture.now)
        }
        #expect(try fixture.usageBytes() == nil)
    }

    // MARK: - 판독기와의 계약 왕복

    @Test func readerSeesKnownAndUnknownWindows() throws {
        let fixture = try standard()
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let snapshot = UsageSnapshotReader.decode(try #require(try fixture.usageBytes()), now: UsageFixture.now)
        #expect(snapshot.fileFailure == nil)
        let work = snapshot.usage(for: "work")
        #expect(work.fiveHour == .known(utilization: 0.125, resetsAtEpoch: UsageFixture.nowEpoch + 3600))
        #expect(work.sevenDay == .known(utilization: 0.45, resetsAtEpoch: UsageFixture.nowEpoch + 86_400))
        #expect(work.exhaustedUntilEpoch == nil)
        #expect(work.status == nil)
        let spare = snapshot.usage(for: "spare")
        #expect(spare.fiveHour == .unknown(.windowAbsent))
        #expect(spare.sevenDay == .unknown(.windowAbsent))
    }

    @Test func readerSeesResetElapsedAndStaleWindowsLater() throws {
        let fixture = try standard()
        try fixture.publisher(interval: 3600).publishOnce(now: UsageFixture.now)
        let later = UsageFixture.now.addingTimeInterval(3600)
        let snapshot = UsageSnapshotReader.decode(try #require(try fixture.usageBytes()), now: later)
        #expect(snapshot.fileFailure == nil)
        let work = snapshot.usage(for: "work")
        #expect(work.fiveHour == .resetElapsed)
        #expect(work.sevenDay == .unknown(.windowStale))
    }
}
