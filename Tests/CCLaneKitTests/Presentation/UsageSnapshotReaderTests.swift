import Testing
import Foundation
@testable import CCLaneKit

// 사용량 판독기의 픽스처 시험. 판독기 소스는 `AppPresentation` 심볼릭 링크로 앱 타깃과 같은
// 파일을 이 모듈에 컴파일한다.
@Suite struct UsageSnapshotReaderTests {
    /// 고정 시각. 픽스처의 모든 epoch 는 이 값에서 상대로 잡는다.
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static var nowEpoch: Double { now.timeIntervalSince1970 }

    private static func window(utilization: Any = 0.42,
                               resetsIn: Double? = 3600,
                               observedAgo: Double = 60,
                               source: Any? = "oauth-usage") -> [String: Any] {
        var w: [String: Any] = [
            "utilization": utilization,
            "observed_at_epoch": nowEpoch - observedAgo,
        ]
        if let resetsIn { w["resets_at_epoch"] = nowEpoch + resetsIn }
        if let source { w["source"] = source }
        return w
    }

    private static func account(_ id: String,
                                fiveHour: Any? = window(),
                                sevenDay: Any? = window(utilization: 0.1, resetsIn: 86_400),
                                lending: Any? = nil) -> [String: Any] {
        var windows: [String: Any] = [:]
        if let fiveHour { windows["five_hour"] = fiveHour }
        if let sevenDay { windows["seven_day"] = sevenDay }
        var account: [String: Any] = [
            "id": id,
            "config_dir": "/Users/fixture/.claude-\(id)",
            "org_hash": "0000",
            "login": "ok",
            "status": "allowed",
            "exhausted_until_epoch": NSNull(),
            "windows": windows,
        ]
        if let lending { account["lending"] = lending }
        return account
    }

    /// 발행기가 cc 행에 싣는 `lending` 객체 하나. 키 순서와 칸은 발행기와 같다.
    private static func lendingObject(state: Any = "closed", overrides: [String: Any] = [:]) -> [String: Any] {
        var object: [String: Any] = [
            "state": state,
            "reason": "five-hour-cap",
            "mode": "open",
            "until_epoch": nowEpoch + 3600,
            "p_waived": true,
            "evaluated_at_epoch": nowEpoch - 30,
            "resets_at_epoch": nowEpoch + 36_000,
            "keep_bp": 1500,
            "ceiling_bp": 8500,
            "lendable_bp": 4000,
            "rate_bp_per_h": 50,
            "rate_source": "floor",
            "p_bp": 0,
            "m_bp": 1500,
            "net_armed": true,
            "donor_ready": false,
            "lent_live": 2,
            "trip_until_epoch": NSNull(),
        ]
        for (key, value) in overrides { object[key] = value }
        return object
    }

    private static func fixture(schema: Any = "cc-lane-usage v1",
                                writtenAgo: Double = 30,
                                interval: Any = 60,
                                accounts: [[String: Any]] = [account("a")]) -> Data {
        let root: [String: Any] = [
            "schema": schema,
            "written_at_epoch": nowEpoch - writtenAgo,
            "publish_interval_s": interval,
            "accounts": accounts,
        ]
        return try! JSONSerialization.data(withJSONObject: root)
    }

    private static func decode(_ data: Data) -> UsageSnapshot {
        UsageSnapshotReader.decode(data, now: now)
    }

    @Test func normalFileYieldsKnownWindows() {
        let snapshot = Self.decode(Self.fixture())
        #expect(snapshot.fileFailure == nil)
        let usage = snapshot.usage(for: "a")
        #expect(usage.fiveHour == .known(utilization: 0.42, resetsAtEpoch: Self.nowEpoch + 3600))
        #expect(usage.sevenDay.knownUtilization == 0.1)
        #expect(usage.status == "allowed")
    }

    @Test func schemaMismatchMakesEveryAccountUnknown() {
        for schema in ["cc-lane-usage v2", "cc-lane-usage v1 ", "CC-LANE-USAGE V1"] {
            let snapshot = Self.decode(Self.fixture(schema: schema))
            #expect(snapshot.fileFailure == .schemaMismatch)
            #expect(snapshot.usage(for: "a").fiveHour == .unknown(.schemaMismatch))
        }
    }

    @Test func missingFileMakesEveryAccountUnknown() throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reader = UsageSnapshotReader(path: dir.appendingPathComponent("cc-lane/usage.json"))
        let snapshot = reader.read(now: Self.now)
        #expect(snapshot.fileFailure == .fileMissing)
        #expect(snapshot.usage(for: "a") == .unknown(id: "a", reason: .fileMissing))
    }

    @Test func unparseableFileMakesEveryAccountUnknown() {
        #expect(Self.decode(Data("{ not json".utf8)).fileFailure == .parseFailed)
        #expect(Self.decode(Data("[1, 2]".utf8)).fileFailure == .parseFailed)
    }

    /// 파일 신선도의 경계 — 정확히 3배는 신선하고, 넘으면 낡았다.
    @Test func staleFileMakesEveryAccountUnknown() {
        #expect(Self.decode(Self.fixture(writtenAgo: 180, interval: 60)).fileFailure == nil)
        let stale = Self.decode(Self.fixture(writtenAgo: 181, interval: 60))
        #expect(stale.fileFailure == .fileStale)
        #expect(stale.usage(for: "a").fiveHour == .unknown(.fileStale))
    }

    @Test func missingFreshnessFieldsAreNotTreatedAsFresh() {
        #expect(Self.decode(Self.fixture(interval: 0)).fileFailure == .envelopeMalformed)
        #expect(Self.decode(Self.fixture(interval: "60")).fileFailure == .envelopeMalformed)
    }

    /// 창의 TTL 경계 — oauth-usage 는 1800 초.
    @Test func windowPastSourceTTLIsUnknown() {
        let fresh = Self.decode(Self.fixture(accounts: [Self.account("a", fiveHour: Self.window(observedAgo: 1800))]))
        #expect(fresh.usage(for: "a").fiveHour.knownUtilization == 0.42)
        let stale = Self.decode(Self.fixture(accounts: [Self.account("a", fiveHour: Self.window(observedAgo: 1801))]))
        #expect(stale.usage(for: "a").fiveHour == .unknown(.windowStale))
        // 다른 창은 제 판정을 유지한다.
        #expect(stale.usage(for: "a").sevenDay.knownUtilization == 0.1)
    }

    /// 리셋이 지난 창은 unknown 과 섞지 않으며, 창이 낡았어도 리셋 판정이 먼저다.
    @Test func windowPastResetIsResetElapsedNotUnknown() {
        let exact = Self.decode(Self.fixture(accounts: [Self.account("a", fiveHour: Self.window(resetsIn: 0))]))
        #expect(exact.usage(for: "a").fiveHour == .resetElapsed)
        let staleAndReset = Self.decode(Self.fixture(accounts: [
            Self.account("a", fiveHour: Self.window(utilization: 0.99, resetsIn: -10, observedAgo: 5000)),
        ]))
        #expect(staleAndReset.usage(for: "a").fiveHour == .resetElapsed)
        #expect(!staleAndReset.usage(for: "a").fiveHour.isUnknown)
    }

    /// TTL 표에 없는 출처는 모름이다. `tracker` 도 이제 TTL 없는 출처다 — 갓 관측한 창도 알려지지 않는다.
    @Test func sourceWithoutContractTTLIsUnknown() {
        let unknownSource = Self.decode(Self.fixture(accounts: [Self.account("a", fiveHour: Self.window(source: "poll"))]))
        #expect(unknownSource.usage(for: "a").fiveHour == .unknown(.sourceWithoutTTL))
        let tracker = Self.decode(Self.fixture(accounts: [
            Self.account("a", fiveHour: Self.window(observedAgo: 1, source: "tracker")),
        ]))
        #expect(tracker.usage(for: "a").fiveHour == .unknown(.sourceWithoutTTL))
        #expect(tracker.usage(for: "a").sevenDay.knownUtilization == 0.1)
        let noSource = Self.decode(Self.fixture(accounts: [Self.account("a", fiveHour: Self.window(source: nil))]))
        #expect(noSource.usage(for: "a").fiveHour == .unknown(.sourceWithoutTTL))
    }

    /// 1.0 을 넘는 사용률은 실제로 관측되며, 판독기도 표시도 클램프하지 않는다.
    @Test func utilizationAboveOneIsNotClamped() {
        let snapshot = Self.decode(Self.fixture(accounts: [Self.account("a", fiveHour: Self.window(utilization: 1.37))]))
        let reading = snapshot.usage(for: "a").fiveHour
        #expect(reading.knownUtilization == 1.37)
        #expect(AccountPresentation.percentText(reading) == "137%")
    }

    @Test func malformedOrAbsentWindowsAreUnknown() {
        let snapshot = Self.decode(Self.fixture(accounts: [
            Self.account("a", fiveHour: nil, sevenDay: NSNull()),
            Self.account("b", fiveHour: Self.window(utilization: true), sevenDay: ["source": "oauth-usage"]),
        ]))
        #expect(snapshot.usage(for: "a").fiveHour == .unknown(.windowAbsent))
        #expect(snapshot.usage(for: "a").sevenDay == .unknown(.windowAbsent))
        #expect(snapshot.usage(for: "b").fiveHour == .unknown(.windowMalformed))
        #expect(snapshot.usage(for: "b").sevenDay == .unknown(.windowMalformed))
    }

    // MARK: 대여 결정

    /// 결정이 실린 행은 모든 칸을 읽고, 결정이 없는 다른 행은 영향받지 않는다.
    @Test func lendingDecisionIsReadFieldByField() {
        let snapshot = Self.decode(Self.fixture(accounts: [
            Self.account("cc", lending: Self.lendingObject(overrides: ["trip_until_epoch": Self.nowEpoch + 7200])),
            Self.account("u1"),
        ]))
        #expect(snapshot.usage(for: "cc").lending == LendingReading(
            state: .closed, reason: "five-hour-cap", mode: "open", untilEpoch: Self.nowEpoch + 3600, pWaived: true,
            evaluatedAtEpoch: Self.nowEpoch - 30, resetsAtEpoch: Self.nowEpoch + 36_000, keepBp: 1500, ceilingBp: 8500,
            lendableBp: 4000, rateBpPerHour: 50, rateSource: "floor", pBp: 0, mBp: 1500, netArmed: true,
            donorReady: false, lentLive: 2, tripUntilEpoch: Self.nowEpoch + 7200))
        #expect(snapshot.usage(for: "u1").lending == nil)
        #expect(snapshot.usage(for: "cc").fiveHour == snapshot.usage(for: "u1").fiveHour)
    }

    /// 열림 결정의 `null` 칸은 `nil` 이다.
    @Test func lendingNullFieldsReadAsAbsent() {
        let snapshot = Self.decode(Self.fixture(accounts: [
            Self.account("cc", lending: Self.lendingObject(state: "open", overrides: [
                "reason": NSNull(), "mode": "auto", "until_epoch": NSNull(), "p_waived": false,
                "rate_source": NSNull(),
            ])),
        ]))
        let lending = snapshot.usage(for: "cc").lending
        #expect(lending?.state == .open)
        #expect(lending?.reason == nil)
        #expect(lending?.untilEpoch == nil)
        #expect(lending?.rateSource == nil)
        #expect(lending?.pWaived == false)
        #expect(lending?.tripUntilEpoch == nil)
    }

    /// 객체가 아니거나 `state` 가 값 밖이면 결정이 없는 것이다. 칸의 형이 다르면 그 칸만 비운다.
    @Test func malformedLendingIsNoDecision() {
        let cases: [Any] = [NSNull(), "open", 1, [Self.lendingObject()],
                            Self.lendingObject(state: "half"), Self.lendingObject(state: true),
                            Self.lendingObject(overrides: ["state": NSNull()])]
        for value in cases {
            let snapshot = Self.decode(Self.fixture(accounts: [Self.account("cc", lending: value)]))
            #expect(snapshot.usage(for: "cc").lending == nil, "\(value)")
            #expect(snapshot.usage(for: "cc").fiveHour.knownUtilization == 0.42, "\(value)")
        }
        let wrongTypes = Self.decode(Self.fixture(accounts: [
            Self.account("cc", lending: Self.lendingObject(overrides: ["net_armed": 1, "keep_bp": true, "mode": 3])),
        ])).usage(for: "cc").lending
        #expect(wrongTypes?.netArmed == nil)
        #expect(wrongTypes?.keepBp == nil)
        #expect(wrongTypes?.mode == nil)
        #expect(wrongTypes?.ceilingBp == 8500)
    }

    /// 낡거나 무효인 파일에서는 결정도 읽지 않는다 — 결정 없음, 곧 닫힘이다.
    @Test func staleFileCarriesNoLendingDecision() {
        let accounts = [Self.account("cc", lending: Self.lendingObject(state: "open"))]
        #expect(Self.decode(Self.fixture(writtenAgo: 180, accounts: accounts)).usage(for: "cc").lending?.state == .open)
        #expect(Self.decode(Self.fixture(writtenAgo: 181, accounts: accounts)).usage(for: "cc").lending == nil)
        #expect(Self.decode(Self.fixture(schema: "cc-lane-usage v2", accounts: accounts)).usage(for: "cc").lending
                == nil)
    }

    /// 5시간 한도 없음은 `five_hour_limit.state` 가 정확히 `unlimited` 일 때만이고, 창 판독은 흔들지 않는다.
    @Test func fiveHourUnlimitedOnlyForExactUnlimitedState() {
        func usage(_ limit: Any?) -> AccountUsage {
            var account = Self.account("a")
            if let limit { account["five_hour_limit"] = limit }
            return Self.decode(Self.fixture(accounts: [account])).usage(for: "a")
        }
        let unlimited = usage(["state": "unlimited"])
        #expect(unlimited.fiveHourUnlimited)
        #expect(unlimited.fiveHour == .known(utilization: 0.42, resetsAtEpoch: Self.nowEpoch + 3600))
        #expect(unlimited.sevenDay.knownUtilization == 0.1)

        let notUnlimited: [Any?] = [nil, ["state": "limited"], ["state": "unknown"], ["state": "Unlimited"],
                                    ["state": 1], ["state": true], ["state": NSNull()], [:] as [String: Any],
                                    "unlimited", NSNull(), [["state": "unlimited"]]]
        for limit in notUnlimited {
            #expect(!usage(limit).fiveHourUnlimited, "\(String(describing: limit))")
        }
        #expect(!AccountUsage.unknown(id: "a", reason: .fileMissing).fiveHourUnlimited)
    }

    /// 한도 판정은 닫힌 세 값만 그대로 읽고, 칸이 없거나 읽을 수 없으면 `nil` 이라 `unknown` 과 섞이지 않는다.
    @Test func fiveHourLimitReadsOnlyTheClosedStates() {
        func limit(_ value: Any?) -> FiveHourLimitReading? {
            var account = Self.account("a")
            if let value { account["five_hour_limit"] = value }
            return Self.decode(Self.fixture(accounts: [account])).usage(for: "a").fiveHourLimit
        }
        #expect(limit(["state": "unlimited"]) == .unlimited)
        #expect(limit(["state": "limited"]) == .limited)
        #expect(limit(["state": "unknown"]) == .unknown)

        let unreadable: [Any?] = [nil, ["state": "Unknown"], ["state": "pending"], ["state": ""], ["state": 1],
                                  ["state": true], ["state": NSNull()], [:] as [String: Any], "unknown", NSNull(),
                                  [["state": "unknown"]]]
        for value in unreadable {
            #expect(limit(value) == nil, "\(String(describing: value))")
        }
        #expect(AccountUsage.unknown(id: "a", reason: .fileMissing).fiveHourLimit == nil)
    }

    /// 발행본에서 읽은 행의 판정 전 여부 — 판정이 `unknown` 이고 5시간 창이 비고 조회가 성공한 행만이다.
    @Test func undeterminedFollowsThePublishedRow() {
        func usage(limit: String, collection: String, fiveHour: Any? = nil) -> AccountUsage {
            var account = Self.account("a", fiveHour: fiveHour)
            account["five_hour_limit"] = ["state": limit]
            account["collection"] = ["state": collection]
            return Self.decode(Self.fixture(accounts: [account])).usage(for: "a")
        }
        #expect(AccountPresentation.fiveHourUndetermined(usage(limit: "unknown", collection: "ok")))
        #expect(!AccountPresentation.fiveHourUndetermined(usage(limit: "unknown", collection: "failed")))
        #expect(!AccountPresentation.fiveHourUndetermined(usage(limit: "limited", collection: "ok")))
        #expect(!AccountPresentation.fiveHourUndetermined(usage(limit: "unknown", collection: "ok",
                                                                fiveHour: Self.window())))
    }

    // MARK: 수집 결과

    private static func usage(collection: Any?) -> AccountUsage {
        var account = Self.account("a")
        if let collection { account["collection"] = collection }
        return Self.decode(Self.fixture(accounts: [account])).usage(for: "a")
    }

    /// `collection` 객체의 네 칸을 읽고, 창 판독은 흔들지 않는다.
    @Test func collectionIsReadFieldByField() {
        let failed = Self.usage(collection: [
            "state": "failed", "reason": "rate-limited",
            "attempted_at_epoch": Self.nowEpoch - 30, "succeeded_at_epoch": Self.nowEpoch - 900,
        ])
        #expect(failed.collection == CollectionReading(state: .failed, reason: "rate-limited",
                                                       attemptedAtEpoch: Self.nowEpoch - 30,
                                                       succeededAtEpoch: Self.nowEpoch - 900))
        #expect(failed.fiveHour.knownUtilization == 0.42)

        let ok = Self.usage(collection: [
            "state": "ok", "reason": NSNull(),
            "attempted_at_epoch": Self.nowEpoch - 60, "succeeded_at_epoch": Self.nowEpoch - 60,
        ])
        #expect(ok.collection == CollectionReading(state: .ok, reason: nil, attemptedAtEpoch: Self.nowEpoch - 60,
                                                   succeededAtEpoch: Self.nowEpoch - 60))

        let pending = Self.usage(collection: [
            "state": "pending", "reason": NSNull(), "attempted_at_epoch": NSNull(), "succeeded_at_epoch": NSNull(),
        ])
        #expect(pending.collection == CollectionReading(state: .pending, reason: nil, attemptedAtEpoch: nil,
                                                        succeededAtEpoch: nil))
    }

    /// 객체가 아니거나 `state` 가 값 밖이면 수집 결과가 없는 것이다. 칸의 형이 다르면 그 칸만 비운다.
    @Test func malformedCollectionIsIgnored() {
        let cases: [Any?] = [nil, NSNull(), "ok", 1, [["state": "ok"]], [:] as [String: Any],
                             ["state": "OK"], ["state": "unknown"], ["state": true], ["state": NSNull()]]
        for value in cases {
            let usage = Self.usage(collection: value)
            #expect(usage.collection == nil, "\(String(describing: value))")
            #expect(usage.fiveHour.knownUtilization == 0.42, "\(String(describing: value))")
        }
        let wrongTypes = Self.usage(collection: [
            "state": "failed", "reason": 7, "attempted_at_epoch": "1800000000", "succeeded_at_epoch": true,
        ])
        #expect(wrongTypes.collection == CollectionReading(state: .failed, reason: nil, attemptedAtEpoch: nil,
                                                           succeededAtEpoch: nil))
    }

    /// 멈춘 시각은 정수일 때만 값이고, 다른 칸과 창 판독은 어느 값에서도 그대로다.
    @Test func collectionStopIsReadOnlyFromAnInteger() {
        func usage(_ stopped: Any?) -> AccountUsage {
            var collection: [String: Any] = [
                "state": "failed", "reason": "unauthorized",
                "attempted_at_epoch": Self.nowEpoch - 30, "succeeded_at_epoch": Self.nowEpoch - 900,
            ]
            if let stopped { collection["stopped_at_epoch"] = stopped }
            return Self.usage(collection: collection)
        }
        func expected(_ stopped: Double?) -> CollectionReading {
            CollectionReading(state: .failed, reason: "unauthorized", attemptedAtEpoch: Self.nowEpoch - 30,
                              succeededAtEpoch: Self.nowEpoch - 900, stoppedAtEpoch: stopped)
        }
        let stopped = usage(1_800_000_000)
        #expect(stopped.collection == expected(1_800_000_000))
        #expect(stopped.fiveHour.knownUtilization == 0.42)

        let notStopped: [Any?] = [nil, NSNull(), "1800000000", true, 1_800_000_000.5]
        for value in notStopped {
            let usage = usage(value)
            #expect(usage.collection == expected(nil), "\(String(describing: value))")
            #expect(usage.fiveHour.knownUtilization == 0.42, "\(String(describing: value))")
        }
    }

    /// 실패 종류는 문자열, 다음 시도 시각은 수일 때만 값이다. 없거나 형이 다르면 그 칸만 비고 다른 칸은 그대로다.
    @Test func collectionFailureKindAndNextAttemptAreReadFieldByField() {
        func collection(_ extra: [String: Any]) -> CollectionReading? {
            let base: [String: Any] = ["state": "failed", "reason": "credential-unreadable",
                                       "attempted_at_epoch": Self.nowEpoch - 30]
            return Self.usage(collection: base.merging(extra) { $1 }).collection
        }
        func expected(_ kind: String?, _ next: Double?) -> CollectionReading {
            CollectionReading(state: .failed, reason: "credential-unreadable", attemptedAtEpoch: Self.nowEpoch - 30,
                              succeededAtEpoch: nil, failureKind: kind, nextAttemptAtEpoch: next)
        }
        let next = Self.nowEpoch + 1770
        #expect(collection(["failure_kind": "untrusted-access", "next_attempt_at_epoch": next])
            == expected("untrusted-access", next))
        #expect(collection([:]) == expected(nil, nil))
        #expect(collection(["failure_kind": NSNull(), "next_attempt_at_epoch": NSNull()]) == expected(nil, nil))
        #expect(collection(["failure_kind": 7, "next_attempt_at_epoch": next]) == expected(nil, next))
        #expect(collection(["failure_kind": "timed-out", "next_attempt_at_epoch": "1800001770"])
            == expected("timed-out", nil))
        #expect(collection(["failure_kind": "timed-out", "next_attempt_at_epoch": true]) == expected("timed-out", nil))
    }

    @Test func accountAbsentFromFileIsUnknown() {
        #expect(Self.decode(Self.fixture()).usage(for: "zz") == .unknown(id: "zz", reason: .accountAbsent))
    }

    /// unknown 은 어떤 표시 경로로도 여유(0%)로 읽히지 않는다.
    @Test func unknownIsNeverRenderedAsHeadroom() {
        for reason in [UsageUnknownReason.fileMissing, .fileStale, .windowStale, .sourceWithoutTTL] {
            let reading = WindowReading.unknown(reason)
            #expect(reading.knownUtilization == nil)
            #expect(AccountPresentation.percentText(reading) == "?")
        }
    }

    @Test func pathFollowsXDGStateHomeWhenNonEmpty() {
        let xdg = UsageSnapshotReader.defaultPath(environment: ["XDG_STATE_HOME": "/x/state", "HOME": "/h"])
        #expect(xdg?.path == "/x/state/cc-lane/usage.json")
        let unset = UsageSnapshotReader.defaultPath(environment: ["HOME": "/h"])
        #expect(unset?.path == "/h/.local/state/cc-lane/usage.json")
        let empty = UsageSnapshotReader.defaultPath(environment: ["XDG_STATE_HOME": "", "HOME": "/h"])
        #expect(empty?.path == "/h/.local/state/cc-lane/usage.json")
        #expect(UsageSnapshotReader.defaultPath(environment: [:]) == nil)
        #expect(UsageSnapshotReader(path: nil).read(now: Self.now).fileFailure == .pathUnresolved)
    }

    @Test func readerReadsFixtureFromDisk() throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = UsageSnapshotReader.defaultPath(environment: ["XDG_STATE_HOME": dir.path])!
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.fixture().write(to: path)
        #expect(UsageSnapshotReader(path: path).read(now: Self.now).usage(for: "a").fiveHour.knownUtilization == 0.42)
    }
}

/// 이 디렉터리의 시험이 쓰는 임시 디렉터리. 호출자가 지운다.
func presentationTemporaryDirectory() throws -> URL {
    let dir = testTemporaryRoot
        .appendingPathComponent("cclane-presentation-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}
