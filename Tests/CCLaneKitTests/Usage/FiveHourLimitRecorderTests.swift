import Testing
import Foundation
@testable import CCLaneKit

/// 5시간 한도 판정기. 조직마다 고정 0 관측(5시간 사용률 0, 남은 시간 17990초 이상)이 이어지는 구간을 기억하고,
/// 그 구간 안에서 같은 주간 회차의 주간 사용률이 200bp 이상 오르면 `unlimited`, 5시간 사용률이 양수거나 창이
/// 흐르면 `limited` 다.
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

    /// 관측 시각 `observedAt` 의 창. 리셋은 관측 시각에서 `resetIn` 초 뒤이고, `nil` 이면 리셋이 없다.
    private static func window(_ percent: Double, resetIn: Double?, observedAt: Double) -> UsageWindow? {
        UsageWindow(percentRaw: percent, resetCocoa: resetIn.map { UsageFixture.cocoa(observedAt + $0) },
                    lastUpdatedCocoa: UsageFixture.cocoa(observedAt))
    }

    /// 관측 시각 `observedAt` 의 주간 창. 리셋은 절대 시각이다.
    private static func weekly(_ percent: Double, observedAt: Double, reset: Double = weeklyReset) -> UsageWindow? {
        UsageWindow(percentRaw: percent, resetCocoa: UsageFixture.cocoa(reset),
                    lastUpdatedCocoa: UsageFixture.cocoa(observedAt))
    }

    private static func account(_ id: String = "work", org: OrgHash? = orgA, fiveHour: UsageWindow?,
                                sevenDay: UsageWindow?) -> UsageAccount {
        UsageAccount(id: id, configDir: "/fixture/\(id)", orgHash: org, login: nil, status: nil,
                     fiveHour: fiveHour, sevenDay: sevenDay, resetPasses: nil)
    }

    /// 고정 0 관측 하나. 5시간 창은 사용률 0, 리셋 = 관측 + 18000초다.
    private static func fixedZero(_ weeklyPercent: Double, at offset: Double, org: OrgHash? = orgA,
                                  reset: Double = weeklyReset) -> UsageAccount {
        let observed = start + offset
        return account(org: org, fiveHour: window(0, resetIn: 18_000, observedAt: observed),
                       sevenDay: weekly(weeklyPercent, observedAt: observed, reset: reset))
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

    // MARK: - 판정

    @Test func flatFixedZeroStaysUnknownAndKeepsTheRun() throws {
        let recorder = try recorder()
        observe(recorder, Self.fixedZero(45, at: 0), at: 0)
        let outcome = observe(recorder, Self.fixedZero(45, at: 600), at: 600)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        #expect(outcome.warnings.isEmpty)
        let entry = try #require(try stored(recorder).orgs.first)
        #expect(entry.decidedAt == nil)
        #expect(entry.run == FiveHourLimitState.Run(startWeeklyUtilization: 0.45, weeklyResetAt: Self.weeklyReset,
                                                    startedAt: Self.start, lastZeroObservedAt: Self.start + 600))
    }

    @Test func positiveFiveHourIsLimited() throws {
        let recorder = try recorder()
        let observed = Self.start
        let outcome = observe(recorder, Self.account(fiveHour: Self.window(0.5, resetIn: 18_000, observedAt: observed),
                                                     sevenDay: Self.weekly(45, observedAt: observed)), at: 0)
        #expect(outcome.state(of: Self.orgA.value) == .limited)
        let entry = try #require(try stored(recorder).orgs.first)
        #expect(entry.decidedAt == Int64(Self.start))
        #expect(entry.run == nil)
    }

    @Test func riseOf200BasisPointsInsideTheRunIsUnlimited() throws {
        let recorder = try recorder()
        observe(recorder, Self.fixedZero(45, at: 0), at: 0)
        observe(recorder, Self.fixedZero(46, at: 600), at: 600)
        let outcome = observe(recorder, Self.fixedZero(47, at: 1200), at: 1200)
        #expect(outcome.state(of: Self.orgA.value) == .unlimited)
        #expect(try stored(recorder).orgs.first?.decidedAt == Int64(Self.start + 1200))
    }

    @Test func riseOf199BasisPointsGivesNoVerdict() throws {
        let recorder = try recorder()
        observe(recorder, Self.fixedZero(45, at: 0), at: 0)
        let outcome = observe(recorder, Self.fixedZero(46.99, at: 600), at: 600)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
    }

    @Test func flowingZeroWindowIsLimitedAndTheBoundaryIsNot() throws {
        let flowing = try recorder()
        let observed = Self.start
        let outcome = observe(flowing, Self.account(fiveHour: Self.window(0, resetIn: 17_989, observedAt: observed),
                                                    sevenDay: Self.weekly(45, observedAt: observed)), at: 0)
        #expect(outcome.state(of: Self.orgA.value) == .limited)

        let boundary = try recorder()
        let kept = observe(boundary, Self.account(fiveHour: Self.window(0, resetIn: 17_990, observedAt: observed),
                                                  sevenDay: Self.weekly(45, observedAt: observed)), at: 0)
        #expect(kept.state(of: Self.orgA.value) == .unknown)
        #expect(try stored(boundary).orgs.first?.run != nil)
    }

    @Test func limitedTurnsUnlimitedOnlyThroughANewRun() throws {
        let recorder = try recorder()
        let observed = Self.start
        observe(recorder, Self.account(fiveHour: Self.window(3, resetIn: 9_000, observedAt: observed),
                                       sevenDay: Self.weekly(44, observedAt: observed)), at: 0)
        observe(recorder, Self.fixedZero(45, at: 600), at: 600)
        let outcome = observe(recorder, Self.fixedZero(47, at: 1200), at: 1200)
        #expect(outcome.state(of: Self.orgA.value) == .unlimited)
    }

    @Test func positiveOrFlowingObservationTurnsUnlimitedBackToLimited() throws {
        for (percent, resetIn) in [(0.5, 18_000.0), (0, 17_000)] {
            let recorder = try recorder()
            observe(recorder, Self.fixedZero(45, at: 0), at: 0)
            #expect(observe(recorder, Self.fixedZero(47, at: 600), at: 600).state(of: Self.orgA.value) == .unlimited)
            let observed = Self.start + 1200
            let outcome = observe(recorder, Self.account(fiveHour: Self.window(percent, resetIn: resetIn,
                                                                               observedAt: observed),
                                                         sevenDay: Self.weekly(48, observedAt: observed)), at: 1200)
            #expect(outcome.state(of: Self.orgA.value) == .limited)
            let entry = try #require(try stored(recorder).orgs.first)
            #expect(entry.decidedAt == Int64(observed))
            #expect(entry.run == nil)
        }
    }

    // MARK: - 구간 재기준

    @Test func weeklyResetMovingPastToleranceStartsANewRun() throws {
        let recorder = try recorder()
        observe(recorder, Self.fixedZero(45, at: 0), at: 0)
        let moved = Self.weeklyReset + 121
        let outcome = observe(recorder, Self.fixedZero(47, at: 600, reset: moved), at: 600)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        let run = try #require(try stored(recorder).orgs.first?.run)
        #expect(run.startWeeklyUtilization == 0.47)
        #expect(run.weeklyResetAt == moved)
        #expect(observe(recorder, Self.fixedZero(49, at: 1200, reset: moved), at: 1200)
            .state(of: Self.orgA.value) == .unlimited)
    }

    @Test func weeklyResetInsideToleranceKeepsTheRun() throws {
        let recorder = try recorder()
        observe(recorder, Self.fixedZero(45, at: 0), at: 0)
        let outcome = observe(recorder, Self.fixedZero(47, at: 600, reset: Self.weeklyReset + 120), at: 600)
        #expect(outcome.state(of: Self.orgA.value) == .unlimited)
    }

    @Test func weeklyDecreaseStartsANewRun() throws {
        let recorder = try recorder()
        observe(recorder, Self.fixedZero(45, at: 0), at: 0)
        observe(recorder, Self.fixedZero(44, at: 600), at: 600)
        #expect(observe(recorder, Self.fixedZero(45.99, at: 1200), at: 1200).state(of: Self.orgA.value) == .unknown)
        #expect(observe(recorder, Self.fixedZero(46, at: 1800), at: 1800).state(of: Self.orgA.value) == .unlimited)
    }

    @Test func gapOverContinuityStartsANewRun() throws {
        let gapped = try recorder()
        observe(gapped, Self.fixedZero(45, at: 0), at: 0)
        let outcome = observe(gapped, Self.fixedZero(47, at: 1801), at: 1801)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        #expect(try stored(gapped).orgs.first?.run?.startedAt == Self.start + 1801)

        let joined = try recorder()
        observe(joined, Self.fixedZero(45, at: 0), at: 0)
        #expect(observe(joined, Self.fixedZero(47, at: 1800), at: 1800).state(of: Self.orgA.value) == .unlimited)
    }

    @Test func missingFiveHourWindowKeepsTheStateAndClearsTheRun() throws {
        let recorder = try recorder()
        observe(recorder, Self.fixedZero(45, at: 0), at: 0)
        observe(recorder, Self.fixedZero(47, at: 600), at: 600)
        let outcome = observe(recorder, Self.account(fiveHour: nil, sevenDay: Self.weekly(48, observedAt: Self.start + 1200)),
                              at: 1200)
        #expect(outcome.state(of: Self.orgA.value) == .unlimited)
        let entry = try #require(try stored(recorder).orgs.first)
        #expect(entry.run == nil)
        #expect(entry.decidedAt == Int64(Self.start + 600))
    }

    @Test func zeroWindowWithoutResetOrWeeklyClearsTheRun() throws {
        let noReset = try recorder()
        observe(noReset, Self.fixedZero(45, at: 0), at: 0)
        let observed = Self.start + 600
        observe(noReset, Self.account(fiveHour: Self.window(0, resetIn: nil, observedAt: observed),
                                      sevenDay: Self.weekly(47, observedAt: observed)), at: 600)
        let first = try #require(try stored(noReset).orgs.first)
        #expect(first.state == .unknown)
        #expect(first.run == nil)

        let noWeekly = try recorder()
        observe(noWeekly, Self.fixedZero(45, at: 0), at: 0)
        observe(noWeekly, Self.account(fiveHour: Self.window(0, resetIn: 18_000, observedAt: observed), sevenDay: nil),
                at: 600)
        let second = try #require(try stored(noWeekly).orgs.first)
        #expect(second.state == .unknown)
        #expect(second.run == nil)
    }

    // MARK: - 조직과 계정

    @Test func anOrgIsJudgedOnceByItsFirstAccount() throws {
        let recorder = try recorder()
        let observed = Self.start
        let busy = Self.account("busy", fiveHour: Self.window(20, resetIn: 9_000, observedAt: observed),
                                sevenDay: Self.weekly(45, observedAt: observed))
        let outcome = observe(recorder, Self.fixedZero(45, at: 0), busy,
                              Self.account("other", org: Self.orgB, fiveHour: Self.window(5, resetIn: 9_000,
                                                                                          observedAt: observed),
                                           sevenDay: Self.weekly(30, observedAt: observed)), at: 0)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        #expect(outcome.state(of: Self.orgB.value) == .limited)
        #expect(try stored(recorder).orgs.map(\.orgHash) == [Self.orgA.value, Self.orgB.value])
    }

    @Test func rowsWithoutWindowsOrOrgAreIgnoredAndNoFileIsCreated() throws {
        let recorder = try recorder()
        let observed = Self.start
        let outcome = observe(recorder, Self.account(fiveHour: nil, sevenDay: nil),
                              Self.account("orgless", org: nil, fiveHour: Self.window(5, resetIn: 9_000,
                                                                                      observedAt: observed),
                                           sevenDay: nil), at: 0)
        #expect(outcome.states.isEmpty)
        #expect(outcome.warnings.isEmpty)
        #expect(outcome.state(of: nil) == .unknown)
        #expect(!FileManager.default.fileExists(atPath: recorder.stateFile.path))
    }

    @Test func aWindowlessRowDoesNotTakeTheOrgsTurn() throws {
        let recorder = try recorder()
        let observed = Self.start
        let positive = Self.account("busy", fiveHour: Self.window(5, resetIn: 9_000, observedAt: observed),
                                    sevenDay: Self.weekly(45, observedAt: observed))
        let outcome = observe(recorder, Self.account("stale", fiveHour: nil, sevenDay: nil), positive, at: 0)
        #expect(outcome.state(of: Self.orgA.value) == .limited)
    }

    // MARK: - 기억 파일

    @Test func unreadableFileWarnsGivesUnknownAndIsPreservedAsCorrupt() throws {
        let recorder = try recorder()
        let garbage = Data("{\"schema\": \"cc-lane-five-hour-limit-state v1\", \"orgs\": [1]}\n".utf8)
        try garbage.write(to: recorder.stateFile)
        let observed = Self.start
        let outcome = observe(recorder, Self.account(fiveHour: Self.window(5, resetIn: 9_000, observedAt: observed),
                                                     sevenDay: Self.weekly(45, observedAt: observed)), at: 0)
        #expect(outcome.states.isEmpty)
        #expect(outcome.state(of: Self.orgA.value) == .unknown)
        #expect(outcome.warnings.count == 1)
        #expect(outcome.warnings.allSatisfy { !$0.contains(Self.orgA.value) })
        #expect(try Data(contentsOf: recorder.corruptFile) == garbage)
        #expect(try stored(recorder).orgs.map(\.state) == [.limited])
        #expect(observe(recorder, Self.fixedZero(45, at: 600), at: 600).state(of: Self.orgA.value) == .limited)
    }

    @Test func fileIsWrittenOwnerOnlyAndRoundTripsByteForByte() throws {
        let recorder = try recorder()
        observe(recorder, Self.fixedZero(45.5, at: 0.25), at: 0)
        let bytes = try Data(contentsOf: recorder.stateFile)
        let document = try #require(FiveHourLimitStateDocument(try CanonJSON.parse(bytes)))
        #expect(document.bytes == bytes)
        #expect(document.orgs.first?.run?.startedAt == Self.start + 0.25)
        let attributes = try FileManager.default.attributesOfItem(atPath: recorder.stateFile.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func unchangedMemoryIsNotRewritten() throws {
        let recorder = try recorder()
        let observed = Self.start
        let positive = Self.account(fiveHour: Self.window(5, resetIn: 9_000, observedAt: observed),
                                    sevenDay: Self.weekly(45, observedAt: observed))
        observe(recorder, positive, at: 0)
        let past = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: recorder.stateFile.path)
        observe(recorder, positive, at: 600)
        let attributes = try FileManager.default.attributesOfItem(atPath: recorder.stateFile.path)
        #expect(attributes[.modificationDate] as? Date == past)
    }

    @Test func documentWithUnknownKeysIsReadAndWrongTypesAreNot() throws {
        let good = """
            {"schema": "cc-lane-five-hour-limit-state v1", "extra": 1, "orgs": [{"org_hash": "abc", \
            "state": "unlimited", "decided_at": 1800000000, "run": null, "note": "x"}]}
            """
        let parsed = try #require(FiveHourLimitStateDocument(try CanonJSON.parse(Data(good.utf8))))
        #expect(parsed.orgs == [FiveHourLimitState.Entry(orgHash: "abc", state: .unlimited, decidedAt: 1_800_000_000,
                                                         run: nil)])
        for bad in [
            "{\"schema\": \"cc-lane-five-hour-limit-state v2\", \"orgs\": []}",
            "{\"schema\": \"cc-lane-five-hour-limit-state v1\", \"orgs\": [{\"org_hash\": \"abc\", \"state\": \"maybe\", "
                + "\"decided_at\": null, \"run\": null}]}",
            "{\"schema\": \"cc-lane-five-hour-limit-state v1\", \"orgs\": [{\"org_hash\": \"abc\", \"state\": \"limited\", "
                + "\"decided_at\": 1.5, \"run\": null}]}",
            "{\"schema\": \"cc-lane-five-hour-limit-state v1\", \"orgs\": [{\"org_hash\": \"abc\", \"state\": \"limited\", "
                + "\"decided_at\": null, \"run\": {\"started_at\": 1}}]}",
        ] {
            #expect(FiveHourLimitStateDocument(try CanonJSON.parse(Data(bad.utf8))) == nil)
        }
    }
}
