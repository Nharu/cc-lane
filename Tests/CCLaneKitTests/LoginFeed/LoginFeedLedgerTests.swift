import Darwin
import Foundation
import Testing
@testable import CCLaneKit

// 판정 carry 원장. 형식·손상 보고·적재 보정·앞쓰기 표지·왕복·쓰기 실패·축자 config_dir 을 잰다.

@Suite struct LoginFeedLedgerTests {
    private let trash = FixtureTrash()
    private typealias F = LoginFixtures
    private typealias B = LoginFeedLedgerBytes

    private static let t0 = Date(timeIntervalSince1970: 1_900_000_000)
    private static var t0Ms: Int64 { loginMilliseconds(t0) }

    // MARK: - L1 형식

    @Test func writesOwnerOnlySortedIntegerMilliseconds() throws {
        let directory = try LoginFeedFixture.scratchDirectory(trash)
        let file = LoginFeedLedger.file(in: directory)
        let data = try B.data([B.entry("a", token: .ok, observedAt: Self.t0Ms, lastRemote: Self.t0Ms - 1)],
                              startedAt: Self.t0Ms - 5, finishedAt: Self.t0Ms - 2)
        try LoginFeedLedger.durableWrite(data, file)

        var info = stat()
        #expect(stat(file.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)

        let text = String(decoding: try #require(try StoreIO.readData(at: file)), as: UTF8.self)
        #expect(text.hasPrefix("{\"entries\":"))
        let entries = try #require(text.range(of: "\"entries\""))
        let batch = try #require(text.range(of: "\"remote_batch\""))
        let schema = try #require(text.range(of: "\"schema\":1"))
        #expect(entries.lowerBound < batch.lowerBound && batch.lowerBound < schema.lowerBound)
        #expect(text.contains("\"observed_at\":\(Self.t0Ms)"))
        #expect(text.contains("\"started_at\":\(Self.t0Ms - 5)"))
        #expect(text.contains("\"last_remote_attempt_at\":\(Self.t0Ms - 1)"))
        #expect(!text.contains("."), "시각은 정수 밀리초다")
    }

    // MARK: - L2 손상

    @Test func eachCorruptionIsOneClosedTokenAndAnEmptyLedger() throws {
        let cases: [(String, Data, LoginFeedLedger.Unreadable)] = [
            ("json", Data("{\"schema\":1,".utf8), .json),
            ("not-object", Data("[1,2]".utf8), .schema),
            ("schema-missing", Data("{\"entries\":{}}".utf8), .schema),
            ("schema-type", Data("{\"schema\":\"1\"}".utf8), .schema),
            ("body", Data("{\"schema\":1,\"entries\":{\"a\":{\"carry\":7}},\"remote_batch\":{}}".utf8), .schema),
            ("version", Data("{\"schema\":2,\"entries\":{},\"remote_batch\":{}}".utf8), .version),
        ]
        for (label, bytes, reason) in cases {
            let load = LoginFeedLedger.decode(bytes, loadedAt: Self.t0)
            #expect(load.tokens == [reason.token], "\(label)")
            #expect(load.contents == LoginFeedLedgerContents(), "\(label)")
        }

        // io: 원장 자리에 디렉터리.
        let directory = try LoginFeedFixture.scratchDirectory(trash)
        try FileManager.default.createDirectory(at: LoginFeedLedger.file(in: directory), withIntermediateDirectories: true)
        let io = LoginFeedLedger.load(from: LoginFeedLedger.file(in: directory), loadedAt: Self.t0)
        #expect(io.tokens == ["ledger=unreadable reason=io"])
        #expect(io.contents == LoginFeedLedgerContents())

        // 없는 원장은 보고하지 않는다.
        let absent = LoginFeedLedger.load(from: directory.appendingPathComponent("absent.json"), loadedAt: Self.t0)
        #expect(absent.tokens.isEmpty)
        #expect(absent.contents == LoginFeedLedgerContents())

        // 토큰은 닫힌 네 철자뿐이다.
        #expect(LoginFeedLedger.Unreadable.allTokens == [
            "ledger=unreadable reason=io", "ledger=unreadable reason=json",
            "ledger=unreadable reason=schema", "ledger=unreadable reason=version",
        ])
    }

    // MARK: - L3 원장 없음

    @Test func withoutALedgerTheFirstRemoteWaitsSpacingPlusDeadline() async throws {
        let harness = try LoginFeedHarness(trash: trash, names: ["a"])
        await harness.start()
        await harness.drain()
        for _ in 0..<11 {
            await harness.tick()
            await harness.drain()
        }
        await harness.tick(59)
        await harness.drain()
        #expect(harness.judge.batches.allSatisfy { $0.allSatisfy { $0.depth == .presence } })
        await harness.tick(1)
        await harness.drain()
        let last = try #require(harness.judge.batches.last)
        #expect(last.map(\.depth) == [.remote])
    }

    // MARK: - L4 미래 표지

    @Test func futureMarkersAreClampedToTheLoadTime() throws {
        let data = try B.data([], startedAt: Self.t0Ms + 3_600_000, finishedAt: Self.t0Ms + 7_200_000)
        let load = LoginFeedLedger.decode(data, loadedAt: Self.t0)
        #expect(load.contents.remoteBatch == LoginFeedRemoteBatch(startedAt: Self.t0Ms, finishedAt: Self.t0Ms))
        // 과거 표지는 그대로다.
        let past = LoginFeedLedger.decode(try B.data([], startedAt: Self.t0Ms - 10, finishedAt: nil), loadedAt: Self.t0)
        #expect(past.contents.remoteBatch == LoginFeedRemoteBatch(startedAt: Self.t0Ms - 10, finishedAt: nil))
    }

    // MARK: - L5 앞쓰기 표지

    /// 원격 기한이 이미 지난 원장으로 기동한 수명의 첫 배치 깊이.
    private func firstBatchDepth(failing: Bool = false, delay: Double = 0) async throws -> [LoginProbeDepth] {
        let clocks = LoginFeedTestClocks(wall: LoginTestClock(Self.t0))
        let ledger = try B.data([], startedAt: Self.t0Ms - 3_600_000, finishedAt: Self.t0Ms - 3_000_000)
        let harness = try LoginFeedHarness(trash: trash, names: ["a", "b"], clocks: clocks, ledger: ledger)
        harness.sink.setFailing(failing)
        harness.sink.setDelay(delay)
        await harness.begin()
        return try #require(harness.judge.batches.first).map(\.depth)
    }

    @Test func markerWriteFailureOrSlownessFallsBackToPresence() async throws {
        #expect(try await firstBatchDepth() == [.remote, .remote])
        #expect(try await firstBatchDepth(failing: true) == [.presence, .presence])
        #expect(try await firstBatchDepth(delay: 5) == [.remote, .remote])
        #expect(try await firstBatchDepth(delay: 5.001) == [.presence, .presence])
    }

    // MARK: - L6 비밀이 원장에 없다

    @Test func ledgerBytesCarryNoSecretSlotOrBasis() async throws {
        let clocks = LoginFeedTestClocks(wall: LoginTestClock(Self.t0))
        let ledger = try B.data([], startedAt: nil, finishedAt: Self.t0Ms - 3_600_000)
        let harness = try LoginFeedHarness(trash: trash, names: ["a", "b"], clocks: clocks, ledger: ledger)
        await harness.begin()
        #expect(harness.judge.batches.first?.first?.depth == .remote)
        let text = String(decoding: try #require(try StoreIO.readData(at: harness.ledgerFile)), as: UTF8.self)
        let canaries = (0..<2).flatMap { [F.accessCanary($0), F.refreshCanary($0)] } + ["LHCANARYORG0000"]
        #expect(!loginContainsCanary(text, canaries))
        #expect(!text.contains(F.service("a")) && !text.contains(F.service("b")))
        for basis in ["remoteConfirmed", "remote_confirmed", "verdict", "slot", "basis"] {
            #expect(!text.contains(basis), "\(basis)")
        }
        #expect(harness.lastTokens() == ["a": .ok, "b": .ok])
    }

    // MARK: - L7 왕복

    @Test func bytesToRecordToCarryRoundTrips() async throws {
        let clocks = LoginFeedTestClocks(wall: LoginTestClock(Self.t0))
        let rig = LoginFeedFixture.rig(["a", "b"], clock: clocks.wall,
                                       answers: [.throttled(retryAfterSeconds: 900)])
        let judgments = await rig.judge.judge([loginRequest("a"), loginRequest("b", depth: .presence)])
        let contents = LoginFeedLedgerContents(
            entries: Dictionary(uniqueKeysWithValues: judgments.map {
                ($0.subject.id, LoginFeedEntry(record: $0.record, configDir: $0.subject.configDir,
                                               observedAt: loginMilliseconds($0.observedAt)))
            }),
            remoteBatch: LoginFeedRemoteBatch(startedAt: Self.t0Ms - 2, finishedAt: Self.t0Ms - 1))
        let bytes = try LoginFeedLedger.encode(contents)
        let load = LoginFeedLedger.decode(bytes, loadedAt: clocks.wall.now())
        #expect(load.tokens.isEmpty)
        #expect(load.contents == contents)
        #expect(try LoginFeedLedger.encode(load.contents) == bytes)
        for judgment in judgments {
            let entry = try #require(load.contents.entries[judgment.subject.id])
            let restored = LoginCarry.restored(entry.record, now: clocks.wall.now(), policy: LoginFeedFixture.policy)
            // 판정기가 낸 시각은 밀리초 정밀도다.
            #expect(restored == judgment.carry, "\(judgment.subject.id)")
        }
        #expect(judgments.first?.carry.remoteHeldUntil != nil)
    }

    /// 실패 종류와 시각은 정해진 키로 왕복하고, 키가 없거나 모르는 철자여도 항목은 남는다.
    @Test func failureKindKeysRoundTripAndTolerateOldLedgers() throws {
        let until = Self.t0Ms + 1_800_000
        let denied = CredentialReadFailureKind.untrustedAccess.rawValue
        let data = try B.data([B.entry("a", token: .ok, observedAt: Self.t0Ms, suspensionUntil: until,
                                       failureKind: denied, failureAt: Self.t0Ms - 7)])
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"read_failure_kind\":\"untrusted-access\""))
        #expect(text.contains("\"read_failure_at\":\(Self.t0Ms - 7)"))
        #expect(text.contains("\"schema\":1"))
        let load = LoginFeedLedger.decode(data, loadedAt: Self.t0)
        #expect(try LoginFeedLedger.encode(load.contents) == data)
        #expect(load.contents.entries["a"]?.record.validSuspension(now: Self.t0)?.kind == .untrustedAccess)

        for old in [nil, "someday"] {
            let bytes = try B.data([B.entry("a", token: .revoked, observedAt: Self.t0Ms, suspensionUntil: until,
                                            failureKind: old)])
            let loaded = LoginFeedLedger.decode(bytes, loadedAt: Self.t0)
            #expect(loaded.tokens.isEmpty, "\(old ?? "nil")")
            let record = try #require(loaded.contents.entries["a"]?.record)
            #expect(record.token == LoginToken.revoked.rawValue && record.readSuspensionUntil == until)
            #expect(record.validSuspension(now: Self.t0) == nil, "\(old ?? "nil")")
        }
    }

    /// 인벤토리를 떠난 계정의 항목은 보류나 거부로 만든 억제가 끝나지 않은 동안만 남는다.
    @Test func pruningKeepsOnlyValidSuspensions() throws {
        let until = Self.t0Ms + 1_800_000
        let denied = CredentialReadFailureKind.interactionNotAllowed.rawValue
        let data = try B.data([
            B.entry("listed", token: .ok, observedAt: Self.t0Ms),
            B.entry("denied", token: .ok, observedAt: Self.t0Ms, suspensionUntil: until, failureKind: denied),
            B.entry("ended", token: .ok, observedAt: Self.t0Ms, suspensionUntil: Self.t0Ms, failureKind: denied),
            B.entry("kindless", token: .ok, observedAt: Self.t0Ms, suspensionUntil: until),
            B.entry("unknown", token: .ok, observedAt: Self.t0Ms, suspensionUntil: until, failureKind: "someday"),
            B.entry("transient", token: .ok, observedAt: Self.t0Ms, suspensionUntil: until,
                    failureKind: CredentialReadFailureKind.timedOut.rawValue),
            B.entry("held", token: .ok, observedAt: Self.t0Ms, heldUntil: until),
        ])
        let kept = LoginFeedLedger.pruned(LoginFeedLedger.decode(data, loadedAt: Self.t0).contents,
                                          keeping: ["listed"], now: Self.t0)
        #expect(Set(kept.entries.keys) == ["listed", "denied", "held"])
    }

    // MARK: - L8 쓰기 실패

    @Test func failedWriteLeavesThePreviousFileAndMemoryCarriesOn() async throws {
        let clocks = LoginFeedTestClocks(wall: LoginTestClock(Self.t0))
        let ledger = try B.data([], startedAt: nil, finishedAt: Self.t0Ms - 3_600_000)
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], clocks: clocks, ledger: ledger)
        await harness.begin()
        let before = try #require(try StoreIO.readData(at: harness.ledgerFile))
        let firstCarry = try #require(try harness.entry("a"))

        harness.sink.setFailing(true)
        await harness.tick()
        await harness.drain()
        #expect(try StoreIO.readData(at: harness.ledgerFile) == before)
        // 메모리 carry 는 이어진다 — 다음 요청의 previous 가 앞 판정의 carry 다.
        let second = try #require(harness.judge.batches.last?.first)
        #expect(second.previous == LoginCarry.restored(firstCarry.record, now: clocks.wall.now(),
                                                       policy: LoginFeedFixture.policy))

        harness.sink.setFailing(false)
        await harness.tick()
        await harness.drain()
        let caughtUp = try harness.ledger()
        let entry = try #require(caughtUp.entries["a"])
        #expect(entry.observedAt > firstCarry.observedAt)
    }

    // MARK: - L9 축자 config_dir

    @Test func trailingSlashDirectoryStaysVerbatimAndMatchesOnlyExactly() async throws {
        let slashed = F.directory("slash") + "/"
        let clocks = LoginFeedTestClocks(wall: LoginTestClock(Self.t0))
        let harness = try LoginFeedHarness(trash: trash, names: ["slash"], clocks: clocks)
        harness.inventory.set([LoginSubject(id: "slash", configDir: slashed)])
        await harness.begin()
        let entry = try #require(try harness.ledger().entries["slash"])
        #expect(entry.configDir == slashed)
        #expect(entry.record.configDir == slashed)

        let entries = try harness.ledger().entries
        let exact = LoginFeedSnapshot.source(subjects: [LoginSubject(id: "slash", configDir: slashed)],
                                             entries: entries, now: clocks.wall.now(), allNull: false)
        let token = try #require(LoginToken(rawValue: entry.record.token))
        #expect(exact == .judged([UsageLoginEntry(subject: LoginSubject(id: "slash", configDir: slashed),
                                                  token: token)]))
        let trimmed = LoginFeedSnapshot.source(subjects: [LoginSubject(id: "slash", configDir: F.directory("slash"))],
                                               entries: entries, now: clocks.wall.now(), allNull: false)
        #expect(trimmed == .judged([]))
    }

    // MARK: - L10 두 config_dir 이 다른 항목

    @Test func mismatchedEntryAloneIsDroppedWithAToken() throws {
        let data = try B.data([
            B.entry("good", token: .revoked, observedAt: Self.t0Ms),
            B.entry("bad", token: .revoked, observedAt: Self.t0Ms, recordDir: F.directory("elsewhere")),
        ])
        let load = LoginFeedLedger.decode(data, loadedAt: Self.t0)
        #expect(load.tokens == ["ledger=entry_dropped reason=config_dir_mismatch"])
        #expect(Set(load.contents.entries.keys) == ["good"])
        let source = LoginFeedSnapshot.source(subjects: [F.subject("good"), F.subject("bad")],
                                              entries: load.contents.entries, now: Self.t0, allNull: false)
        #expect(source == .judged([UsageLoginEntry(subject: F.subject("good"), token: .revoked)]))
        #expect(LoginCarry.restored(try #require(load.contents.entries["good"]).record, now: Self.t0,
                                    policy: LoginFeedFixture.policy) == .seeded(from: .revoked))
    }

    @Test func mismatchTokenReachesTheLifetimeLog() async throws {
        let data = try B.data([B.entry("a", token: .ok, observedAt: Self.t0Ms, recordDir: F.directory("x"))])
        let harness = try LoginFeedHarness(trash: trash, names: ["a"],
                                           clocks: LoginFeedTestClocks(wall: LoginTestClock(Self.t0)), ledger: data)
        #expect(harness.recorder.logs == ["ledger=entry_dropped reason=config_dir_mismatch"])
        await harness.start()
        #expect(harness.recorder.logs.first == "ledger=entry_dropped reason=config_dir_mismatch")
    }
}

private extension LoginFeedHarness {
    func entry(_ id: String) throws -> LoginFeedEntry? {
        try ledger().entries[id]
    }
}

private extension LoginFeedLedger.Unreadable {
    static var allTokens: [String] { [Self.io, .json, .schema, .version].map(\.token) }
}
