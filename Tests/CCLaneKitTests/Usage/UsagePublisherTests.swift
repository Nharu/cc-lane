import Testing
import Foundation
@testable import CCLaneKit

/// 사용량 발행기. 인벤토리·계정 디렉터리·수집 상태 파일·사용량 파일이 전부 임시 홈 아래에 있다.
@Suite struct UsagePublisherTests {
    private let trash = FixtureTrash()

    /// 계정 둘 — `work` 는 로그인했고 성공 수집 항목이 있으며, `spare` 는 디렉터리만 있고 로그인 기록도 수집
    /// 항목도 없다.
    private func standard() throws -> UsageFixture {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        let spare = try fixture.account("spare", org: nil)
        try fixture.writeInventory([("work", work), ("spare", spare)])
        try fixture.writeCollection([UsageFixture.ok("work")])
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
                  "source": "oauth-usage"
                },
                "seven_day": {
                  "utilization": 0.45,
                  "resets_at_epoch": 1800086400,
                  "observed_at_epoch": 1799999940,
                  "source": "oauth-usage"
                }
              },
              "collection": {
                "state": "ok",
                "reason": null,
                "attempted_at_epoch": 1799999940,
                "succeeded_at_epoch": 1799999940,
                "stopped_at_epoch": null,
                "failure_kind": null,
                "next_attempt_at_epoch": null
              },
              "five_hour_limit": {
                "state": "limited",
                "source": "auto"
              },
              "reset_passes": {
                "held": [],
                "reserve": {
                  "five_hour": 0,
                  "seven_day": 0
                }
              }
            },
            {
              "id": "spare",
              "config_dir": "\(prefix)spare",
              "org_hash": null,
              "login": null,
              "status": null,
              "exhausted_until_epoch": null,
              "windows": {
                "five_hour": null,
                "seven_day": null
              },
              "collection": {
                "state": "pending",
                "reason": null,
                "attempted_at_epoch": null,
                "succeeded_at_epoch": null,
                "stopped_at_epoch": null,
                "failure_kind": null,
                "next_attempt_at_epoch": null
              },
              "five_hour_limit": {
                "state": "unknown",
                "source": "auto"
              },
              "reset_passes": {
                "held": [],
                "reserve": {
                  "five_hour": 0,
                  "seven_day": 0
                }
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
        #expect(report == UsagePublishReport(collectionOkCount: 1, accountCount: 2, observedAccountCount: 1,
                                             resetPassStatus: .absent))
    }

    /// 이력과 대조 행이 멀쩡히 쓰이면 보고에 경고가 없다.
    @Test func cleanPublishCarriesNoSideWarnings() throws {
        let fixture = try standard()
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report.sideWarnings.isEmpty)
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
        #expect(account.keys == ["id", "config_dir", "org_hash", "login", "status", "exhausted_until_epoch", "windows",
                                 "collection", "five_hour_limit", "reset_passes"])
        #expect(windows.keys == ["five_hour", "seven_day"])
        #expect(window.keys == ["utilization", "resets_at_epoch", "observed_at_epoch", "source"])
        guard case .present(.object(let collection)) = account.get("collection") else {
            Issue.record("collection 모양이 다르다"); return
        }
        #expect(collection.keys == ["state", "reason", "attempted_at_epoch", "succeeded_at_epoch", "stopped_at_epoch",
                                    "failure_kind", "next_attempt_at_epoch"])
        guard case .present(.object(let limit)) = account.get("five_hour_limit") else {
            Issue.record("five_hour_limit 모양이 다르다"); return
        }
        #expect(limit.keys == ["state", "source"])
        guard case .present(.object(let resetPasses)) = account.get("reset_passes"),
              case .present(.object(let reserve)) = resetPasses.get("reserve")
        else { Issue.record("reset_passes 모양이 다르다"); return }
        #expect(resetPasses.keys == ["held", "reserve"])
        #expect(reserve.keys == ["five_hour", "seven_day"])
    }

    // MARK: - 리셋권 기록 세 상태

    /// 기록이 없으면 모든 계정이 보유 없음·예비 0 이다 — 위 골든이 그 바이트다.
    @Test func absentResetPassRecordPublishesEmptySummaries() throws {
        let fixture = try standard()
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report.resetPassStatus == .absent)
        #expect(try text(fixture) == golden(fixture))
    }

    /// 손상된 기록은 발행을 막지 않는다. 모든 계정의 `reset_passes` 만 `null` 이다.
    @Test func corruptResetPassRecordPublishesNullAndSucceeds() throws {
        let fixture = try standard()
        try Data("{\"schema\": \"cc-lane-reset-passes v1\", \"passes\": [".utf8)
            .write(to: fixture.environment.resetPassFile)
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report == UsagePublishReport(collectionOkCount: 1, accountCount: 2, observedAccountCount: 1,
                                             resetPassStatus: .unreadable))
        let expected = golden(fixture).replacingOccurrences(of: """
              "reset_passes": {
                "held": [],
                "reserve": {
                  "five_hour": 0,
                  "seven_day": 0
                }
              }
        """, with: """
              "reset_passes": null
        """)
        #expect(try text(fixture) == expected)
        #expect(try text(fixture).components(separatedBy: "\"reset_passes\": null").count == 3)
    }

    /// 검사를 통과하지 못한 기록도 판독 실패다 — 깨진 항목 하나를 건너뛰고 공개하지 않는다.
    @Test func invalidResetPassRecordIsUnreadable() throws {
        let fixture = try standard()
        try Data("{\"schema\": \"cc-lane-reset-passes v1\", \"passes\": [{\"id\": \"rp-1\"}]}\n".utf8)
            .write(to: fixture.environment.resetPassFile)
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report.resetPassStatus == .unreadable)
        #expect(try text(fixture).contains("\"reset_passes\": null"))
    }

    @Test func heldPassCoveringTheWindowPublishesItsUtilization() throws {
        let fixture = try standard()
        let record = """
        {"schema": "cc-lane-reset-passes v1", "passes": [
          {"id": "rp-0000000b", "account": "work", "kind": "seven_day", "expires_at_epoch": 1802592000,
           "added_at_epoch": 1799900000, "used_at_epoch": null, "note": null}]}
        """
        try Data(record.utf8).write(to: fixture.environment.resetPassFile)
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report.resetPassStatus == .read)
        let written = try text(fixture)
        #expect(written.contains("""
                  "reset_passes": {
                    "held": [
                      {
                        "id": "rp-0000000b",
                        "kind": "seven_day",
                        "expires_at_epoch": 1802592000
                      }
                    ],
                    "reserve": {
                      "five_hour": 0,
                      "seven_day": 0.45
                    }
                  }
            """))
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
        #expect(entries.sorted() == [".usage.json.lock", "five-hour-limit-state.json", "usage-collection.json",
                                     "usage-history", "usage.json"])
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
        try fixture.writeCollection([UsageFixture.ok("work", weekly: 112.5, session: 100)])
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
        try fixture.writeCollection([UsageFixture.ok("work", weekly: 40, session: 101)])
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(try text(fixture).contains("\"exhausted_until_epoch\": 1800003600,"))
    }

    /// 수집 상태 파일이 없으면 모든 계정이 `pending` 이고 창은 `null` 이다.
    @Test func absentCollectionFileLeavesEveryAccountPendingWithNullWindows() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        let other = try fixture.account("other", org: UsageFixture.orgB)
        try fixture.writeInventory([("work", work), ("other", other)])
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report == UsagePublishReport(collectionOkCount: 0, accountCount: 2, observedAccountCount: 0,
                                             resetPassStatus: .absent))
        let written = try text(fixture)
        #expect(written.components(separatedBy: "\"five_hour\": null,").count == 3)
        #expect(written.components(separatedBy: "\"seven_day\": null").count == 3)
        #expect(written.components(separatedBy: "\"state\": \"pending\",").count == 3)
        #expect(written.contains("\"login\": \"ok\","))
    }

    /// 마지막 시도가 실패한 계정은 마지막 성공 관측을 원래 관측 시각 그대로 싣고, `collection` 은 실패와 그
    /// 사유, 시도 시각과 성공 시각을 따로 싣는다.
    @Test func failedAccountCarriesItsLastSuccessAtItsOriginalObservedTime() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        let last = UsageFixture.success(weekly: 20, session: 5, observedAgo: 900)
        try fixture.writeCollection([UsageFixture.failed("work", reason: .rateLimited, lastSuccess: last)])
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report.collectionOkCount == 0)
        #expect(report.observedAccountCount == 1)
        let written = try text(fixture)
        #expect(written.components(separatedBy: "\"observed_at_epoch\": 1799999100,").count == 3)
        #expect(written.contains("\"utilization\": 0.2,"))
        #expect(written.contains("""
              "collection": {
                "state": "failed",
                "reason": "rate-limited",
                "attempted_at_epoch": 1799999970,
                "succeeded_at_epoch": 1799999100,
                "stopped_at_epoch": null,
                "failure_kind": null,
                "next_attempt_at_epoch": 1800000270
              },
        """))
    }

    /// 거부가 이어져 수집을 멈춘 계정은 실패 상태와 마지막 거부 사유를 그대로 두고 멈춘 시각을 함께 싣는다. 자격의
    /// 지문은 싣지 않는다.
    @Test func stoppedAccountCarriesTheStopTimeWithoutTheFingerprint() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        try FileManager.default.createDirectory(at: fixture.environment.usageDirectory,
                                                withIntermediateDirectories: true)
        try UsageCollectionStore.write(UsageCollectionState(accounts: [
            "work": UsageCollectionEntry(configDir: work, lastAttemptAtEpoch: 1_799_999_970, lastReason: .unauthorized,
                                         nextAttemptAtEpoch: 1_800_000_270, consecutiveFailures: 3, authRejections: 3,
                                         stoppedAtEpoch: 1_799_999_970, stoppedCredential: "0123456789abcdef"),
        ]), to: fixture.environment.usageCollectionFile)
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let written = try text(fixture)
        #expect(written.contains("""
              "collection": {
                "state": "failed",
                "reason": "unauthorized",
                "attempted_at_epoch": 1799999970,
                "succeeded_at_epoch": null,
                "stopped_at_epoch": 1799999970,
                "failure_kind": null,
                "next_attempt_at_epoch": 1800000270
              },
        """))
        #expect(!written.contains("0123456789abcdef"))
        #expect(!written.contains("stopped_credential"))
    }

    /// 성공한 적 없이 실패한 계정은 창이 `null` 이고 성공 시각도 `null` 이다.
    @Test func failedAccountWithoutASuccessHasNullWindows() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        try fixture.writeCollection([UsageFixture.failed("work", reason: .tokenExpired)])
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report.observedAccountCount == 0)
        let written = try text(fixture)
        #expect(written.contains("\"five_hour\": null,"))
        #expect(written.contains("""
              "collection": {
                "state": "failed",
                "reason": "token-expired",
                "attempted_at_epoch": 1799999970,
                "succeeded_at_epoch": null,
                "stopped_at_epoch": null,
                "failure_kind": null,
                "next_attempt_at_epoch": 1800000270
              },
        """))
    }

    /// 자격을 읽지 못한 계정은 실패 종류와 다음 시도 시각을 싣는다. 종류를 남기지 않은 실패는 종류만 `null` 이다.
    @Test func credentialFailureCarriesItsKindAndTheNextAttempt() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        try fixture.writeCollection([UsageFixture.failed("work", reason: .credentialUnreadable, kind: .untrustedAccess,
                                                         nextAttemptIn: 1770)])
        _ = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(try text(fixture).contains("""
              "collection": {
                "state": "failed",
                "reason": "credential-unreadable",
                "attempted_at_epoch": 1799999970,
                "succeeded_at_epoch": null,
                "stopped_at_epoch": null,
                "failure_kind": "untrusted-access",
                "next_attempt_at_epoch": 1800001770
              },
        """))

        try fixture.writeCollection([UsageFixture.failed("work", reason: .credentialUnreadable)])
        _ = try fixture.publisher().publishOnce(now: UsageFixture.now)
        let withoutKind = try text(fixture)
        #expect(withoutKind.contains("\"reason\": \"credential-unreadable\","))
        #expect(withoutKind.contains("\"failure_kind\": null,"))
    }

    /// 성공했거나 시도한 적이 없는 항목은 종류와 다음 시도 시각을 남겨 두었어도 싣지 않는다.
    @Test func onlyAFailureCarriesTheKindAndTheNextAttempt() {
        let ok = UsageCollectionStatus(UsageCollectionEntry(configDir: "/x", lastAttemptAtEpoch: 10, lastReason: nil,
                                                            nextAttemptAtEpoch: 20, lastFailureKind: .untrustedAccess))
        #expect(ok == UsageCollectionStatus(state: .ok, reason: nil, attemptedAtEpoch: 10, succeededAtEpoch: nil))
        let pending = UsageCollectionStatus(UsageCollectionEntry(configDir: "/x", nextAttemptAtEpoch: 20,
                                                                 lastFailureKind: .untrustedAccess))
        #expect(pending == .pending)
    }

    /// 응답이 보고하지 않은 창(`null`)은 `null` 로 싣고, 리셋 시각이 없는 창은 리셋을 `null` 로 싣는다.
    @Test func unreportedWindowIsNullAndAMissingResetIsNull() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        try fixture.writeCollection([UsageFixture.ok("work", weekly: 30, session: nil, weeklyResetIn: nil)])
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let written = try text(fixture)
        #expect(written.contains("\"five_hour\": null,"))
        #expect(written.contains("""
                "seven_day": {
                  "utilization": 0.3,
                  "resets_at_epoch": null,
                  "observed_at_epoch": 1799999940,
                  "source": "oauth-usage"
                }
        """))
    }

    /// 수집 항목의 `config_dir` 이 인벤토리와 다르면 그 항목을 쓰지 않는다 — 계정은 `pending` 이고 창은 `null` 이다.
    @Test func collectionEntryWithAnotherConfigDirIsNotUsed() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        var moved = UsageFixture.ok("work")
        moved.configDir = work + "-old"
        try fixture.writeCollection([moved, UsageFixture.ok("gone")])
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report.collectionOkCount == 0)
        #expect(report.observedAccountCount == 0)
        let written = try text(fixture)
        #expect(written.contains("\"seven_day\": null"))
        #expect(written.contains("\"state\": \"pending\","))
    }

    @Test func loggedOutAccountHasNoOrgHash() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: nil)
        try Data("{\"numStartups\": 1}\n".utf8).write(to: AccountIdentity.file(configDir: work))
        try fixture.writeInventory([("work", work)])
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let written = try text(fixture)
        #expect(written.contains("\"login\": \"logged_out\","))
        #expect(written.contains("\"org_hash\": null,"))
    }

    /// `config_dir` 는 인벤토리의 문자열 그대로 싣고, 그 문자열 그대로의 디렉터리에서 신원을 읽는다.
    @Test func configDirIsCarriedVerbatim() throws {
        let fixture = try UsageFixture(trash: trash)
        let spaced = try fixture.account("Work Space", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", spaced)])
        try fixture.writeCollection([UsageFixture.ok("work", configDir: spaced)])
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let written = try text(fixture)
        #expect(written.contains("\"config_dir\": \"\(fixture.inventory.prefix)Work Space\","))
        #expect(written.contains("\"login\": \"ok\","))
    }

    // MARK: - 인벤토리 세 상태

    /// 인벤토리가 없으면 라우팅이 꺼진 정상 상태다 — 계정 없는 봉투를 쓴다.
    @Test func absentInventoryWritesEmptyEnvelope() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeCollection([UsageFixture.ok("work")])
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report == UsagePublishReport(collectionOkCount: 0, accountCount: 0, observedAccountCount: 0,
                                             resetPassStatus: .absent))
        guard case .object(let envelope) = try CanonJSON.parse(try #require(try fixture.usageBytes())) else {
            Issue.record("봉투가 객체가 아니다"); return
        }
        #expect(envelope.keys == ["schema", "written_at_epoch", "publish_interval_s", "accounts"])
        guard case .present(.array(let accounts)) = envelope.get("accounts") else {
            Issue.record("accounts 가 배열이 아니다"); return
        }
        #expect(accounts.isEmpty)
    }

    @Test func invalidInventoryLeavesExistingFileUntouched() throws {
        let fixture = try standard()
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let before = try fixture.usageBytes()
        let work = fixture.inventory.prefix + "work"
        try fixture.writeInventory([("work", work + "/")])
        #expect(throws: UsagePublishError.self) {
            try fixture.publisher().publishOnce(now: UsageFixture.now.addingTimeInterval(60))
        }
        #expect(try fixture.usageBytes() == before)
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

    /// 발행된 계정 행마다 키 목록.
    private func publishedAccountKeys(_ fixture: UsageFixture) throws -> [[String]] {
        guard case .object(let envelope) = try CanonJSON.parse(try #require(try fixture.usageBytes())),
              case .present(.array(let accounts)) = envelope.get("accounts")
        else { Issue.record("봉투가 아니다"); return [] }
        return accounts.compactMap { item in
            guard case .object(let account) = item else { return nil }
            return account.keys
        }
    }

    /// `interactive_lending` 의 연성 결함(값 밖·문자열 아님·예약 아닌 auto)은 발행을 막지 않는다. 결함 행도
    /// 발행되고, 행 키 목록은 그대로다.
    @Test func softLendingFaultsStillPublishEveryRow() throws {
        let baseline = try standard()
        try baseline.publisher().publishOnce(now: UsageFixture.now)
        let contractKeys = try #require(try publishedAccountKeys(baseline).first)
        #expect(!contractKeys.contains("lending"))

        for lending in ["\"on\"", "true", "\"auto\""] {
            let fixture = try UsageFixture(trash: trash)
            let work = try fixture.account("work", org: UsageFixture.orgA)
            let spare = try fixture.account("spare", org: nil)
            try fixture.inventory.write(InventoryFixture.document([
                InventoryFixture.account("work", work, unattended: "enabled", lending: lending),
                InventoryFixture.account("spare", spare),
            ]))
            try fixture.writeCollection([UsageFixture.ok("work")])
            #expect(!InventoryValidator.violations(of: try fixture.inventory.root(), prefix: fixture.inventory.prefix)
                .isEmpty, "\(lending)")

            let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
            #expect(report.accountCount == 2, "\(lending)")
            #expect(try publishedAccountKeys(fixture) == [contractKeys, contractKeys], "\(lending)")
        }
    }

    @Test func nonPositiveIntervalIsRefused() throws {
        let fixture = try standard()
        #expect(throws: UsagePublishError.invalidInterval(0)) {
            try fixture.publisher(interval: 0).publishOnce(now: UsageFixture.now)
        }
        #expect(try fixture.usageBytes() == nil)
    }

    // MARK: - 조인

    /// 같은 조직의 두 계정은 각자 자기 수집 항목의 창을 싣는다 — 조직으로 묶어 한 관측을 나눠 싣지 않는다.
    @Test func accountsOfTheSameOrganizationCarryTheirOwnEntries() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        let twin = try fixture.account("twin", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work), ("twin", twin)])
        try fixture.writeCollection([UsageFixture.ok("work", weekly: 20), UsageFixture.ok("twin", weekly: 30)])
        try fixture.publisher().publishOnce(now: UsageFixture.now)
        let written = try text(fixture)
        #expect(written.contains("\"utilization\": 0.2,"))
        #expect(written.contains("\"utilization\": 0.3,"))
    }

    // MARK: - login

    /// 첫 계정의 `login`. JSON `null` 이면 `nil` 이다.
    private func publishedLogin(_ fixture: UsageFixture, login: UsageLoginSource = .claudeJSON) throws -> String? {
        try fixture.publisher().publishOnce(now: UsageFixture.now, login: login)
        guard case .object(let envelope) = try CanonJSON.parse(try #require(try fixture.usageBytes())),
              case .present(.array(let accounts)) = envelope.get("accounts"),
              case .object(let account)? = accounts.first
        else { Issue.record("계정 모양이 다르다"); return "모양 다름" }
        switch account.get("login") {
        case .present(.null): return nil
        case .present(.string(let token)): return token.value
        default: Issue.record("login 이 문자열도 null 도 아니다"); return "모양 다름"
        }
    }

    @Test func claudeJSONLoginMapping() throws {
        let cases: [(bytes: String?, expected: String?)] = [
            ("{\"oauthAccount\": {\"organizationUuid\": \"\(UsageFixture.orgA)\"}}", "ok"),
            ("{\"numStartups\": 1}", "logged_out"),
            (nil, nil),
            ("\u{FEFF}{\"numStartups\": 1}", nil),
            ("[1, 2]", nil),
        ]
        for (bytes, expected) in cases {
            let fixture = try UsageFixture(trash: trash)
            let work = try fixture.account("work", org: nil)
            if let bytes { try Data(bytes.utf8).write(to: AccountIdentity.file(configDir: work)) }
            try fixture.writeInventory([("work", work)])
            #expect(try publishedLogin(fixture) == expected, "\(bytes ?? "없음")")
        }
    }

    @Test func judgedLoginTakesTheSingleMatchingSubject() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        let subject = LoginSubject(id: "work", configDir: work)
        let other = LoginSubject(id: "other", configDir: work)
        let login = try publishedLogin(fixture, login: .judged([
            UsageLoginEntry(subject: other, token: .ok),
            UsageLoginEntry(subject: subject, token: .revoked),
        ]))
        #expect(login == "revoked")
    }

    /// 일치하는 주체가 없거나 둘 이상이면 `null` 이다. `.claude.json` 판정으로 대신 채우지 않는다.
    @Test func judgedLoginWithoutASingleMatchIsNull() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        let subject = LoginSubject(id: "work", configDir: work)
        let entries: [[UsageLoginEntry]] = [
            [],
            [UsageLoginEntry(subject: subject, token: .ok), UsageLoginEntry(subject: subject, token: .ok)],
            [UsageLoginEntry(subject: LoginSubject(id: "work", configDir: work + "/"), token: .ok)],
        ]
        for judged in entries {
            #expect(try publishedLogin(fixture, login: .judged(judged)) == nil)
        }
    }

    // MARK: - 발행 바이트의 불변식

    /// 계정마다 `exhausted_until_epoch` 는 발행된 창 가운데 소진이고 리셋이 있는 창의 최대 리셋이고,
    /// `observed` 는 null 아닌 창을 가진 계정 수이며, 숫자는 따로 계산한 값과 같은 비트다.
    @Test func publishedBytesAgreeWithTheirWindows() throws {
        let fixture = try UsageFixture(trash: trash)
        let orgC = "00000000-0000-4000-8000-000000000003"
        let orgD = "00000000-0000-4000-8000-000000000004"
        let a = try fixture.account("a", org: UsageFixture.orgA)
        let b = try fixture.account("b", org: UsageFixture.orgB)
        let c = try fixture.account("c", org: orgC)
        let d = try fixture.account("d", org: orgD)
        let e = try fixture.account("e", org: nil)
        try fixture.writeInventory([("a", a), ("b", b), ("c", c), ("d", d), ("e", e)])
        try fixture.writeCollection([
            UsageFixture.ok("a", weekly: 100, session: 120.5),
            UsageFixture.ok("b", weekly: 101, session: 33.3, weeklyResetIn: nil),
            UsageFixture.ok("c", weekly: 99.99, session: nil),
            UsageFixture.failed("d", reason: .networkError),
        ])
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report.observedAccountCount == 3)
        #expect(report.collectionOkCount == 3)

        let bytes = try #require(try fixture.usageBytes())
        guard case .object(let envelope) = try CanonJSON.parse(bytes),
              case .present(.array(let accounts)) = envelope.get("accounts")
        else { Issue.record("봉투 모양이 다르다"); return }
        var observed = 0
        for case .object(let account) in accounts {
            guard case .present(.object(let windows)) = account.get("windows") else {
                Issue.record("windows 가 객체가 아니다"); continue
            }
            var exhausted: Double?
            var hasWindow = false
            for key in ["five_hour", "seven_day"] {
                guard case .present(.object(let window)) = windows.get(key) else { continue }
                hasWindow = true
                guard case .present(.number(let number)) = window.get("utilization"),
                      let utilization = number.doubleValue
                else { Issue.record("utilization 이 숫자가 아니다"); continue }
                if utilization >= 1, case .present(.number(let reset)) = window.get("resets_at_epoch"),
                   let resetEpoch = reset.doubleValue {
                    exhausted = max(exhausted ?? resetEpoch, resetEpoch)
                }
            }
            if hasWindow { observed += 1 }
            switch account.get("exhausted_until_epoch") {
            case .present(.number(let value)): #expect(value.doubleValue?.bitPattern == exhausted?.bitPattern)
            case .present(.null): #expect(exhausted == nil)
            default: Issue.record("exhausted_until_epoch 모양이 다르다")
            }
        }
        #expect(observed == report.observedAccountCount)

        let written = String(decoding: bytes, as: UTF8.self)
        // 분율과 리셋은 원시 토큰에서 따로 계산한 값이다.
        for (raw, token) in [(120.5, "1.205"), (100.0, "1"), (101.0, "1.01"), (33.3, "0.33299999999999996"),
                           (99.99, "0.9998999999999999")] {
            #expect(written.contains("\"utilization\": \(token),"), "\(raw)")
            #expect((raw / 100).bitPattern == Double(token)?.bitPattern, "\(raw)")
        }
        // a 는 두 창 모두 소진이라 더 늦은 리셋(주간), b 는 주간 리셋이 없어 세션 창도 소진이 아니므로 null.
        #expect(written.contains("\"exhausted_until_epoch\": 1800086400,"))
    }

    // MARK: - 신원 비노출

    /// 합성 조직 uuid·이메일이 발행 바이트에도, 보고와 오류 값에도 나오지 않는다.
    @Test func identityValuesReachNoOutput() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        try fixture.writeCollection([UsageFixture.ok("work")])
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        try fixture.writeInventory([("work", work + "/")])
        var failure: UsagePublishError?
        do {
            try fixture.publisher().publishOnce(now: UsageFixture.now)
        } catch {
            failure = error
        }
        let outputs = [String(decoding: try #require(try fixture.usageBytes()), as: UTF8.self),
                       String(describing: report), String(describing: try #require(failure))]
        for output in outputs {
            for secret in [UsageFixture.orgA, "fixture@example.invalid"] {
                #expect(!output.contains(secret))
            }
        }
        #expect(outputs[0].contains("\"org_hash\": \"\(UsageFixture.orgAHash)\""))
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

extension UsagePublisherTests {
    /// 대여 갈래가 있는 발행. cc 는 대여에 등록됐고 u1 은 무인 계정이다. 차용 스위치·홈 조직·임대 표는 가짜
    /// 원천이 준다. 발행기 스위트 아래에 두어 그 스위트를 거르는 실행에 함께 든다.
    @Suite(.offPool) struct Lending {
        private let trash = FixtureTrash()
        private static let now = Int64(UsageFixture.nowEpoch)
        private static let contractKeys = ["id", "config_dir", "org_hash", "login", "status",
                                           "exhausted_until_epoch", "windows", "collection", "five_hour_limit",
                                           "reset_passes"]

        private func enrolled(ccWeekly: Double = 45, ccSession: Double = 12.5) throws -> UsageFixture {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeLendingInventory()
            try fixture.writeLendingCollection(ccWeekly: ccWeekly, ccSession: ccSession)
            return fixture
        }

        @discardableResult
        private func publish(_ fixture: UsageFixture, now: Date = UsageFixture.now,
                             lentLive: @escaping @Sendable (String) -> Int64? = { _ in 0 })
            throws -> UsagePublishReport {
            try fixture.publisher(sources: fixture.lendingSources(lentLive: lentLive)).publishOnce(now: now)
        }

        private func reason(_ fixture: UsageFixture) throws -> String? {
            try fixture.publishedLending("cc").map { LendingCommandCore.token($0.get("reason")) }
        }

        @Test func onlyTheEnrolledRowCarriesLending() throws {
            let fixture = try enrolled()
            let report = try publish(fixture)
            #expect(report.sideWarnings.isEmpty)
            #expect(try fixture.publishedRow("cc")?.keys == Self.contractKeys + ["lending"])
            #expect(try fixture.publishedRow("u1")?.keys == Self.contractKeys)
            let lending = try #require(try fixture.publishedLending("cc"))
            #expect(LendingCommandCore.token(lending.get("state")) == "closed")
            #expect(LendingCommandCore.token(lending.get("reason")) == "history-short")
            #expect(LendingCommandCore.token(lending.get("evaluated_at_epoch")) == String(Self.now))
            #expect(LendingCommandCore.token(lending.get("net_armed")) == "true")
            #expect(LendingCommandCore.token(lending.get("donor_ready")) == "true")
            guard case .present(let state) = fixture.lendingState() else {
                Issue.record("상태 파일이 없다"); return
            }
            #expect(state.samples == [LendingSample(at: Self.now, u5: 1250, u7: 4500,
                                                    resetsAt: Self.now + 86_400, lent: false)])
            #expect(state.lastDecision != .null)
        }

        @Test func republishingWithAnEnrolledRowIsByteIdentical() throws {
            let fixture = try enrolled()
            try publish(fixture)
            let first = try fixture.usageBytes()
            try publish(fixture)
            #expect(try fixture.usageBytes() == first)
        }

        /// cc 창을 홈 트리거 문턱 이상으로 발행하면 그 시각을 상태에 남기고, 체류 근사 동안 기증 후보가 없다.
        @Test func dwellComesFromTheStateFileAndTheCcRow() throws {
            let triggered = try enrolled(ccWeekly: 90)
            try publish(triggered)
            #expect(try reason(triggered) == "no-donor")
            guard case .present(let state) = triggered.lendingState() else {
                Issue.record("상태 파일이 없다"); return
            }
            #expect(state.homeTriggerSeenEpoch == Self.now)

            for (seenAgo, expected) in [(Int64(1979), "no-donor"), (1980, "history-short")] {
                let fixture = try enrolled()
                var seeded = LendingState.empty
                seeded.homeTriggerSeenEpoch = Self.now - seenAgo
                try fixture.writeLendingState(seeded.bytes)
                try publish(fixture)
                #expect(try reason(fixture) == expected, "\(seenAgo)")
            }
        }

        @Test func corruptStateIsReplacedAndThisDecisionDropped() throws {
            let fixture = try enrolled()
            try fixture.writeLendingState(Data("{".utf8))
            let report = try publish(fixture)
            #expect(report.accountCount == 2)
            #expect(try fixture.publishedRow("cc")?.keys == Self.contractKeys)
            #expect(report.sideWarnings.count == 1)
            let prefix = "lending-state-unreadable \(fixture.lendingStateFile.path)"
            #expect(report.sideWarnings.first?.hasPrefix(prefix) == true)
            guard case .present(let state) = fixture.lendingState() else {
                Issue.record("새 상태로 바꿔 쓰지 않았다"); return
            }
            #expect(state.samples.count == 1)
            #expect(state.lastDecision == .null)

            try publish(fixture)
            #expect(try reason(fixture) == "history-short")
        }

        @Test func undecidableLeaseTableDropsOnlyTheDecision() throws {
            let fixture = try enrolled()
            let report = try publish(fixture, lentLive: { _ in nil })
            #expect(report.accountCount == 2)
            #expect(try fixture.publishedRow("cc")?.keys == Self.contractKeys)
            #expect(try fixture.publishedRow("u1")?.keys == Self.contractKeys)
            #expect(report.sideWarnings.first?.hasPrefix("lending-lease-table-undecidable") == true)
            guard case .present(let state) = fixture.lendingState() else {
                Issue.record("상태를 쓰지 않았다"); return
            }
            #expect(state.samples.count == 1)
        }

        /// 겹친 두 발행이 같은 잠금 구간 안에서 상태를 읽고 쓰므로 어느 순서로 끝나도 둘의 변경이 모두
        /// 남는다. 하나는 대여 중 5시간 소진으로 트립와이어를 세우고, 다른 하나는 600초 뒤의 표본을 보탠다.
        @Test func overlappingPublishesKeepBothStateUpdates() async throws {
            for round in 0..<8 {
                let fixture = try enrolled(ccSession: 100)
                let lent = fixture.publisher(sources: fixture.lendingSources(lentLive: { _ in 1 }))
                let idle = fixture.publisher(sources: fixture.lendingSources())
                let later = UsageFixture.now.addingTimeInterval(600)
                async let tripping = OffPool.run { try lent.publishOnce(now: UsageFixture.now) }
                async let sampling = OffPool.run { try idle.publishOnce(now: later) }
                _ = try await (tripping, sampling)
                guard case .present(let state) = fixture.lendingState() else {
                    Issue.record("상태 파일이 없다: \(round)"); continue
                }
                #expect(state.trip == LendingTrip(eventEpoch: Self.now, untilEpoch: Self.now + 3600), "\(round)")
                #expect(state.samples.contains { $0.at == Self.now + 600 && !$0.lent }, "\(round)")
            }
        }

        /// cc-cmds 가 없는 기기에서 운영 임대 수 판독은 0 이고, 그 판독을 쓴 발행은 빈 임대 디렉터리를 가진
        /// 기기와 같은 대여 결정을 내며, 발행이 cc-cmds 디렉터리를 만들지 않는다.
        @Test func absentCcCmdsPublishesLikeAnEmptyLeaseDirectory() throws {
            let absent = try enrolled()
            let empty = try enrolled()
            try FileManager.default.createDirectory(at: empty.environment.inventory.leasesDirectory,
                                                    withIntermediateDirectories: true)
            var decisions: [JSONObject] = []
            for fixture in [absent, empty] {
                let lentLive = LendingSources.production(fixture.environment).lentLive
                #expect(lentLive("cc") == 0)
                #expect(lentLive("u1") == 0)
                try publish(fixture, lentLive: lentLive)
                decisions.append(try #require(try fixture.publishedLending("cc")))
            }
            #expect(decisions[0] == decisions[1])
            #expect(try reason(absent) == "history-short")
            #expect(!FileManager.default.fileExists(atPath: absent.environment.inventory.ccCmdsStateDirectory.path))
        }

        /// 대여에 등록된 cc 와 무인 u1. cc 의 `five_hour_limit` 수동 지정은 JSON 조각(`nil` 이면 키 없음)이고,
        /// 리셋 10시간 뒤의 강제 열기를 둬 표본 이력·지평·여유 조건을 건너뛴다 — 5시간 조건만 남는다.
        private func forcedOpen(ccLimit: String?, ccSession: Double) throws -> UsageFixture {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgA, ccLimit: ccLimit,
                                                    others: [("u1", UsageFixture.orgB, nil)])
            try fixture.writeLendingCollection(ccSession: ccSession, ccWeeklyResetIn: 10 * 3600)
            try LendingOverrideStore(file: fixture.environment.lendingOverrideFile)
                .writeOpen(untilEpoch: Self.now + 3600, setAtEpoch: Self.now)
            return fixture
        }

        /// cc 행이 한도 없음으로 발행되면 u5 60% 여도 5시간 상한으로 닫히지 않는다. 한도 있는 cc 행은 지금처럼
        /// 상한으로 닫힌다.
        @Test func unlimitedCcRowIsNotClosedByTheFiveHourCap() throws {
            let unlimited = try forcedOpen(ccLimit: "\"unlimited\"", ccSession: 60)
            try publish(unlimited)
            #expect(try unlimited.publishedFiveHourLimit("cc")?.state == "unlimited")
            let lending = try #require(try unlimited.publishedLending("cc"))
            #expect(LendingCommandCore.token(lending.get("state")) == "open")
            #expect(LendingCommandCore.token(lending.get("reason")) == "-")

            let limited = try forcedOpen(ccLimit: "\"limited\"", ccSession: 60)
            try publish(limited)
            #expect(try reason(limited) == "five-hour-cap")
        }

        /// cc 행에 수동 `unlimited` 를 적은 채 대화형 교체가 바인딩을 5시간 한도가 있는 예약 계정 r1 로 옮기면,
        /// 발행된 cc 행은 r1 행의 `limited` 를 싣고 u5 60% 에서 대여는 5시간 상한으로 닫힌다.
        @Test func swappedInLimitedReservedAccountKeepsTheFiveHourCap() throws {
            let fixture = try forcedOpen(ccLimit: "\"unlimited\"", ccSession: 60)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgA, ccLimit: "\"unlimited\"", others: [
                ("u1", UsageFixture.orgB, nil), ("r1", UsageFixture.orgA, "\"limited\""),
            ])
            try fixture.publisher(sources: fixture.lendingSources(bindingSlug: "r1")).publishOnce(now: UsageFixture.now)
            let state = try #require(try fixture.publishedFiveHourLimit("cc")?.state)
            #expect(state != "unlimited")
            #expect(state == "limited")
            #expect(try reason(fixture) == "five-hour-cap")
        }

        /// 대여 중 cc 의 5시간이 소진돼도 한도 없는 cc 행이면 트립와이어를 세우지 않는다. 한도 있는 cc 행은
        /// 같은 발행으로 다음 5시간 리셋까지 세운다.
        @Test func unlimitedCcRowDoesNotTripWhileLent() throws {
            let unlimited = try forcedOpen(ccLimit: "\"unlimited\"", ccSession: 100)
            try publish(unlimited, lentLive: { _ in 1 })
            guard case .present(let unlimitedState) = unlimited.lendingState() else {
                Issue.record("상태 파일이 없다"); return
            }
            #expect(unlimitedState.trip == nil)
            #expect(unlimitedState.samples.last?.u5 == 10_000)

            let limited = try forcedOpen(ccLimit: "\"limited\"", ccSession: 100)
            try publish(limited, lentLive: { _ in 1 })
            guard case .present(let limitedState) = limited.lendingState() else {
                Issue.record("상태 파일이 없다"); return
            }
            #expect(limitedState.trip == LendingTrip(eventEpoch: Self.now, untilEpoch: Self.now + 3600))
        }

        /// 발행본 판독은 cc 행의 한도 없음을 옮기고, `cc-lane lending` 상태 줄은 그 행의 5시간 상한을 적용하지
        /// 않는다고 낸다.
        @Test func statusSaysTheFiveHourCapDoesNotApplyToAnUnlimitedRow() throws {
            let unlimited = try forcedOpen(ccLimit: "\"unlimited\"", ccSession: 60)
            try publish(unlimited)
            let row = try #require(LendingPublishedRow.read(usageFile: unlimited.environment.usageFile, id: "cc"))
            #expect(row.fiveHourUnlimited)
            let status = LendingCommandCore(environment: unlimited.environment).status(now: Self.now)
            #expect(status.out.contains("5시간: 한도 없음 (상한 적용 안 함)"))
            #expect(!status.out.contains { $0.hasPrefix("5시간: u5=") })

            let limited = try forcedOpen(ccLimit: nil, ccSession: 60)
            try publish(limited)
            #expect(LendingPublishedRow.read(usageFile: limited.environment.usageFile, id: "cc")?.fiveHourUnlimited
                    == false)
            #expect(LendingCommandCore(environment: limited.environment).status(now: Self.now).out
                        .contains("5시간: u5=6000 bp / 상한 5000"))
        }

        // MARK: 레인에 든 계정

        /// 레인에 등록 계정 자신의 자격이 들지 않았으면 — 차용 중이든 다른 예약 계정으로 바뀌었든 판독하지 못했든 —
        /// 대여를 닫는다. 조직이 같아도 같다.
        @Test func lendingClosesWhenTheLaneHoldsAnotherAccount() throws {
            for slug in ["r1", nil] {
                let fixture = try enrolled()
                let positions = fixture.lanePositions(boundTo: slug, vaultOrg: UsageFixture.orgA)
                try fixture.publisher(sources: fixture.lendingSources(bindingSlug: slug, positions: positions))
                    .publishOnce(now: UsageFixture.now)
                #expect(try reason(fixture) == "org-mismatch", "\(slug ?? "nil")")
            }
            let own = try enrolled()
            try own.publisher(sources: own.lendingSources(bindingSlug: "cc", positions: own.lanePositions(boundTo: "cc")))
                .publishOnce(now: UsageFixture.now)
            #expect(try reason(own) == "history-short")
        }

        // MARK: 자동 대여 효력

        /// 임시 홈의 정책 설정 파일. 위치 함수가 계정 홈에서 낸 자리다.
        private func policyConfig(_ fixture: UsageFixture) -> URL {
            FeatureSwitch.policyConfigFile(accountHome: URL(fileURLWithPath: fixture.environment.inventory.home,
                                                            isDirectory: true))
        }

        /// 자동 대여 스위치를 켜고 현재 판 동의를 기록한다.
        private func enableAutoLending(_ fixture: UsageFixture) throws {
            let file = policyConfig(fixture)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try FeatureSwitch(feature: .autoLending, file: file).setEnabled(true)
            try FeatureConsent(file: file).record(.autoLending, at: UsageFixture.now)
        }

        /// 운영 원천의 효력 판독으로 발행한다 — 임시 홈의 정책 설정 파일을 발행마다 읽는다.
        @discardableResult
        private func publishReadingTheConfig(_ fixture: UsageFixture) throws -> UsagePublishReport {
            let effective = LendingSources.production(fixture.environment).autoLendingEffective
            return try fixture.publisher(sources: fixture.lendingSources(autoLendingEffective: effective))
                .publishOnce(now: UsageFixture.now)
        }

        /// 정책 설정 파일이 없으면(설정 키 없음) 덮어쓰기 파일이 없어도 대여는 자동 대여 꺼짐으로 닫힌다.
        @Test func missingAutoLendingKeyPublishesAutoLendingOff() throws {
            let fixture = try enrolled()
            #expect(!FileManager.default.fileExists(atPath: policyConfig(fixture).path))
            try publishReadingTheConfig(fixture)
            #expect(try reason(fixture) == "auto-lending-off")
            let lending = try #require(try fixture.publishedLending("cc"))
            #expect(LendingCommandCore.token(lending.get("state")) == "closed")
            #expect(LendingCommandCore.token(lending.get("mode")) == "auto")

            // 다른 키만 있는 설정 파일도 같다.
            try Data(#"{"borrow":{"enabled":true}}"#.utf8).write(to: policyConfig(fixture))
            try publishReadingTheConfig(fixture)
            #expect(try reason(fixture) == "auto-lending-off")
        }

        /// 기한이 지난 강제 열기 파일이 남아 있어도 설정 키가 없으면 같은 사유로 닫힌다.
        @Test func expiredForcedOpenWithoutTheKeyPublishesAutoLendingOff() throws {
            let fixture = try enrolled()
            try LendingOverrideStore(file: fixture.environment.lendingOverrideFile)
                .writeOpen(untilEpoch: Self.now, setAtEpoch: Self.now - 3600)
            try publishReadingTheConfig(fixture)
            #expect(try reason(fixture) == "auto-lending-off")
        }

        /// 스위치와 현재 판 동의가 함께 있으면 지금처럼 발행한다 — 키가 없을 때와 사유만 다르다.
        @Test func switchAndConsentKeepTheExistingPublish() throws {
            let fixture = try enrolled()
            try enableAutoLending(fixture)
            try publishReadingTheConfig(fixture)
            #expect(try reason(fixture) == "history-short")

            let baseline = try enrolled()
            try publish(baseline)
            #expect(try fixture.publishedLending("cc") == baseline.publishedLending("cc"))
        }

        /// 기한 안의 강제 열기는 설정 키가 없어도 열린다.
        @Test func forcedOpenWithinItsDeadlineOpensWithoutTheKey() throws {
            let fixture = try forcedOpen(ccLimit: nil, ccSession: 10)
            try publishReadingTheConfig(fixture)
            let lending = try #require(try fixture.publishedLending("cc"))
            #expect(LendingCommandCore.token(lending.get("state")) == "open")
            #expect(LendingCommandCore.token(lending.get("mode")) == "open")
        }

        /// 운영 원천의 효력 판독은 위치 함수가 낸 파일의 스위치와 동의를 매번 새로 읽는다.
        @Test func productionEffectFollowsTheSwitchAndConsentInThePolicyConfig() throws {
            let fixture = try enrolled()
            let effective = LendingSources.production(fixture.environment).autoLendingEffective
            #expect(!effective())
            let file = policyConfig(fixture)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try FeatureSwitch(feature: .autoLending, file: file).setEnabled(true)
            #expect(!effective())
            try FeatureConsent(file: file).record(.autoLending, at: UsageFixture.now)
            #expect(effective())
            try FeatureSwitch(feature: .autoLending, file: file).setEnabled(false)
            #expect(!effective())
        }

        /// 발행기는 정책 설정 파일의 이름을 스스로 잇지 않고 위치 함수에서 얻는다.
        @Test func publisherTakesThePolicyConfigFromTheLocationFunction() throws {
            let source = try String(
                contentsOf: packageRootDirectory().appendingPathComponent("Sources/CCLaneKit/Usage/UsagePublisher.swift"),
                encoding: .utf8)
            #expect(source.contains("FeatureSwitch.policyConfigFile("))
            #expect(!source.contains("cc-swap.config.json"))
        }
    }
}

extension UsagePublisherTests {
    /// 계정마다의 5시간 한도 유효 상태. 인벤토리 수동 지정, 조직 판정, 차용 중 cc 행의 기증자 상태를 본다.
    @Suite(.offPool) struct FiveHourLimits {
        private let trash = FixtureTrash()
        private static let orgAHash = UsageFixture.orgAHash
        private static let orgBHash = OrgHash(organizationUUID: UsageFixture.orgB).value

        /// 응답이 5시간 창을 보고하지 않은 성공 수집(`null` 5시간 창, 주간 리셋 있음) — 5시간 한도가 없다는 증거다.
        private static func fixedZero(_ id: String, weekly: Double = 30) -> UsageFixture.Collected {
            UsageFixture.ok(id, weekly: weekly, session: nil)
        }

        /// 5시간 창이 리셋 시각과 함께 보고된 성공 수집 — 5시간 한도가 있다는 증거다.
        private static func flowing(_ id: String, session: Double = 10, weekly: Double = 30) -> UsageFixture.Collected {
            UsageFixture.ok(id, weekly: weekly, session: session)
        }

        /// 차용 기록 한 벌. `home` 이 없으면 차용 없음으로 되돌린 기록 모양이다.
        private static func record(home: String?, donorID: String?) -> BorrowRecordRead {
            .valid(BorrowRecord(phase: home == nil ? .none : .borrowed(.steady), laneConfigDir: "/fixture/cc",
                                donor: donorID.map { BorrowRecordDonor(id: $0, configDir: "/fixture/\($0)", group: []) },
                                triggerWindow: home == nil ? nil : .fiveHour, homeWindows: .unknown, home: home,
                                sinceEpoch: 0, nonce: "fixture", writtenAtEpoch: 0, notBeforeEpoch: nil, attempt: 0))
        }

        @discardableResult
        private func publish(_ fixture: UsageFixture, sources: LendingSources) throws -> UsagePublishReport {
            try fixture.publisher(sources: sources).publishOnce(now: UsageFixture.now)
        }

        private func limit(_ fixture: UsageFixture, _ id: String) throws -> [String] {
            let pair = try #require(try fixture.publishedFiveHourLimit(id))
            return [pair.state, pair.source]
        }

        // MARK: - 수동 지정과 판정

        @Test func manualSettingWinsOverTheVerdictAndDisagreementWarnsOnce() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgA, others: [
                ("u1", UsageFixture.orgB, "\"unlimited\""),
            ])
            try fixture.writeCollection([Self.flowing("cc"), Self.flowing("u1")])
            let report = try publish(fixture, sources: fixture.lendingSources())
            #expect(try limit(fixture, "u1") == ["unlimited", "manual"])
            #expect(try limit(fixture, "cc") == ["limited", "auto"])
            let warnings = report.sideWarnings.filter { $0.hasPrefix("five-hour-limit-") }
            #expect(warnings == ["five-hour-limit-manual-disagrees u1 manual=unlimited auto=limited — 수동 지정을 쓴다"])
            #expect(report.sideWarnings.allSatisfy { !$0.contains(Self.orgAHash) && !$0.contains(Self.orgBHash) })
        }

        @Test func manualLimitedOverAnUnlimitedVerdictDoesNotWarn() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgA, others: [
                ("u1", UsageFixture.orgB, "\"limited\""), ("u2", UsageFixture.orgB, nil),
            ])
            try fixture.writeFiveHourLimitState(UsageFixture.fiveHourLimitState([(Self.orgBHash, "unlimited")]))
            try fixture.writeCollection([Self.flowing("cc"), Self.fixedZero("u1")])
            let report = try publish(fixture, sources: fixture.lendingSources())
            #expect(try limit(fixture, "u1") == ["limited", "manual"])
            #expect(try limit(fixture, "u2") == ["unlimited", "auto"])
            #expect(report.sideWarnings.isEmpty)
        }

        /// 한도 없는 계정의 `exhausted_until_epoch` 는 주간 창만 본다. 5시간 사용률 1.0 은 소진이 아니다.
        @Test func unlimitedAccountIgnoresAnExhaustedFiveHourWindow() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgA, others: [
                ("u1", UsageFixture.orgB, "\"unlimited\""),
            ])
            try fixture.writeCollection([Self.flowing("cc", session: 100), Self.flowing("u1", session: 100)])
            try publish(fixture, sources: fixture.lendingSources())
            #expect(try fixture.publishedExhaustedUntil("u1") == nil)
            #expect(try fixture.publishedExhaustedUntil("cc") == UsageFixture.nowEpoch + 3600)
            let window = try #require(try fixture.publishedRow("u1")?.get("windows"))
            guard case .present(.object(let windows)) = window,
                  case .present(.object(let fiveHour)) = windows.get("five_hour"),
                  case .present(.number(let utilization)) = fiveHour.get("utilization")
            else { Issue.record("5시간 창이 그대로 실리지 않았다"); return }
            #expect(utilization.doubleValue == 1)
        }

        // MARK: - 차용 중 cc 행

        /// 기록이 없으면 바인딩 홈 조직으로 차용 중을 가른다. 차용 중 cc 행은 cc 의 수동 지정 대신 같은 조직의
        /// 첫 cc 아닌 행의 유효 상태를 싣는다.
        @Test func borrowingCcRowCarriesTheDonorRowByBinding() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgB, ccLimit: "\"limited\"", others: [
                ("u0", UsageFixture.orgA, nil), ("u1", UsageFixture.orgB, "\"unlimited\""),
                ("u2", UsageFixture.orgB, "\"limited\""),
            ])
            try fixture.writeCollection([Self.flowing("u0"), Self.fixedZero("u1")])
            let report = try publish(fixture, sources: fixture.lendingSources(homeOrg: Self.orgAHash))
            #expect(try limit(fixture, "cc") == ["unlimited", "manual"])
            #expect(report.sideWarnings.filter { $0.hasPrefix("five-hour-limit-") }.isEmpty)
        }

        /// 차용 기록이 있으면 바인딩이 기증자를 가리켜도 기록의 `home` 으로 차용 중을 가르고, 기록의 `donor.id`
        /// 로 기증자 행을 고른다.
        @Test func borrowRecordHomeDecidesBorrowingAndItsDonorPicksTheRow() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgB, ccLimit: "\"limited\"", others: [
                ("u1", UsageFixture.orgB, nil), ("u2", UsageFixture.orgB, "\"unlimited\""),
            ])
            try fixture.writeCollection([Self.flowing("u1")])
            let orgA = Self.orgAHash
            let borrowing = fixture.lendingSources(homeOrg: Self.orgBHash,
                                                   borrowRecord: Self.record(home: "home", donorID: "u2"),
                                                   homeOrgForSlug: { $0 == "home" ? orgA : nil })
            try publish(fixture, sources: borrowing)
            #expect(try limit(fixture, "cc") == ["unlimited", "manual"])

            let missingDonor = fixture.lendingSources(homeOrg: Self.orgBHash,
                                                      borrowRecord: Self.record(home: "home", donorID: "gone"),
                                                      homeOrgForSlug: { $0 == "home" ? orgA : nil })
            try publish(fixture, sources: missingDonor)
            #expect(try limit(fixture, "cc") == ["limited", "auto"])

            try publish(fixture, sources: fixture.lendingSources(homeOrg: Self.orgBHash))
            #expect(try limit(fixture, "cc") == ["limited", "manual"])
        }

        /// `home` 이 없는 기록(차용 없음으로 되돌린 기록)은 기록 없음이고 바인딩 값으로 읽는다.
        @Test func recordWithoutHomeFallsBackToTheBinding() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgA, ccLimit: "\"unlimited\"", others: [
                ("u1", UsageFixture.orgA, "\"limited\""),
            ])
            try fixture.writeCollection([Self.fixedZero("cc")])
            let orgB = Self.orgBHash
            try publish(fixture, sources: fixture.lendingSources(homeOrg: Self.orgAHash,
                                                                 borrowRecord: Self.record(home: nil, donorID: nil),
                                                                 homeOrgForSlug: { _ in orgB }))
            #expect(try limit(fixture, "cc") == ["unlimited", "manual"])
        }

        /// 기록이 손상이거나 홈 조직·cc 행의 조직을 모르면 차용 여부를 가를 수 없어 cc 행의 수동 지정을 쓰지
        /// 않고, 그 사실을 경고 한 줄로 낸다.
        @Test func undecidableBorrowingIgnoresTheCcManualSettingAndWarns() throws {
            let expected = "five-hour-limit-manual-unused cc manual=unlimited — "
                + "홈 조직이나 cc 행의 조직을 몰라 차용 여부를 가를 수 없어 수동 지정을 쓰지 않았다"
            for (ccOrg, homeOrg, record) in [
                (UsageFixture.orgA as String?, Self.orgAHash as String?, BorrowRecordRead.corrupt),
                (UsageFixture.orgA, nil, .absent),
                (nil, Self.orgAHash, .absent),
            ] {
                let fixture = try UsageFixture(trash: trash)
                try fixture.writeFiveHourLimitInventory(ccOrg: ccOrg, ccLimit: "\"unlimited\"", others: [])
                try fixture.writeCollection([Self.flowing("cc")])
                let report = try publish(fixture, sources: fixture.lendingSources(homeOrg: homeOrg,
                                                                                  borrowRecord: record))
                let auto = ccOrg == nil ? "unknown" : "limited"
                #expect(try limit(fixture, "cc") == [auto, "auto"], "\(record)")
                #expect(report.sideWarnings.filter { $0.hasPrefix("five-hour-limit-") } == [expected], "\(record)")
            }
        }

        /// 조직 해시가 없는 행은 기증자 행이 되지 않는다. 기증자 행이 없으면 cc 행 조직의 판정을 `auto` 로 싣는다.
        @Test func rowWithoutOrgIsNeverTheDonor() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgB, ccLimit: "\"unlimited\"", others: [
                ("u1", nil, "\"unlimited\""),
            ])
            try fixture.writeCollection([Self.flowing("cc")])
            try publish(fixture, sources: fixture.lendingSources(homeOrg: Self.orgAHash))
            #expect(try limit(fixture, "u1") == ["unlimited", "manual"])
            #expect(try limit(fixture, "cc") == ["limited", "auto"])
        }

        // MARK: - 교체 회전 뒤 cc 행

        private static func superseded(manual: String, carried: String) -> String {
            "five-hour-limit-manual-superseded cc manual=\(manual) carried=\(carried) — "
                + "홈 슬러그가 가리키는 행의 상태를 실어 cc 행의 수동 지정을 쓰지 않았다"
        }

        /// 대화형 교체가 바인딩을 예약 계정 r1 로 옮긴 레인. 차용 기록이 없고 cc 행의 조직이 홈과 같아도 cc 행은
        /// 자신의 수동 `unlimited` 대신 r1 행의 수동 `limited` 를 싣고, 쓰지 않은 지정을 경고 한 줄로 낸다.
        @Test func swappedInRowManualSettingReplacesTheCcManualSetting() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgA, ccLimit: "\"unlimited\"", others: [
                ("r1", UsageFixture.orgA, "\"limited\""),
            ])
            try fixture.writeCollection([Self.flowing("cc")])
            let report = try publish(fixture, sources: fixture.lendingSources(homeOrg: Self.orgAHash,
                                                                              bindingSlug: "r1"))
            #expect(try limit(fixture, "cc") == ["limited", "manual"])
            #expect(report.sideWarnings.filter { $0.hasPrefix("five-hour-limit-") }
                        == [Self.superseded(manual: "unlimited", carried: "r1")])
            #expect(report.sideWarnings.allSatisfy { !$0.contains(Self.orgAHash) })
        }

        /// 바인딩된 예약 계정 행이 `auto` 면 cc 행은 그 행의 자동 판정을 싣는다 — cc 행 자신의 수동 `limited` 가
        /// 아니다.
        @Test func swappedInRowAutoVerdictReplacesTheCcManualSetting() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgA, ccLimit: "\"limited\"", others: [
                ("r1", UsageFixture.orgA, nil),
            ])
            try fixture.writeFiveHourLimitState(UsageFixture.fiveHourLimitState([(Self.orgAHash, "unlimited")]))
            try fixture.writeCollection([Self.fixedZero("cc")])
            let report = try publish(fixture, sources: fixture.lendingSources(homeOrg: Self.orgAHash,
                                                                              bindingSlug: "r1"))
            #expect(try limit(fixture, "r1") == ["unlimited", "auto"])
            #expect(try limit(fixture, "cc") == ["unlimited", "auto"])
            #expect(report.sideWarnings.filter { $0.hasPrefix("five-hour-limit-") }
                        == [Self.superseded(manual: "limited", carried: "r1")])
        }

        /// 바인딩 슬러그가 cc 행 아닌 인벤토리 행을 가리키지 않으면(없는 id, 또는 cc 행 자신) cc 행 자신의 수동
        /// 지정을 쓰고 경고하지 않는다.
        @Test func bindingSlugWithoutAnotherRowKeepsTheCcManualSetting() throws {
            for slug in ["elsewhere", "cc"] {
                let fixture = try UsageFixture(trash: trash)
                try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgA, ccLimit: "\"unlimited\"", others: [
                    ("r1", UsageFixture.orgA, "\"limited\""),
                ])
                try fixture.writeCollection([Self.fixedZero("cc")])
                let report = try publish(fixture, sources: fixture.lendingSources(homeOrg: Self.orgAHash,
                                                                                  bindingSlug: slug))
                #expect(try limit(fixture, "cc") == ["unlimited", "manual"], "\(slug)")
                #expect(report.sideWarnings.filter { $0.hasPrefix("five-hour-limit-") }.isEmpty, "\(slug)")
            }
        }

        /// 유효한 차용 기록이 있으면 홈 슬러그는 바인딩이 아니라 기록의 `home` 이다. cc 행의 조직이 그 홈과
        /// 같으면 cc 행은 기록의 `home` 과 id 가 같은 예약 계정 행의 상태를 싣는다.
        @Test func borrowRecordHomeSlugPicksTheCarriedRow() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgA, ccLimit: "\"unlimited\"", others: [
                ("r1", UsageFixture.orgA, "\"limited\""), ("d1", UsageFixture.orgB, "\"unlimited\""),
            ])
            try fixture.writeCollection([Self.flowing("cc")])
            let orgA = Self.orgAHash
            let report = try publish(fixture, sources: fixture.lendingSources(
                homeOrg: Self.orgBHash, bindingSlug: "d1", borrowRecord: Self.record(home: "r1", donorID: "d1"),
                homeOrgForSlug: { $0 == "r1" ? orgA : nil }))
            #expect(try limit(fixture, "cc") == ["limited", "manual"])
            #expect(report.sideWarnings.filter { $0.hasPrefix("five-hour-limit-") }
                        == [Self.superseded(manual: "unlimited", carried: "r1")])
        }

        // MARK: - 파킹된 cc 행

        private func org(_ fixture: UsageFixture, _ id: String) throws -> String? {
            guard case .present(.string(let value))? = try fixture.publishedRow(id)?.get("org_hash") else { return nil }
            return value.value
        }

        private func login(_ fixture: UsageFixture, _ id: String) throws -> String? {
            guard case .present(.string(let value))? = try fixture.publishedRow(id)?.get("login") else { return nil }
            return value.value
        }

        /// 비공유 차용 중 cc 계정은 파킹이다. cc 행은 설정 디렉터리에 적힌 기증자 조직이 아니라 금고의 자기 조직을
        /// 싣고 로그인 상태는 비며, cc 계정의 5시간 창은 기증자 조직의 판정에 섞이지 않고 자기 조직의 판정을 싣는다.
        @Test func parkedCcRowCarriesItsOwnOrganizationAndLimit() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgB, others: [("u1", UsageFixture.orgB, nil)])
            try fixture.writeFiveHourLimitState(UsageFixture.fiveHourLimitState([(Self.orgBHash, "unlimited")]))
            try fixture.writeCollection([Self.flowing("cc"), Self.fixedZero("u1")])
            let orgA = Self.orgAHash
            let prefix = fixture.inventory.prefix
            let record = BorrowRecordRead.valid(BorrowRecord(
                phase: .borrowed(.steady), laneConfigDir: prefix + "cc",
                donor: BorrowRecordDonor(id: "u1", configDir: prefix + "u1", group: []), triggerWindow: .fiveHour,
                homeWindows: .unknown, home: "cc", sinceEpoch: 0, nonce: "fixture", writtenAtEpoch: 0,
                notBeforeEpoch: nil, attempt: 0))
            try publish(fixture, sources: fixture.lendingSources(
                homeOrg: Self.orgBHash, bindingSlug: "u1", borrowRecord: record,
                homeOrgForSlug: { $0 == "cc" ? orgA : nil },
                positions: fixture.lanePositions(boundTo: "u1", borrow: record, vaultOrg: UsageFixture.orgA)))
            #expect(try org(fixture, "cc") == Self.orgAHash)
            #expect(try org(fixture, "u1") == Self.orgBHash)
            #expect(try login(fixture, "cc") == nil)
            #expect(try login(fixture, "u1") == "ok")
            #expect(try limit(fixture, "cc") == ["limited", "auto"])
            #expect(try limit(fixture, "u1") == ["unlimited", "auto"])
        }

        /// 다른 예약 계정으로 바뀐 레인에서 파킹된 cc 행은 들어온 계정의 상태가 아니라 자신의 수동 지정을 싣는다.
        @Test func parkedCcRowKeepsItsManualSetting() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgB, ccLimit: "\"unlimited\"", others: [
                ("r1", UsageFixture.orgB, "\"limited\""),
            ])
            try fixture.writeCollection([Self.fixedZero("cc")])
            let report = try publish(fixture, sources: fixture.lendingSources(
                homeOrg: Self.orgBHash, bindingSlug: "r1",
                positions: fixture.lanePositions(boundTo: "r1", vaultOrg: UsageFixture.orgA)))
            #expect(try limit(fixture, "cc") == ["unlimited", "manual"])
            #expect(report.sideWarnings.filter { $0.hasPrefix("five-hour-limit-") }.isEmpty)
        }

        /// 위치를 정하지 못한 cc 행은 조직과 로그인 상태를 비운다. 레인에 걸리지 않은 행은 그대로다.
        @Test func undecidedCcRowLeavesOrganizationAndLoginEmpty() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgB, others: [("u1", UsageFixture.orgB, nil)])
            try fixture.writeCollection([Self.flowing("cc"), Self.flowing("u1")])
            try publish(fixture, sources: fixture.lendingSources(
                positions: fixture.lanePositions(boundTo: nil, vaultOrg: UsageFixture.orgA)))
            #expect(try org(fixture, "cc") == nil)
            #expect(try login(fixture, "cc") == nil)
            #expect(try org(fixture, "u1") == Self.orgBHash)
            #expect(try login(fixture, "u1") == "ok")
        }

        /// 운영 원천은 레인의 설정 디렉터리를 안다. 레인에 걸린 계정은 금고의 바인딩으로 위치를 정한다.
        @Test func productionPositionsKnowTheLane() throws {
            let fixture = try UsageFixture(trash: trash)
            let home = URL(fileURLWithPath: fixture.environment.inventory.home, isDirectory: true)
            let layout = EngineEnv(vaultRoot: home.appendingPathComponent(".claude-cc/vault", isDirectory: true),
                                   runStateRoot: fixture.environment.usageDirectory, laneConfigRoots: [:]).vault
            try VaultBootstrap.ensure(layout)
            let account = BorrowPolicyFixture.account("home", configDir: home.appendingPathComponent(".claude-cc").path)
            let positions = LendingSources.production(fixture.environment).positions
            for (slug, expected) in [("r1", UsageSlotOwner.parked), ("home", .own)] {
                try PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: slug, generation: 2)]).encoded()
                    .write(to: layout.poolFile)
                #expect(positions().owner(of: account) == expected, "\(slug)")
            }
        }

        // MARK: - 판정 기억과 원천 판독

        /// 판정 기억을 읽지 못해도 발행은 계속되고, 그 회차의 자동 판정은 모두 모름이다.
        @Test func unreadableStateFileWarnsAndPublishesUnknown() throws {
            let fixture = try UsageFixture(trash: trash)
            try fixture.writeFiveHourLimitInventory(ccOrg: UsageFixture.orgA, others: [
                ("u1", UsageFixture.orgB, "\"limited\""),
            ])
            try fixture.writeCollection([Self.flowing("cc")])
            try fixture.writeFiveHourLimitState(Data("{".utf8))
            let report = try publish(fixture, sources: fixture.lendingSources())
            #expect(report.accountCount == 2)
            #expect(try limit(fixture, "cc") == ["unknown", "auto"])
            #expect(try limit(fixture, "u1") == ["limited", "manual"])
            let warnings = report.sideWarnings.filter { $0.contains(fixture.fiveHourLimitStateFile.path) }
            #expect(warnings.count == 1)
            #expect(warnings.first?.hasPrefix("5시간 한도 판정 기억 파일을 읽지 못했다") == true)
        }

        /// 바인딩 홈 조직은 한 회차에 한 번만 읽는다 — 유효 상태와 대여 갈래가 같은 값을 쓴다.
        @Test func bindingHomeOrgIsReadOncePerPublish() throws {
            let counted = try UsageFixture(trash: trash)
            try counted.writeLendingInventory()
            try counted.writeLendingCollection()
            let reads = ReadCounter()
            try publish(counted, sources: counted.lendingSources(homeOrgReads: reads))
            #expect(reads.count == 1)
            #expect(try counted.publishedLending("cc") != nil)
        }
    }
}
