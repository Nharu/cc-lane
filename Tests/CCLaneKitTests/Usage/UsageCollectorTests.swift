import Foundation
import Testing
@testable import CCLaneKit

/// 수집 회차. 키체인은 인메모리 대역, 전송 계층은 각본 대역, 시계는 주입 시계다. 상태 파일과 원장은 임시
/// 디렉터리에만 쓴다.
@Suite(.offPool) struct UsageCollectorTests {
    private typealias F = LoginFixtures

    static let start: Int64 = 1_800_000_000

    static func usageReply(_ five: Double = 10, _ week: Double = 20) -> OAuthHTTPReply {
        .response(status: 200, retryAfter: nil,
                  body: Data("{\"five_hour\":{\"utilization\":\(five),\"resets_at\":null},\"seven_day\":{\"utilization\":\(week),\"resets_at\":null}}".utf8))
    }

    static func account(_ name: String) -> InventoryAccount {
        BorrowPolicyFixture.account(name, configDir: F.directory(name))
    }

    static func freshBlob(_ index: Int) -> Data {
        F.liveBlob(access: F.accessCanary(index), refresh: F.refreshCanary(index), expiresAt: (start + 3600) * 1000)
    }

    static func expiredBlob(_ index: Int) -> Data {
        F.liveBlob(access: F.accessCanary(index), refresh: F.refreshCanary(index), expiresAt: start * 1000 - 1)
    }

    final class Rig: @unchecked Sendable {
        let directory: URL
        let clock = TestEpochClock(UsageCollectorTests.start)
        let keychain: ScriptedBorrowKeychain
        let transport: ScriptedHTTPTransport
        let lock = CollectTestLock(held: false)
        let collector: UsageCollector
        private let recorder = LineRecorder()

        init(blobs: [String: Data], replies: [OAuthHTTPReply] = [UsageCollectorTests.usageReply()],
             routes: [String: [OAuthHTTPReply]] = [:], hold: Duration? = nil, concurrency: Int = 4,
             refreshDisabled: Bool = false, ownership: UsageSlotOwnership = .none,
             ownershipReads: (@Sendable ([InventoryAccount]) -> UsageSlotOwnership)? = nil) throws {
            directory = try CollectScratch.make()
            var seed: [KeychainSlot: Data] = [:]
            for (name, blob) in blobs { seed[F.slot(name)] = blob }
            keychain = ScriptedBorrowKeychain(seed: seed)
            transport = ScriptedHTTPTransport(replies: replies, routes: routes, hold: hold)
            let access = CollectFixedAccess(verdict: .readable)
            let reader = LoginKeychainReader(store: keychain, access: access)
            let clock = self.clock
            let now: @Sendable () -> Date = { Date(timeIntervalSince1970: TimeInterval(clock.now)) }
            let refresher = OAuthTokenRefresher(reader: reader, store: keychain, access: access, transport: transport,
                                                lock: lock, now: now)
            let client = OAuthUsageClient(transport: transport, now: now)
            var configuration = UsageCollector.Configuration(
                stateFile: directory.appendingPathComponent(UsageCollectionStore.fileName),
                loginLedgerFile: LoginFeedLedger.file(in: directory))
            configuration.concurrency = concurrency
            let recorder = self.recorder
            let attempt = UsageCollectionAttempt(keychainAccount: F.userName, reader: reader, refresher: refresher,
                                                 client: client, log: { line in recorder.record(line) }, now: now)
            collector = UsageCollector(configuration: configuration, attempt: attempt,
                                       refreshDisabled: { refreshDisabled },
                                       ownership: ownershipReads ?? { _ in ownership })
        }

        deinit { CollectScratch.remove(directory) }

        func onLine(_ hook: @escaping @Sendable (String) -> Void) { recorder.onLine(hook) }

        var lines: [String] { recorder.lines }

        var stateFile: URL { directory.appendingPathComponent(UsageCollectionStore.fileName) }

        func writeLedger(_ entries: [String: LoginFeedEntry]) throws {
            let data = try LoginFeedLedger.encode(LoginFeedLedgerContents(entries: entries))
            try data.write(to: LoginFeedLedger.file(in: directory))
        }

        func tokenRequests() async -> Int {
            await transport.requests(to: OAuthTokenRefresher.endpoint).count
        }

        func usageRequests() async -> Int {
            await transport.requests(to: OAuthUsageClient.endpoint).count
        }
    }

    // MARK: - 다음 시도 시각

    @Test func scheduleFollowsTheRules() {
        typealias S = UsageCollectionSchedule
        let success = UsageAttemptReport.Result.success(OAuthUsageObservation(fiveHour: nil, sevenDay: nil,
                                                                             observedAtEpoch: 0))
        #expect(S.delay(success, failures: 0) == 300)
        #expect(S.delay(.failure(.rateLimited, retryAfterSeconds: 120, lockHeld: false), failures: 1) == 120)
        #expect(S.delay(.failure(.rateLimited, retryAfterSeconds: nil, lockHeld: false), failures: 1) == 600)
        #expect(S.delay(.failure(.rateLimited, retryAfterSeconds: 9000, lockHeld: false), failures: 1) == 3600)
        #expect(S.delay(.failure(.rateLimited, retryAfterSeconds: 0, lockHeld: false), failures: 1) == 1)
        #expect(S.delay(.failure(.credentialMissing, retryAfterSeconds: nil, lockHeld: false), failures: 3) == 1800)
        #expect(S.delay(.failure(.credentialUnreadable, retryAfterSeconds: nil, lockHeld: false), failures: 1) == 1800)
        #expect(S.delay(.failure(.tokenExpired, retryAfterSeconds: nil, lockHeld: true), failures: 5) == 300)
        let backoff = (1...6).map { S.delay(.failure(.networkError, retryAfterSeconds: nil, lockHeld: false), failures: $0) }
        #expect(backoff == [300, 600, 1200, 1800, 1800, 1800])
    }

    // MARK: - 회차

    @Test func successfulRoundWritesTheStateWithoutTokens() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.attempted == ["a"])
        #expect(round.deferred.isEmpty)
        #expect(!round.writeFailed)
        let entry = try #require(UsageCollectionStore.load(from: rig.stateFile).accounts["a"])
        #expect(entry.configDir == F.directory("a"))
        #expect(entry.lastReason == nil)
        #expect(entry.consecutiveFailures == 0)
        #expect(entry.lastAttemptAtEpoch == Self.start)
        #expect(entry.nextAttemptAtEpoch == Self.start + 300)
        #expect(entry.lastSuccess == UsageCollectionSuccess(
            fiveHour: UsageCollectionWindow(utilization: 0.1, resetsAtEpoch: nil),
            sevenDay: UsageCollectionWindow(utilization: 0.2, resetsAtEpoch: nil), observedAtEpoch: Self.start))
        #expect(rig.lines == ["attempt a"])
        let bytes = String(decoding: try Data(contentsOf: rig.stateFile), as: UTF8.self)
        #expect(!loginContainsCanary(bytes, [F.accessCanary(1), F.refreshCanary(1)]))
    }

    @Test func accountsThatAreNotDueAreSkipped() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        _ = await rig.collector.runRound(accounts: [Self.account("a")])
        rig.clock.advance(299)
        let early = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(early.attempted.isEmpty)
        rig.clock.advance(1)
        let due = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(due.attempted == ["a"])
        #expect(await rig.usageRequests() == 2)
    }

    @Test func oneFailureDoesNotBlockTheOthers() async throws {
        let failing = OAuthHTTPReply.response(status: 500, retryAfter: nil, body: Data())
        let rig = try Rig(blobs: ["a": Self.freshBlob(1), "b": Self.freshBlob(2)],
                          routes: ["Bearer " + F.accessCanary(1): [failing]])
        let round = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b")])
        #expect(round.attempted == ["a", "b"])
        #expect(round.state.accounts["a"]?.lastReason == .httpError)
        #expect(round.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + 300)
        #expect(round.state.accounts["b"]?.lastReason == nil)
        #expect(round.state.accounts["b"]?.lastSuccess != nil)
        #expect(Set(rig.lines) == ["attempt a", "attempt b", "failed http-error a"])
    }

    @Test func failuresKeepTheLastSuccessAndBackOff() async throws {
        let failing = OAuthHTTPReply.response(status: 500, retryAfter: nil, body: Data())
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)], replies: [Self.usageReply(), failing])
        _ = await rig.collector.runRound(accounts: [Self.account("a")])
        rig.clock.advance(300)
        let second = await rig.collector.runRound(accounts: [Self.account("a")])
        let entry = try #require(second.state.accounts["a"])
        #expect(entry.lastReason == .httpError)
        #expect(entry.consecutiveFailures == 1)
        #expect(entry.lastSuccess?.observedAtEpoch == Self.start)
        rig.clock.advance(300)
        let third = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(third.state.accounts["a"]?.consecutiveFailures == 2)
        #expect(third.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + 600 + 600)
    }

    @Test func rateLimitFollowsRetryAfter() async throws {
        let limited = OAuthHTTPReply.response(status: 429, retryAfter: "90", body: Data())
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)], replies: [limited])
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == .rateLimited)
        #expect(round.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + 90)
        #expect(rig.lines == ["attempt a", "failed rate-limited a"])
    }

    @Test func missingAndUnreadableCredentialsWaitLonger() async throws {
        let rig = try Rig(blobs: ["b": Data("{\"claudeAiOauth\":7}".utf8)])
        let round = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b")])
        #expect(round.state.accounts["a"]?.lastReason == .credentialMissing)
        #expect(round.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + 1800)
        #expect(round.state.accounts["b"]?.lastReason == .credentialUnreadable)
        #expect(round.state.accounts["b"]?.nextAttemptAtEpoch == Self.start + 1800)
        #expect(await rig.usageRequests() == 0)
    }

    @Test func readSuspensionSkipsTheKeychain() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        let record = LoginCarryRecord(token: "unknown", revokedGeneration: nil, revokedByRemote: false,
                                      readSuspensionUntil: (Self.start + 600) * 1000, readFailingSince: nil,
                                      remoteHeldUntil: nil, lastRemoteAttemptAt: nil, configDir: F.directory("a"))
        try rig.writeLedger(["a": LoginFeedEntry(record: record, configDir: F.directory("a"), observedAt: 0)])
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == .credentialUnreadable)
        #expect(await rig.keychain.reads(of: F.slot("a")) == 0)
        #expect(await rig.usageRequests() == 0)
    }

    @Test func expiredSuspensionReadsAgain() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        let record = LoginCarryRecord(token: "unknown", revokedGeneration: nil, revokedByRemote: false,
                                      readSuspensionUntil: Self.start * 1000 - 1, readFailingSince: nil,
                                      remoteHeldUntil: nil, lastRemoteAttemptAt: nil, configDir: F.directory("a"))
        try rig.writeLedger(["a": LoginFeedEntry(record: record, configDir: F.directory("a"), observedAt: 0)])
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == nil)
    }

    // MARK: - 토큰 갱신

    static func grantReply() -> OAuthHTTPReply {
        .response(status: 200, retryAfter: nil, body: Data(
            "{\"access_token\":\"\(F.accessCanary(9))\",\"refresh_token\":\"\(F.refreshCanary(9))\",\"expires_in\":3600}".utf8))
    }

    @Test func expiredTokenIsRefreshedThenUsed() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()])
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == nil)
        #expect(await rig.tokenRequests() == 1)
        let usage = await rig.transport.requests(to: OAuthUsageClient.endpoint)
        #expect(usage.first?.value(forHTTPHeaderField: "Authorization") == "Bearer " + F.accessCanary(9))
        #expect(rig.lines == ["attempt a", "refresh ok a"])
    }

    @Test func refreshMarkerStopsRefreshing() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply()], refreshDisabled: true)
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == .tokenExpired)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.keychain.peek(F.slot("a")) == Self.expiredBlob(1))
    }

    @Test func foreignSlotIsNotRefreshed() async throws {
        let ownership = UsageSlotOwnership(refusesAll: false, foreignConfigDirs: [F.directory("a")])
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1), "b": Self.expiredBlob(2)],
                          replies: [Self.grantReply(), Self.usageReply()], ownership: ownership)
        let round = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b")])
        #expect(round.state.accounts["a"]?.lastReason == .tokenExpired)
        #expect(round.state.accounts["b"]?.lastReason == nil)
        #expect(await rig.keychain.peek(F.slot("a")) == Self.expiredBlob(1))
        #expect(await rig.lock.entries == [F.directory("b")])
    }

    @Test func corruptBorrowRecordStopsEveryRefresh() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply()],
                          ownership: UsageSlotOwnership(refusesAll: true))
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == .tokenExpired)
        #expect(await rig.tokenRequests() == 0)
    }

    /// 회차 시작 때는 제 슬롯이었으나 갱신 잠금 안에서 다시 읽으니 대여가 시작돼 있었다 — 요청도 되쓰기도 없다.
    @Test func borrowThatStartsDuringTheRoundStopsTheRefreshInsideTheLock() async throws {
        let reads = CollectReadCount()
        let foreign = UsageSlotOwnership(refusesAll: false, foreignConfigDirs: [F.directory("a")])
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply()],
                          ownershipReads: { _ in reads.next() == 1 ? .none : foreign })
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == .tokenExpired)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.lock.entries == [F.directory("a")])
        #expect(reads.count == 2)
    }

    @Test func unwrittenRefreshIsHeldAndWrittenNextRoundWithoutARequest() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()])
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        let first = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(first.state.accounts["a"]?.lastReason == .refreshWriteFailed)
        #expect(await rig.collector.pendingAccounts == ["a"])
        let bytes = String(decoding: try Data(contentsOf: rig.stateFile), as: UTF8.self)
        #expect(!loginContainsCanary(bytes, [F.accessCanary(9), F.refreshCanary(9)]))

        rig.clock.advance(300)
        let second = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(second.state.accounts["a"]?.lastReason == nil)
        #expect(await rig.collector.pendingAccounts.isEmpty)
        #expect(await rig.tokenRequests() == 1)
        let stored = try #require(await rig.keychain.peek(F.slot("a")))
        guard case .credential(let credential) = LoginRefreshCredential.read(stored) else {
            Issue.record("되써 넣은 자격을 읽지 못했다")
            return
        }
        #expect(credential.refresh.revealedRefreshToken == F.refreshCanary(9))
        #expect(rig.lines == ["attempt a", "failed refresh-write-failed a", "attempt a", "refresh ok a"])
        for line in rig.lines {
            #expect(!loginContainsCanary(line, [F.accessCanary(1), F.refreshCanary(1), F.accessCanary(9),
                                                F.refreshCanary(9)]))
        }
    }

    // MARK: - 상한

    @Test func roundLimitDefersAccountsNotYetStarted() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1), "b": Self.freshBlob(2), "c": Self.freshBlob(3)],
                          concurrency: 1)
        let clock = rig.clock
        rig.onLine { line in if line == "attempt a" { clock.advance(121) } }
        let round = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b"), Self.account("c")])
        #expect(round.attempted == ["a"])
        #expect(round.deferred == ["b", "c"])
        #expect(round.state.accounts["b"]?.nextAttemptAtEpoch == 0)
        #expect(round.state.accounts["b"]?.lastAttemptAtEpoch == nil)
        let next = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b"), Self.account("c")])
        #expect(next.attempted == ["b", "c"])
    }

    @Test func atMostFourAccountsRunAtOnce() async throws {
        let names = ["a", "b", "c", "d", "e", "f"]
        var blobs: [String: Data] = [:]
        for (index, name) in names.enumerated() { blobs[name] = Self.freshBlob(index + 1) }
        let rig = try Rig(blobs: blobs, hold: .milliseconds(50))
        let round = await rig.collector.runRound(accounts: names.map(Self.account))
        #expect(round.attempted == names)
        #expect(await rig.transport.maxInFlight == 4)
    }

    // MARK: - 슬롯 소유

    static func borrowRecord(phase: BorrowPhase, lane: String, donor: String?) -> BorrowRecord {
        BorrowRecord(phase: phase, laneConfigDir: lane,
                     donor: donor.map { BorrowRecordDonor(id: "donor", configDir: $0, group: []) },
                     triggerWindow: nil, homeWindows: .unknown, home: nil, sinceEpoch: 0, nonce: "n",
                     writtenAtEpoch: 0, notBeforeEpoch: nil, attempt: 0)
    }

    @Test func borrowRecordMarksLaneAndDonorSlots() throws {
        let accounts = [Self.account("a"), Self.account("b")]
        let borrowing = UsageSlotOwnership.read(
            borrowRecord: .valid(Self.borrowRecord(phase: .returning(.writeback), lane: "/acct/a", donor: "/acct/b")),
            pool: .unavailable, poolExists: false, laneConfigRoots: [:], accounts: accounts)
        #expect(!borrowing.allowsRefresh(configDir: "/acct/a"))
        #expect(!borrowing.allowsRefresh(configDir: "/acct/b"))
        #expect(borrowing.allowsRefresh(configDir: "/acct/c"))
        let idle = UsageSlotOwnership.read(
            borrowRecord: .valid(Self.borrowRecord(phase: .none, lane: "/acct/a", donor: nil)),
            pool: .unavailable, poolExists: false, laneConfigRoots: [:], accounts: accounts)
        #expect(idle == .none)
        let corrupt = UsageSlotOwnership.read(borrowRecord: .corrupt, pool: .unavailable, poolExists: false,
                                              laneConfigRoots: [:], accounts: accounts)
        #expect(!corrupt.allowsRefresh(configDir: "/acct/c"))
    }

    @Test func rebindingMarksALaneBoundToAnotherAccount() throws {
        let accounts = [BorrowPolicyFixture.account("a", configDir: "/lanes/one"),
                        BorrowPolicyFixture.account("b", configDir: "/lanes/two"),
                        BorrowPolicyFixture.account("c", configDir: "/acct/c")]
        let roots = ["one": URL(fileURLWithPath: "/lanes/one"), "two": URL(fileURLWithPath: "/lanes/two")]
        let pool = PoolFile(accounts: [], bindings: [PoolFile.Binding(lane: "one", slug: "c", generation: 1),
                                                     PoolFile.Binding(lane: "two", slug: "b", generation: 1)])
        let bound = UsageSlotOwnership.read(borrowRecord: .absent, pool: .contents(pool.encoded()), poolExists: true,
                                            laneConfigRoots: roots, accounts: accounts)
        #expect(!bound.allowsRefresh(configDir: "/lanes/one"))
        #expect(bound.allowsRefresh(configDir: "/lanes/two"))
        #expect(bound.allowsRefresh(configDir: "/acct/c"))

        let unreadable = UsageSlotOwnership.read(borrowRecord: .absent, pool: .contents(Data("{".utf8)),
                                                 poolExists: true, laneConfigRoots: roots, accounts: accounts)
        #expect(!unreadable.allowsRefresh(configDir: "/lanes/one"))
        #expect(!unreadable.allowsRefresh(configDir: "/lanes/two"))
        #expect(unreadable.allowsRefresh(configDir: "/acct/c"))

        let absent = UsageSlotOwnership.read(borrowRecord: .absent, pool: .unavailable, poolExists: false,
                                             laneConfigRoots: roots, accounts: accounts)
        #expect(absent == .none)
    }

    @Test func productionReadUsesTheFiles() throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let record = directory.appendingPathComponent("borrow.json")
        try Data("{".utf8).write(to: record)
        let ownership = UsageSlotOwnership.read(borrowRecordFile: record,
                                                poolFile: directory.appendingPathComponent("pool.json"),
                                                laneConfigRoots: [:], accounts: [Self.account("a")])
        #expect(ownership.refusesAll)
        try FileManager.default.removeItem(at: record)
        let clean = UsageSlotOwnership.read(borrowRecordFile: record,
                                            poolFile: directory.appendingPathComponent("pool.json"),
                                            laneConfigRoots: [:], accounts: [Self.account("a")])
        #expect(clean == .none)
    }
}

/// 수집기 로그 줄을 받아 두는 기록기. 줄이 올 때마다 걸어 둔 훅을 부른다.
final class LineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var hook: (@Sendable (String) -> Void)?

    func record(_ line: String) {
        lock.lock()
        recorded.append(line)
        let current = hook
        lock.unlock()
        current?(line)
    }

    func onLine(_ hook: @escaping @Sendable (String) -> Void) {
        lock.lock()
        self.hook = hook
        lock.unlock()
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

/// 소유 판독이 불린 횟수.
final class CollectReadCount: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    /// 이번 호출이 몇 번째인지(1부터).
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
        return calls
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}
