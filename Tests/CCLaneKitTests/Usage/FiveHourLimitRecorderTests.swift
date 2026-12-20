import Testing
import Foundation
@testable import CCLaneKit

/// 5시간 한도 판정기. 입력은 계정마다의 마지막 성공 관측이다. 5시간 창 객체에 리셋 시각이 있으면 `limited`,
/// 5시간 창이 `null` 인 성공 관측이 이어지는 구간 안에서 같은 주간 회차의 주간 사용률이 200bp 이상 오르면
/// `unlimited` 이고, 리셋 시각이 없는 5시간 객체는 근거가 아니다. 같은 관측 시각은 한 번만 센다.
@Suite(.offPool) struct FiveHourLimitRecorderTests {
    private let trash = FixtureTrash()

    /// 첫 관측 시각과 그 회차의 주간 리셋 시각.
    private static let start: Double = 1_800_000_000
    private static let weeklyReset: Double = start + 86_400

    private static let orgA = OrgHash(organizationUUID: UsageFixture.orgA)
    private static let orgB = OrgHash(organizationUUID: UsageFixture.orgB)

    private func recorder() throws -> FiveHourLimitRecorder {
        let root = testTemporaryRoot
            .appendingPathComponent("cc-lane-five-hour-limit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        return FiveHourLimitRecorder(stateFile: root.appendingPathComponent("five-hour-limit-state.json"))
    }

    /// 관측 시각 `start + offset` 의 5시간 창. 리셋은 관측에서 `resetIn` 초 뒤이고, `nil` 이면 리셋이 없다.
    private static func fiveHour(_ percent: Double, resetIn: Double?, at offset: Double) -> UsageCollectionWindow {
        UsageCollectionWindow(utilization: percent / 100, resetsAtEpoch: resetIn.map { Int64(start + offset + $0) })
    }

    /// 주간 창. 리셋은 절대 시각이고, `nil` 이면 리셋이 없다.
    private static func weekly(_ percent: Double, reset: Double? = weeklyReset) -> UsageCollectionWindow {
        UsageCollectionWindow(utilization: percent / 100, resetsAtEpoch: reset.map { Int64($0) })
    }

    /// 관측 시각 `start + offset` 에 성공한 계정.
    private static func account(_ id: String = "work", org: OrgHash? = orgA, at offset: Double,
                                fiveHour: UsageCollectionWindow?, sevenDay: UsageCollectionWindow?) -> UsageAccount {
        let observed = Int64(start + offset)
        var row = UsageAccount(id: id, configDir: "/fixture/\(id)", orgHash: org, login: nil, status: nil,
                               fiveHour: fiveHour.flatMap { UsageWindow($0, observedAtEpoch: observed) },
                               sevenDay: sevenDay.flatMap { UsageWindow($0, observedAtEpoch: observed) },
                               resetPasses: nil)
        row.collection = UsageCollectionStatus(state: .ok, reason: nil, attemptedAtEpoch: observed,
                                               succeededAtEpoch: observed)
        return row
    }

    /// 5시간 창이 `null` 인 성공 관측 하나.
    private static func nullFive(_ weeklyPercent: Double, at offset: Double, id: String = "work",
                                 org: OrgHash? = orgA, reset: Double = weeklyReset) -> UsageAccount {
        account(id, org: org, at: offset, fiveHour: nil, sevenDay: weekly(weeklyPercent, reset: reset))
    }

    /// 성공한 적이 없는 계정.
    private static func neverSucceeded(_ id: String, org: OrgHash? = orgA) -> UsageAccount {
        var row = UsageAccount(id: id, configDir: "/fixture/\(id)", orgHash: org, login: nil, status: nil,
                               fiveHour: nil, sevenDay: nil, resetPasses: nil)
        row.collection = UsageCollectionStatus(state: .failed, reason: .tokenExpired,
                                               attemptedAtEpoch: Int64(start), succeededAtEpoch: nil)
        return row
    }

    @discardableResult
    private func observe(_ recorder: FiveHourLimitRecorder, _ accounts: UsageAccount...,
                         at offset: Double) -> FiveHourLimitRecorder.Outcome {
        recorder.record(accounts, now: Int64(Self.start + offset))
    }

    private func stored(_ recorder: FiveHourLimitRecorder) throws -> FiveHourLimitStateDocument {
        guard case .present(let state, _) = FiveHourLimitStateStore(file: recorder.stateFile).read() else {
            Issue.record("판정 기억 파일이 읽히지 않는다")
            throw CancellationError()
        }
        return state
    }

    // MARK: - 근거

    @Test func flatNullFiveHourStaysUnknownAndKeepsTheRun() throws {
        let recorder = try recorder()
        observe(recorder, Self.nullFive(45, at: 0), at: 0)
        let outcome = observe(recorder, Self.nullFive(45, at: 600), at: 600)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        #expect(outcome.warnings.isEmpty)
        let entry = try #require(try stored(recorder).orgs.first)
        #expect(entry.decidedAt == nil)
        #expect(entry.lastObservedAt == Self.start + 600)
        #expect(entry.run == FiveHourLimitState.Run(startWeeklyUtilization: 0.45, weeklyResetAt: Self.weeklyReset,
                                                    startedAt: Self.start, lastZeroObservedAt: Self.start + 600))
    }

    @Test func fiveHourWindowWithAResetIsLimitedWhateverItsUtilization() throws {
        for percent in [0.0, 5] {
            let recorder = try recorder()
            let outcome = observe(recorder, Self.account(at: 0, fiveHour: Self.fiveHour(percent, resetIn: 18_000, at: 0),
                                                         sevenDay: Self.weekly(45)), at: 0)
            #expect(outcome.state(of: Self.orgA.value) == .limited)
            let entry = try #require(try stored(recorder).orgs.first)
            #expect(entry.decidedAt == Int64(Self.start))
            #expect(entry.run == nil)
        }
    }

    @Test func fiveHourWindowWithoutAResetIsNoEvidence() throws {
        let recorder = try recorder()
        observe(recorder, Self.nullFive(45, at: 0), at: 0)
        let before = try #require(try stored(recorder).orgs.first)
        let outcome = observe(recorder, Self.account(at: 600, fiveHour: Self.fiveHour(30, resetIn: nil, at: 600),
                                                     sevenDay: Self.weekly(46)), at: 600)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        let after = try #require(try stored(recorder).orgs.first)
        #expect(after.run == before.run)
        #expect(after.lastObservedAt == Self.start + 600)
        // 구간은 끊기지 않았으므로 다음 `null` 관측이 같은 구간을 잇는다.
        #expect(observe(recorder, Self.nullFive(47, at: 1200), at: 1200).state(of: Self.orgA.value) == .unlimited)
    }

    @Test func riseOf200BasisPointsInsideTheRunIsUnlimited() throws {
        let recorder = try recorder()
        observe(recorder, Self.nullFive(45, at: 0), at: 0)
        observe(recorder, Self.nullFive(46, at: 600), at: 600)
        let outcome = observe(recorder, Self.nullFive(47, at: 1200), at: 1200)
        #expect(outcome.state(of: Self.orgA.value) == .unlimited)
        #expect(try stored(recorder).orgs.first?.decidedAt == Int64(Self.start + 1200))
    }

    @Test func riseOf199BasisPointsGivesNoVerdict() throws {
        let recorder = try recorder()
        observe(recorder, Self.nullFive(45, at: 0), at: 0)
        let outcome = observe(recorder, Self.nullFive(46.99, at: 600), at: 600)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
    }

    @Test func limitedTurnsUnlimitedOnlyThroughANewRun() throws {
        let recorder = try recorder()
        observe(recorder, Self.account(at: 0, fiveHour: Self.fiveHour(3, resetIn: 9_000, at: 0),
                                       sevenDay: Self.weekly(44)), at: 0)
        observe(recorder, Self.nullFive(45, at: 600), at: 600)
        let outcome = observe(recorder, Self.nullFive(47, at: 1200), at: 1200)
        #expect(outcome.state(of: Self.orgA.value) == .unlimited)
    }

    @Test func fiveHourWindowWithAResetTurnsUnlimitedBackToLimited() throws {
        let recorder = try recorder()
        observe(recorder, Self.nullFive(45, at: 0), at: 0)
        #expect(observe(recorder, Self.nullFive(47, at: 600), at: 600).state(of: Self.orgA.value) == .unlimited)
        let outcome = observe(recorder, Self.account(at: 1200, fiveHour: Self.fiveHour(0, resetIn: 17_000, at: 1200),
                                                     sevenDay: Self.weekly(48)), at: 1200)
        #expect(outcome.state(of: Self.orgA.value) == .limited)
        let entry = try #require(try stored(recorder).orgs.first)
        #expect(entry.decidedAt == Int64(Self.start + 1200))
        #expect(entry.run == nil)
    }

    // MARK: - 구간 재기준

    @Test func weeklyResetMovingPastToleranceStartsANewRun() throws {
        let recorder = try recorder()
        observe(recorder, Self.nullFive(45, at: 0), at: 0)
        let moved = Self.weeklyReset + 121
        let outcome = observe(recorder, Self.nullFive(47, at: 600, reset: moved), at: 600)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        let run = try #require(try stored(recorder).orgs.first?.run)
        #expect(run.startWeeklyUtilization == 0.47)
        #expect(run.weeklyResetAt == moved)
        #expect(observe(recorder, Self.nullFive(49, at: 1200, reset: moved), at: 1200)
            .state(of: Self.orgA.value) == .unlimited)
    }

    @Test func weeklyResetInsideToleranceKeepsTheRun() throws {
        let recorder = try recorder()
        observe(recorder, Self.nullFive(45, at: 0), at: 0)
        let outcome = observe(recorder, Self.nullFive(47, at: 600, reset: Self.weeklyReset + 120), at: 600)
        #expect(outcome.state(of: Self.orgA.value) == .unlimited)
    }

    @Test func weeklyDecreaseStartsANewRun() throws {
        let recorder = try recorder()
        observe(recorder, Self.nullFive(45, at: 0), at: 0)
        observe(recorder, Self.nullFive(44, at: 600), at: 600)
        #expect(observe(recorder, Self.nullFive(45.99, at: 1200), at: 1200).state(of: Self.orgA.value) == .unknown)
        #expect(observe(recorder, Self.nullFive(46, at: 1800), at: 1800).state(of: Self.orgA.value) == .unlimited)
    }

    @Test func gapOverContinuityStartsANewRun() throws {
        let gapped = try recorder()
        observe(gapped, Self.nullFive(45, at: 0), at: 0)
        let outcome = observe(gapped, Self.nullFive(47, at: 1801), at: 1801)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        #expect(try stored(gapped).orgs.first?.run?.startedAt == Self.start + 1801)

        let joined = try recorder()
        observe(joined, Self.nullFive(45, at: 0), at: 0)
        #expect(observe(joined, Self.nullFive(47, at: 1800), at: 1800).state(of: Self.orgA.value) == .unlimited)
    }

    @Test func nullFiveHourWithoutAWeeklyResetKeepsTheStateAndClearsTheRun() throws {
        for sevenDay in [nil, Self.weekly(48, reset: nil)] {
            let recorder = try recorder()
            observe(recorder, Self.nullFive(45, at: 0), at: 0)
            observe(recorder, Self.nullFive(47, at: 600), at: 600)
            let outcome = observe(recorder, Self.account(at: 1200, fiveHour: nil, sevenDay: sevenDay), at: 1200)
            #expect(outcome.state(of: Self.orgA.value) == .unlimited)
            let entry = try #require(try stored(recorder).orgs.first)
            #expect(entry.run == nil)
            #expect(entry.decidedAt == Int64(Self.start + 600))
        }
    }

    // MARK: - 같은 관측과 조직 병합

    @Test func aRepublishedObservationIsCountedOnce() throws {
        let recorder = try recorder()
        let carried = Self.nullFive(45, at: 0)
        observe(recorder, carried, at: 0)
        let past = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: recorder.stateFile.path)
        // 수집이 실패한 계정은 마지막 성공을 원래 관측 시각으로 다시 싣는다 — 새 관측이 아니다.
        observe(recorder, carried, at: 600)
        observe(recorder, carried, at: 1200)
        let attributes = try FileManager.default.attributesOfItem(atPath: recorder.stateFile.path)
        #expect(attributes[.modificationDate] as? Date == past)
        let entry = try #require(try stored(recorder).orgs.first)
        #expect(entry.run?.lastZeroObservedAt == Self.start)
        #expect(entry.lastObservedAt == Self.start)
    }

    @Test func anOrgsObservationsAreMergedInObservedTimeOrder() throws {
        // 문서 순서는 늦은 관측이 먼저다. 문서 순서로 세면 늦은 47% 가 구간을 열고 이른 45% 가 감소로 새 구간을
        // 열어 판정이 서지 않는다.
        let recorder = try recorder()
        let outcome = observe(recorder, Self.nullFive(47, at: 600, id: "late"), Self.nullFive(45, at: 0, id: "early"),
                              at: 600)
        #expect(outcome.state(of: Self.orgA.value) == .unlimited)
        #expect(try stored(recorder).orgs.first?.lastObservedAt == Self.start + 600)
    }

    @Test func observationsAtTheSameTimeCountTheFirstInDocumentOrder() throws {
        let recorder = try recorder()
        observe(recorder, Self.nullFive(45, at: 0), at: 0)
        let outcome = observe(recorder, Self.nullFive(45.5, at: 600, id: "first"),
                              Self.nullFive(47, at: 600, id: "second"), at: 600)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        #expect(try stored(recorder).orgs.first?.run?.startWeeklyUtilization == 0.45)
    }

    @Test func anObservationOlderThanTheCountedOneIsSkipped() throws {
        let recorder = try recorder()
        observe(recorder, Self.nullFive(45, at: 600, id: "fresh"), at: 600)
        let outcome = observe(recorder, Self.nullFive(45, at: 600, id: "fresh"),
                              Self.account("older", at: 300, fiveHour: Self.fiveHour(5, resetIn: 9_000, at: 300),
                                           sevenDay: Self.weekly(44)), at: 900)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        #expect(try stored(recorder).orgs.first?.run != nil)
    }

    @Test func orgsAreJudgedApartInFirstSeenOrder() throws {
        let recorder = try recorder()
        let outcome = observe(recorder, Self.nullFive(45, at: 0),
                              Self.account("other", org: Self.orgB, at: 0, fiveHour: Self.fiveHour(5, resetIn: 9_000, at: 0),
                                           sevenDay: Self.weekly(30)), at: 0)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        #expect(outcome.state(of: Self.orgB.value) == .limited)
        #expect(try stored(recorder).orgs.map(\.orgHash) == [Self.orgA.value, Self.orgB.value])
    }

    @Test func accountsWithoutASuccessOrAnOrgAreIgnoredAndNoFileIsCreated() throws {
        let recorder = try recorder()
        let outcome = observe(recorder, Self.neverSucceeded("failing"),
                              Self.account("orgless", org: nil, at: 0, fiveHour: Self.fiveHour(5, resetIn: 9_000, at: 0),
                                           sevenDay: nil), at: 0)
        #expect(outcome.states.isEmpty)
        #expect(outcome.warnings.isEmpty)
        #expect(outcome.state(of: nil) == .unknown)
        #expect(!FileManager.default.fileExists(atPath: recorder.stateFile.path))
    }

    /// 조직이 빈 행은 다른 조직의 구간과 판정을 바꾸지 않는다.
    @Test func aRowWithoutAnOrgLeavesOtherOrgsUntouched() throws {
        let alone = try recorder(), mixed = try recorder()
        for (offset, weekly) in [(0.0, 45.0), (600, 46), (1200, 47)] {
            observe(alone, Self.nullFive(weekly, at: offset), at: offset)
            observe(mixed, Self.account("cc", org: nil, at: offset + 30,
                                        fiveHour: Self.fiveHour(80, resetIn: 3600, at: offset + 30),
                                        sevenDay: Self.weekly(90)),
                    Self.nullFive(weekly, at: offset), at: offset)
        }
        let expected = try stored(alone).orgs
        #expect(try stored(mixed).orgs == expected)
        #expect(expected.map(\.orgHash) == [Self.orgA.value])
        #expect(expected.first?.state == .unlimited)
    }

    @Test func aFailingAccountDoesNotTakeTheOrgsTurn() throws {
        let recorder = try recorder()
        let limited = Self.account("busy", at: 0, fiveHour: Self.fiveHour(5, resetIn: 9_000, at: 0),
                                   sevenDay: Self.weekly(45))
        let outcome = observe(recorder, Self.neverSucceeded("failing"), limited, at: 0)
        #expect(outcome.state(of: Self.orgA.value) == .limited)
    }

    // MARK: - 기억 파일

    @Test func unreadableFileWarnsGivesUnknownAndIsPreservedAsCorrupt() throws {
        let recorder = try recorder()
        let garbage = Data("{\"schema\": \"cc-lane-five-hour-limit-state v1\", \"orgs\": [1]}\n".utf8)
        try garbage.write(to: recorder.stateFile)
        let outcome = observe(recorder, Self.account(at: 0, fiveHour: Self.fiveHour(5, resetIn: 9_000, at: 0),
                                                     sevenDay: Self.weekly(45)), at: 0)
        #expect(outcome.states.isEmpty)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        #expect(outcome.warnings.count == 1)
        #expect(outcome.warnings.allSatisfy { !$0.contains(Self.orgA.value) })
        #expect(try Data(contentsOf: recorder.corruptFile) == garbage)
        #expect(try stored(recorder).orgs.map(\.state) == [.limited])
        #expect(observe(recorder, Self.nullFive(45, at: 600), at: 600).state(of: Self.orgA.value) == .limited)
    }

    @Test func fileIsWrittenOwnerOnlyAndRoundTripsByteForByte() throws {
        let recorder = try recorder()
        observe(recorder, Self.nullFive(45.5, at: 1), at: 1)
        let bytes = try Data(contentsOf: recorder.stateFile)
        let document = try #require(FiveHourLimitStateDocument(try CanonJSON.parse(bytes)))
        #expect(document.bytes == bytes)
        #expect(document.orgs.first?.run?.startedAt == Self.start + 1)
        #expect(document.orgs.first?.lastObservedAt == Self.start + 1)
        let attributes = try FileManager.default.attributesOfItem(atPath: recorder.stateFile.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func documentWithUnknownKeysIsReadAndWrongTypesAreNot() throws {
        let good = """
            {"schema": "cc-lane-five-hour-limit-state v1", "extra": 1, "orgs": [{"org_hash": "abc", \
            "state": "unlimited", "decided_at": 1800000000, "run": null, "note": "x"}, {"org_hash": "def", \
            "state": "limited", "decided_at": null, "run": null, "last_observed_at": 1800000600}]}
            """
        let parsed = try #require(FiveHourLimitStateDocument(try CanonJSON.parse(Data(good.utf8))))
        #expect(parsed.orgs == [
            FiveHourLimitState.Entry(orgHash: "abc", state: .unlimited, decidedAt: 1_800_000_000, run: nil),
            FiveHourLimitState.Entry(orgHash: "def", state: .limited, decidedAt: nil, run: nil,
                                     lastObservedAt: 1_800_000_600),
        ])
        for bad in [
            "{\"schema\": \"cc-lane-five-hour-limit-state v2\", \"orgs\": []}",
            "{\"schema\": \"cc-lane-five-hour-limit-state v1\", \"orgs\": [{\"org_hash\": \"abc\", \"state\": \"maybe\", "
                + "\"decided_at\": null, \"run\": null}]}",
            "{\"schema\": \"cc-lane-five-hour-limit-state v1\", \"orgs\": [{\"org_hash\": \"abc\", \"state\": \"limited\", "
                + "\"decided_at\": 1.5, \"run\": null}]}",
            "{\"schema\": \"cc-lane-five-hour-limit-state v1\", \"orgs\": [{\"org_hash\": \"abc\", \"state\": \"limited\", "
                + "\"decided_at\": null, \"run\": {\"started_at\": 1}}]}",
            "{\"schema\": \"cc-lane-five-hour-limit-state v1\", \"orgs\": [{\"org_hash\": \"abc\", \"state\": \"limited\", "
                + "\"decided_at\": null, \"run\": null, \"last_observed_at\": \"1800000600\"}]}",
        ] {
            #expect(FiveHourLimitStateDocument(try CanonJSON.parse(Data(bad.utf8))) == nil)
        }
    }
}
