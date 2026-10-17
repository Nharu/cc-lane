import Darwin
import Foundation
import Testing
@testable import CCLaneKit

/// 운용 단계 기록의 판독·판정·원자적 쓰기. 기록은 임시 홈의 상태 디렉터리 아래에 있다.
@Suite(.offPool) struct PhaseStoreTests {
    private let trash = FixtureTrash()
    private static let now: Int64 = 1_792_168_602

    private func setUp() throws -> (UsageFixture, PhaseStore) {
        let fixture = try UsageFixture(trash: trash)
        return (fixture, PhaseStore(environment: fixture.environment))
    }

    /// 기록 자리에 원시 바이트를 둔다.
    private func place(_ text: String, in store: PhaseStore) throws {
        try FileManager.default.createDirectory(at: store.file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: store.file)
    }

    private func record(phase: String = "burst", setAt: String = "1792160000", until: String = "null",
                        length: String = "28800", extra: String = "") -> String {
        "{\"schema\":\"cc-lane-phase v1\",\"phase\":\"\(phase)\",\"set_at_epoch\":\(setAt),"
            + "\"until_epoch\":\(until),\"burst_length_s\":\(length)\(extra)}\n"
    }

    private func verdict(_ store: PhaseStore, now: Int64 = PhaseStoreTests.now) -> OperatingPhaseVerdict {
        OperatingPhaseVerdict.judge(store.read(), now: now)
    }

    // MARK: - 경로

    @Test func recordLivesBesideTheUsageFile() throws {
        let (fixture, store) = try setUp()
        #expect(store.file == fixture.environment.usageDirectory.appendingPathComponent("phase.json"))
        #expect(store.file.deletingLastPathComponent() == fixture.environment.usageFile.deletingLastPathComponent())
        #expect(store.lockFile.path == fixture.environment.usageDirectory.path + "/.phase.json.lock")
    }

    // MARK: - 쓰기·읽기 왕복

    @Test func restBurstAndLengthRoundTrip() throws {
        let (_, store) = try setUp()
        #expect(store.read() == .absent)

        try store.declareRest(now: Self.now)
        #expect(store.read() == .valid(OperatingPhaseRecord(phase: "rest", setAtEpoch: Self.now, untilEpoch: nil,
                                                            burstLengthSeconds: 28_800)))

        try store.setBurstLength(21_600, now: Self.now + 1)
        try store.declareBurst(until: Self.now + 3600, now: Self.now + 2)
        #expect(store.read() == .valid(OperatingPhaseRecord(phase: "burst", setAtEpoch: Self.now + 2,
                                                            untilEpoch: Self.now + 3600,
                                                            burstLengthSeconds: 21_600)))
        #expect(verdict(store) == OperatingPhaseVerdict(phase: .burst, source: .declared, untilEpoch: Self.now + 3600,
                                                        burstLengthSeconds: 21_600, burstLengthSource: .declared))

        // 쉼으로 돌아가도 몰아 쓰기 시간은 남는다.
        try store.declareRest(now: Self.now + 3)
        #expect(verdict(store) == OperatingPhaseVerdict(phase: .rest, source: .declared, untilEpoch: nil,
                                                        burstLengthSeconds: 21_600, burstLengthSource: .declared))
        #expect(String(decoding: try Data(contentsOf: store.file), as: UTF8.self)
                == record(phase: "rest", setAt: "\(Self.now + 3)", length: "21600"))
    }

    /// 길이만 바꾸면 단계·마감·선언 시각의 원시값은 그대로다.
    @Test func lengthKeepsTheOtherRawValues() throws {
        let (_, store) = try setUp()
        try place(record(phase: "burst", setAt: "1792160000", until: "1792172202", length: "28800"), in: store)
        let result = try store.setBurstLength(5400, now: Self.now)
        #expect(!result.overwroteUnreadable)
        #expect(store.read() == .valid(OperatingPhaseRecord(phase: "burst", setAtEpoch: 1_792_160_000,
                                                            untilEpoch: 1_792_172_202, burstLengthSeconds: 5400)))
    }

    @Test func recordFileIsOwnerReadWriteOnly() throws {
        let (_, store) = try setUp()
        try store.declareBurst(until: Self.now + 60, now: Self.now)
        var info = stat()
        #expect(stat(store.file.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
    }

    // MARK: - 잠금

    /// 다른 프로세스가 락을 쥔 동안 쓰기는 기록을 건드리지 않고 시간 초과로 끝나고, 락이 풀리면 쓴다.
    @Test func writeWaitsForTheRecordLock() async throws {
        let (_, base) = try setUp()
        let store = PhaseStore(file: base.file, lockBudget: .milliseconds(200))
        try store.declareRest(now: Self.now)
        let before = try Data(contentsOf: store.file)

        let script = try FlockHelper.materialize(trash: trash)
        let holder = try await FlockHelper.startHolder(scriptURL: script, lockPath: store.lockFile.path, seconds: 30)
        let blocked = try await OffPool.run { () throws -> PhaseStoreError? in
            do throws(PhaseStoreError) {
                try store.declareBurst(until: Self.now + 60, now: Self.now)
                return nil
            } catch {
                return error
            }
        }
        #expect(blocked == .lockTimedOut(path: store.lockFile.path))
        #expect(try Data(contentsOf: store.file) == before)

        kill(holder.processIdentifier, SIGKILL)
        await holder.reap()
        let written = try await OffPool.run { try store.declareBurst(until: Self.now + 60, now: Self.now) }
        #expect(written.record.phase == "burst")
        #expect(verdict(store).phase == .burst)
    }

    // MARK: - 읽을 수 없는 기존 파일

    @Test func unreadableExistingFilesAreOverwrittenWithAMark() throws {
        for existing in ["{", record(phase: "burst", setAt: "\"x\"", until: "1792172202")] {
            let (_, store) = try setUp()
            try place(existing, in: store)
            #expect(store.read() == .corrupt)
            let result = try store.declareBurst(until: Self.now + 60, now: Self.now)
            #expect(result.overwroteUnreadable)
            #expect(result.record.burstLengthSeconds == 28_800)
            #expect(verdict(store).source == .declared)
        }
    }

    /// 판독 범주 (a): 일반 파일인데 바이트를 읽지 못한다. `length` 는 쉼 기록을 새로 만든다.
    @Test func permissionDeniedFileIsUnreadableAndOverwritten() throws {
        let (_, store) = try setUp()
        try place(record(phase: "burst", until: "1792172202"), in: store)
        #expect(chmod(store.file.path, 0o000) == 0)
        #expect(store.read() == .unreadable)
        #expect(verdict(store).source == .corrupt)

        let result = try store.setBurstLength(7200, now: Self.now)
        #expect(result.overwroteUnreadable)
        #expect(store.read() == .valid(OperatingPhaseRecord(phase: "rest", setAtEpoch: Self.now, untilEpoch: nil,
                                                            burstLengthSeconds: 7200)))
    }

    @Test func symlinkAndDirectoryAreCorruptAndNotFollowed() throws {
        let (fixture, store) = try setUp()
        let target = fixture.environment.usageDirectory.appendingPathComponent("elsewhere.json")
        try place(record(phase: "burst", until: "1792172202"), in: PhaseStore(file: target))
        try FileManager.default.createSymbolicLink(at: store.file, withDestinationURL: target)
        #expect(store.read() == .corrupt)
        #expect(verdict(store) == OperatingPhaseVerdict(phase: .rest, source: .corrupt, untilEpoch: nil,
                                                        burstLengthSeconds: 28_800, burstLengthSource: .default))

        try FileManager.default.removeItem(at: store.file)
        try FileManager.default.createDirectory(at: store.file, withIntermediateDirectories: false)
        #expect(store.read() == .corrupt)
        #expect(verdict(store).source == .corrupt)
    }

    // MARK: - 만료

    /// 마감이 지난 몰아 쓰기를 읽어도 파일은 그대로다.
    @Test func readingAnExpiredBurstDoesNotRewrite() throws {
        let (_, store) = try setUp()
        try store.declareBurst(until: Self.now + 60, now: Self.now)
        let before = try Data(contentsOf: store.file)
        #expect(verdict(store, now: Self.now + 61).source == .expired)
        #expect(verdict(store, now: Self.now + 61).phase == .rest)
        #expect(try Data(contentsOf: store.file) == before)
    }

    // MARK: - 판정의 일곱 단계

    @Test func verdictStepsInOrder() throws {
        let cases: [(String?, OperatingPhase, OperatingPhaseSource)] = [
            (nil, .rest, .absent),
            (record(phase: "burst", until: "1792172202").replacingOccurrences(of: "v1", with: "v2"), .rest, .corrupt),
            ("{\"schema\":\"cc-lane-phase v1\",\"phase\":\"rest\",\"until_epoch\":null,\"burst_length_s\":60}",
             .rest, .corrupt),
            ("not json", .rest, .corrupt),
            (record(phase: "burst", until: "\(Self.now + 86_701)"), .rest, .corrupt),
            (record(phase: "burst", until: "null"), .rest, .corrupt),
            (record(phase: "burst", until: "\(Self.now + 86_700)"), .burst, .declared),
            (record(phase: "burst", until: "\(Self.now + 1)"), .burst, .declared),
            (record(phase: "burst", until: "\(Self.now)"), .rest, .expired),
            (record(phase: "rest"), .rest, .declared),
            (record(phase: "idle"), .rest, .corrupt),
        ]
        for (text, phase, source) in cases {
            let (_, store) = try setUp()
            if let text { try place(text, in: store) }
            let judged = verdict(store)
            #expect(judged.phase == phase, "\(text ?? "부재")")
            #expect(judged.source == source, "\(text ?? "부재")")
            #expect(judged.untilEpoch == (phase == .burst ? judged.untilEpoch : nil))
        }
    }

    /// 범위 밖 몰아 쓰기 시간은 기본값으로 읽고, 단계는 나머지 필드로 판정한다.
    @Test func outOfRangeLengthFallsBackWithoutChangingThePhase() throws {
        for length in ["59", "86401", "0", "-60"] {
            let (_, store) = try setUp()
            try place(record(phase: "burst", until: "1792172202", length: length), in: store)
            #expect(verdict(store) == OperatingPhaseVerdict(phase: .burst, source: .declared,
                                                            untilEpoch: 1_792_172_202, burstLengthSeconds: 28_800,
                                                            burstLengthSource: .default), "\(length)")
        }
        for length in ["60", "86400"] {
            let (_, store) = try setUp()
            try place(record(phase: "rest", length: length), in: store)
            #expect(verdict(store).burstLengthSource == .declared, "\(length)")
        }
    }

    /// 유효 조건의 경계.
    @Test func validityBoundaries() throws {
        let cases: [(String, OperatingPhaseRead)] = [
            // 키 빠짐.
            ("{\"schema\":\"cc-lane-phase v1\",\"phase\":\"rest\",\"set_at_epoch\":1,\"until_epoch\":null}", .corrupt),
            // 정수가 아닌 선언 시각.
            (record(phase: "rest", setAt: "1.5"), .corrupt),
            (record(phase: "rest", setAt: "\"1\""), .corrupt),
            // 알 수 없는 추가 키는 손상이 아니다.
            (record(phase: "rest", extra: ",\"note\":\"x\""),
             .valid(OperatingPhaseRecord(phase: "rest", setAtEpoch: 1_792_160_000, untilEpoch: nil,
                                         burstLengthSeconds: 28_800))),
            // 쉼인데 마감이 정수여도 유효하다.
            (record(phase: "rest", until: "1792172202"),
             .valid(OperatingPhaseRecord(phase: "rest", setAtEpoch: 1_792_160_000, untilEpoch: 1_792_172_202,
                                         burstLengthSeconds: 28_800))),
            // 문자열 아닌 단계, 정수도 null 도 아닌 마감, 정수 아닌 몰아 쓰기 시간.
            ("{\"schema\":\"cc-lane-phase v1\",\"phase\":true,\"set_at_epoch\":1,\"until_epoch\":null,\"burst_length_s\":60}",
             .corrupt),
            (record(phase: "rest", until: "\"soon\""), .corrupt),
            (record(phase: "rest", length: "28800.5"), .corrupt),
            ("[]", .corrupt),
        ]
        for (text, expected) in cases {
            let (_, store) = try setUp()
            try place(text, in: store)
            #expect(store.read() == expected, "\(text)")
        }
        let (_, store) = try setUp()
        try place(record(phase: "rest", until: "1792172202"), in: store)
        #expect(verdict(store).source == .declared)
    }
}
