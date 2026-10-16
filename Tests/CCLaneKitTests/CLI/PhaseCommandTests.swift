import Darwin
import Foundation
import Testing
@testable import CCLaneKit

/// `cc-lane phase` 동사. 코어를 직접 부르고, 기록은 임시 홈의 상태 디렉터리 아래에 있다.
///
/// 시간대는 고정 시간대(서울, 일광 절약 없음)를 주입한다. 지금은 2026-10-17 01:36:42(서울)이다.
@Suite(.offPool) struct PhaseCommandTests {
    private let trash = FixtureTrash()
    private static let now: Int64 = 1_792_168_602
    private static let seoul = TimeZone(identifier: "Asia/Seoul")!

    private func setUp(lockBudget: Duration = .seconds(5)) throws -> (PhaseStore, PhaseCommandCore) {
        let fixture = try UsageFixture(trash: trash)
        let store = PhaseStore(file: PhaseStore(environment: fixture.environment).file, lockBudget: lockBudget)
        return (store, PhaseCommandCore(store: store, timeZone: Self.seoul, now: Self.now))
    }

    private func recordLine(_ store: PhaseStore) -> String { "기록: \(store.file.path)" }

    private func usage(_ message: String) -> PhaseCommandReport {
        PhaseCommandReport(exit: 2, out: [], err: ["cc-lane: \(message)", PhaseCommandCore.usage])
    }

    private func status(_ core: PhaseCommandCore) -> [String] { core.run(["status"]).out }

    // MARK: - burst

    @Test func burstForDurations() throws {
        let cases: [(String, Int64, String)] = [
            ("8h", 1_792_197_402, "2026-10-17 09:36"),
            ("90m", 1_792_174_002, "2026-10-17 03:06"),
            ("8h30m", 1_792_199_202, "2026-10-17 10:06"),
            ("24h", 1_792_255_002, "2026-10-18 01:36"),
        ]
        for (text, until, shown) in cases {
            let (store, core) = try setUp()
            #expect(core.run(["burst", "--for", text])
                    == PhaseCommandReport(exit: 0, out: ["몰아 쓰기: 마감 \(shown) (\(until))", recordLine(store)],
                                          err: []), "\(text)")
            #expect(OperatingPhaseVerdict.judge(store.read(), now: Self.now).untilEpoch == until, "\(text)")
        }
    }

    @Test func burstUntilDeadlines() throws {
        let cases: [(String, Int64)] = [
            ("13:00", 1_792_209_600),
            ("2026-10-17T04:00:00Z", 1_792_209_600),
            ("2026-10-17T13:00:00+09:00", 1_792_209_600),
            ("2026-10-17T04:00:00.500Z", 1_792_209_600),
            // 같은 분의 HH:MM 은 지금보다 뒤가 아니라 다음 날이다.
            ("01:36", 1_792_254_960),
            ("01:37", 1_792_168_620),
        ]
        for (text, until) in cases {
            let (store, core) = try setUp()
            let report = core.run(["burst", "--until", text])
            #expect(report.exit == 0, "\(text)")
            #expect(report.out.first == "몰아 쓰기: 마감 \(core.epochText(until))", "\(text)")
            #expect(store.read() == .valid(OperatingPhaseRecord(phase: "burst", setAtEpoch: Self.now,
                                                                untilEpoch: until, burstLengthSeconds: 28_800)),
                    "\(text)")
        }
    }

    /// 몰아 쓰기 중에 다시 burst 하면 마감만 갈아 끼우고 몰아 쓰기 시간은 그대로다.
    @Test func reburstReplacesTheDeadlineAndKeepsTheLength() throws {
        let (store, core) = try setUp()
        #expect(core.run(["length", "6h"]).exit == 0)
        #expect(core.run(["burst", "--for", "1h"]).exit == 0)
        #expect(core.run(["burst", "--until", "20:00"]).exit == 0)
        #expect(store.read() == .valid(OperatingPhaseRecord(phase: "burst", setAtEpoch: Self.now,
                                                            untilEpoch: 1_792_234_800, burstLengthSeconds: 21_600)))
    }

    // MARK: - rest·length

    @Test func restEndsABurst() throws {
        let (store, core) = try setUp()
        #expect(core.run(["burst", "--for", "8h"]).exit == 0)
        #expect(core.run(["rest"]) == PhaseCommandReport(exit: 0, out: ["쉼", recordLine(store)], err: []))
        #expect(OperatingPhaseVerdict.judge(store.read(), now: Self.now).phase == .rest)
        #expect(OperatingPhaseVerdict.judge(store.read(), now: Self.now).source == .declared)
    }

    @Test func lengthSetsAndResetsWithoutChangingThePhase() throws {
        let (store, core) = try setUp()
        #expect(core.run(["burst", "--for", "8h"]).exit == 0)
        #expect(core.run(["length", "6h"])
                == PhaseCommandReport(exit: 0, out: ["몰아 쓰기 시간: 21600초 (6h)", recordLine(store)], err: []))
        #expect(OperatingPhaseVerdict.judge(store.read(), now: Self.now).phase == .burst)
        #expect(core.run(["length", "1h30m"]).out.first == "몰아 쓰기 시간: 5400초 (1h30m)")
        #expect(core.run(["length", "default"]).out.first == "몰아 쓰기 시간: 28800초 (8h)")
        #expect(status(core).last == "몰아 쓰기 시간 출처: declared")
    }

    /// 기록이 없을 때 length 는 쉼 기록을 새로 만든다.
    @Test func lengthOnAMissingRecordCreatesARestRecord() throws {
        let (store, core) = try setUp()
        #expect(core.run(["length", "1m"]).exit == 0)
        #expect(status(core) == [recordLine(store), "단계: rest", "단계 출처: declared", "기한: -",
                                 "몰아 쓰기 시간: 60초 (1m)", "몰아 쓰기 시간 출처: declared"])
    }

    // MARK: - status

    @Test func statusShowsEachSource() throws {
        let (store, core) = try setUp()
        #expect(core.run(["status"]) == PhaseCommandReport(exit: 0, out: [
            recordLine(store), "단계: rest", "단계 출처: absent", "기한: -",
            "몰아 쓰기 시간: 28800초 (8h)", "몰아 쓰기 시간 출처: default",
        ], err: []))

        #expect(core.run(["burst", "--for", "8h"]).exit == 0)
        #expect(status(core) == [recordLine(store), "단계: burst", "단계 출처: declared",
                                 "기한: 2026-10-17 09:36 (1792197402)",
                                 "몰아 쓰기 시간: 28800초 (8h)", "몰아 쓰기 시간 출처: declared"])

        let later = PhaseCommandCore(store: store, timeZone: Self.seoul, now: 1_792_197_402)
        #expect(Array(status(later)[1...3]) == ["단계: rest", "단계 출처: expired", "기한: -"])
    }

    /// 손상은 라우터와 같은 쉼/`corrupt` 로 보이고, 그 위의 쓰기는 경고를 내고 성공한다.
    @Test func corruptRecordShowsAsRestAndIsOverwritten() throws {
        let (store, core) = try setUp()
        try FileManager.default.createDirectory(at: store.file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("{\"schema\":".utf8).write(to: store.file)
        #expect(core.run(["status"]).exit == 0)
        #expect(Array(status(core)[1...2]) == ["단계: rest", "단계 출처: corrupt"])

        let report = core.run(["burst", "--for", "8h"])
        #expect(report.exit == 0)
        #expect(report.err == ["cc-lane: 경고: 읽을 수 없는 기존 기록을 덮어쓴다 \(store.file.path)"])
        #expect(Array(status(core)[1...2]) == ["단계: burst", "단계 출처: declared"])
    }

    // MARK: - 거부

    @Test func statusRefusesAnUnreadableRecord() throws {
        let (store, core) = try setUp()
        #expect(core.run(["rest"]).exit == 0)
        #expect(chmod(store.file.path, 0o000) == 0)
        #expect(core.run(["status"])
                == PhaseCommandReport(exit: 1, out: [], err: ["cc-lane: 거부: record-unreadable \(store.file.path)"]))
    }

    @Test func writeRefusesWhileTheLockIsHeld() async throws {
        let (store, core) = try setUp(lockBudget: .milliseconds(200))
        #expect(core.run(["rest"]).exit == 0)
        let before = try Data(contentsOf: store.file)

        let script = try FlockHelper.materialize(trash: trash)
        let holder = try await FlockHelper.startHolder(scriptURL: script, lockPath: store.lockFile.path, seconds: 30)
        let report = await OffPool.runNonThrowing { core.run(["burst", "--for", "8h"]) }
        kill(holder.processIdentifier, SIGKILL)
        await holder.reap()

        #expect(report == PhaseCommandReport(exit: 1, out: [],
                                             err: ["cc-lane: 거부: lock-timeout \(store.lockFile.path)"]))
        #expect(try Data(contentsOf: store.file) == before)
    }

    /// 상태 디렉터리에 쓸 수 없으면 원자적 교체가 실패하고 기존 기록은 그대로다.
    @Test func writeRefusesWhenTheDirectoryIsReadOnly() throws {
        let (store, core) = try setUp()
        #expect(core.run(["rest"]).exit == 0)
        let before = try Data(contentsOf: store.file)
        let directory = store.file.deletingLastPathComponent().path
        #expect(chmod(directory, 0o500) == 0)
        defer { chmod(directory, 0o700) }

        #expect(core.run(["burst", "--for", "8h"])
                == PhaseCommandReport(exit: 1, out: [], err: ["cc-lane: 거부: write-failed \(store.file.path)"]))
        #expect(try Data(contentsOf: store.file) == before)
    }

    // MARK: - 사용법 오류

    @Test func usageErrorsWriteNothing() throws {
        let cases: [([String], String?)] = [
            ([], nil),
            (["nap"], "모르는 하위 명령: phase nap"),
            (["burst"], "burst 는 --for 나 --until 이 필요하다"),
            (["burst", "--for", "8h", "--until", "13:00"], "--for 와 --until 은 함께 쓸 수 없다"),
            (["burst", "--for"], "--for 에 값이 없다"),
            (["burst", "--for", "8x"], "기간은 8h·90m·8h30m 꼴이어야 한다: 8x"),
            (["burst", "--for", "30m8h"], "기간은 8h·90m·8h30m 꼴이어야 한다: 30m8h"),
            (["burst", "--for", "0h"], "기간은 8h·90m·8h30m 꼴이어야 한다: 0h"),
            (["burst", "--for", "h"], "기간은 8h·90m·8h30m 꼴이어야 한다: h"),
            (["burst", "--for", "24h1m"], "마감은 지금부터 86400초 안이어야 한다: 24h1m"),
            (["burst", "--until", "2026-10-17"], "--until 은 시간대가 붙은 ISO8601 시각이나 HH:MM 이어야 한다: 2026-10-17"),
            (["burst", "--until", "2026-10-17T13:00:00"],
             "--until 은 시간대가 붙은 ISO8601 시각이나 HH:MM 이어야 한다: 2026-10-17T13:00:00"),
            (["burst", "--until", "25:00"], "--until 은 시간대가 붙은 ISO8601 시각이나 HH:MM 이어야 한다: 25:00"),
            (["burst", "--until", "2026-10-16T16:36:42Z"], "마감이 미래가 아니다: 2026-10-17 01:36 (1792168602)"),
            (["burst", "--until", "2026-10-17T17:00:00Z"],
             "마감은 지금부터 86400초 안이어야 한다: 2026-10-18 02:00 (1792256400)"),
            (["rest", "--force"], "모르는 선택 인자: --force"),
            (["length"], "위치 인자는 1개다"),
            (["length", "25h"], "몰아 쓰기 시간은 60–86400초여야 한다: 25h"),
            (["status", "now"], "위치 인자는 0개다"),
        ]
        for (arguments, message) in cases {
            let (store, core) = try setUp()
            let expected = message.map(usage)
                ?? PhaseCommandReport(exit: 2, out: [], err: [PhaseCommandCore.usage])
            #expect(core.run(arguments) == expected, "\(arguments)")
            #expect(store.read() == .absent, "\(arguments)")
        }
    }

    @Test func helpPrintsUsage() throws {
        let (_, core) = try setUp()
        #expect(core.run(["help"]) == PhaseCommandReport(exit: 0, out: [PhaseCommandCore.usage], err: []))
    }
}
