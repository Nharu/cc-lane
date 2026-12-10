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

    /// 갱신기의 단조 시계와 마감은 시험이 쥔다 — 시계는 시험이 움직이지 않으면 흐르지 않고, 마감은 시험이 당기지
    /// 않으면 울리지 않으므로 어떤 단언도 벽시계에 기대지 않는다.
    final class Rig: @unchecked Sendable {
        let directory: URL
        let clock = TestEpochClock(UsageCollectorTests.start)
        let keychain: ScriptedBorrowKeychain
        let transport: ScriptedHTTPTransport
        let lock: CollectTestLock
        let monotonic: CollectMonotonic
        let arming: LoginTestDeadlineArming
        let collector: UsageCollector
        private let recorder = LineRecorder()

        /// `lockAdmits` 는 잠금 대역이 들여보내는 횟수다. `lateGrant` 면 토큰 요청의 응답이 요청 마감보다 늦게
        /// 온다 — 요청이 나가면 요청 마감을 당기고, 늦은 응답의 마감이 무장되면 그때 응답한다. 사용량 요청은 늦추지
        /// 않는다.
        init(blobs: [String: Data], replies: [OAuthHTTPReply] = [UsageCollectorTests.usageReply()],
             routes: [String: [OAuthHTTPReply]] = [:], hold: Duration? = nil, concurrency: Int = 4,
             refreshDisabled: Bool = false, ownership: UsageSlotOwnership = .none,
             ownershipReads: (@Sendable ([InventoryAccount]) -> UsageSlotOwnership)? = nil,
             lockAdmits: Int = .max, lateGrant: Bool = false) throws {
            directory = try CollectScratch.make()
            var seed: [KeychainSlot: Data] = [:]
            for (name, blob) in blobs { seed[F.slot(name)] = blob }
            keychain = ScriptedBorrowKeychain(seed: seed)
            let transport = ScriptedHTTPTransport(replies: replies, routes: routes, hold: hold)
            self.transport = transport
            let lock = CollectTestLock(held: false, admits: lockAdmits)
            self.lock = lock
            let monotonic = CollectMonotonic()
            self.monotonic = monotonic
            let arming = LoginTestDeadlineArming()
            self.arming = arming
            let observed = CollectObservedArming(inner: arming)
            let tokenTransport: any OAuthHTTPTransport
            if lateGrant {
                // 요청은 떨어져 나간 작업에서 나가므로 요청 마감의 무장보다 먼저 나갈 수 있다. 무장과 송신이 모두
                // 일어난 뒤에 한 번만 당긴다.
                let requestDeadline = CollectRendezvous()
                let late = CollectLateTransport(inner: transport, onSend: {
                    if requestDeadline.arrive() { arming.pull(0) }
                })
                observed.observe { index in
                    if index == 0, requestDeadline.arrive() { arming.pull(0) }
                    if index == 1 { late.release() }
                }
                tokenTransport = late
            } else {
                tokenTransport = transport
            }
            let access = CollectFixedAccess(verdict: .readable)
            let reader = LoginKeychainReader(store: keychain, access: access)
            let clock = self.clock
            let now: @Sendable () -> Date = { Date(timeIntervalSince1970: TimeInterval(clock.now)) }
            let refresher = OAuthTokenRefresher(reader: reader, store: keychain, access: access,
                                                transport: tokenTransport, lock: lock, now: now,
                                                monotonic: { monotonic.now }, deadlineArming: observed)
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
        #expect(round.state.accounts["a"]?.lastReason == .credentialUnreadable)
        #expect(round.state.accounts["b"]?.lastReason == nil)
        #expect(await rig.keychain.peek(F.slot("a")) == Self.expiredBlob(1))
        #expect(await rig.keychain.reads(of: F.slot("a")) == 0)
        #expect(await rig.lock.entries == [F.directory("b")])
        #expect(await rig.usageRequests() == 1)
    }

    @Test func corruptBorrowRecordStopsEveryRefresh() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply()],
                          ownership: UsageSlotOwnership(refusesAll: true))
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == .credentialUnreadable)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.usageRequests() == 0)
    }

    /// 슬롯에 살아 있는 자격이 들었어도 남의 슬롯이거나 기록을 읽지 못하면 사용량을 묻지 않는다 — 대여 중이면 그
    /// 자격은 기증자의 것이다. 마지막 성공 관측은 그대로 남는다.
    @Test func unconfirmedOwnerSendsNoUsageRequestForALiveToken() async throws {
        let unconfirmed = [UsageSlotOwnership(refusesAll: false, foreignConfigDirs: [F.directory("a")]),
                           UsageSlotOwnership(refusesAll: true)]
        for ownership in unconfirmed {
            let reads = CollectReadCount()
            // 첫 회차는 회차 시작 판독과 사용량 요청 직전의 재판독 두 번이 제 슬롯이다.
            let rig = try Rig(blobs: ["a": Self.freshBlob(1)],
                              ownershipReads: { _ in reads.next() <= 2 ? .none : ownership })
            let first = await rig.collector.runRound(accounts: [Self.account("a")])
            #expect(first.state.accounts["a"]?.lastSuccess?.observedAtEpoch == Self.start)
            let keychainReads = await rig.keychain.reads(of: F.slot("a"))

            rig.clock.advance(300)
            let second = await rig.collector.runRound(accounts: [Self.account("a")])
            let entry = try #require(second.state.accounts["a"])
            #expect(entry.lastReason == .credentialUnreadable)
            #expect(entry.lastSuccess?.observedAtEpoch == Self.start)
            #expect(entry.nextAttemptAtEpoch == Self.start + 300 + 1800)
            #expect(await rig.usageRequests() == 1)
            #expect(await rig.tokenRequests() == 0)
            #expect(await rig.keychain.reads(of: F.slot("a")) == keychainReads)
            #expect(await rig.keychain.totalWriteAttempts == 0)
        }
    }

    /// 보류 블롭을 둔 계정의 슬롯이 남의 것이 되면 되쓰지 않고 보류를 지킨다.
    @Test func heldBlobIsKeptWhileTheSlotIsForeign() async throws {
        let reads = CollectReadCount()
        let foreign = UsageSlotOwnership(refusesAll: false, foreignConfigDirs: [F.directory("a")])
        // 첫 회차는 회차 시작 판독과 갱신 잠금 안의 재판독 두 번이 제 슬롯이다.
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()],
                          ownershipReads: { _ in reads.next() <= 2 ? .none : foreign })
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        _ = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(await rig.collector.pendingAccounts == ["a"])
        #expect(reads.count == 2)
        let writes = await rig.keychain.totalWriteAttempts

        rig.clock.advance(60)
        let second = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(second.attempted == ["a"])
        #expect(second.state.accounts["a"]?.lastReason == .credentialUnreadable)
        #expect(await rig.collector.pendingAccounts == ["a"])
        #expect(await rig.keychain.totalWriteAttempts == writes)
        #expect(await rig.keychain.peek(F.slot("a")) == Self.expiredBlob(1))
        #expect(await rig.tokenRequests() == 1)
        #expect(await rig.usageRequests() == 0)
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

    /// 회차 시작 때는 제 슬롯이었으나 살아 있는 토큰을 읽은 뒤 대여가 시작돼 있었다 — 읽은 토큰은 기증자의 것일 수
    /// 있으므로 사용량을 묻지 않고, 마지막 성공 관측을 지킨다.
    @Test func borrowThatStartsAfterTheKeychainReadSendsNoUsageRequest() async throws {
        let reads = CollectReadCount()
        let foreign = UsageSlotOwnership(refusesAll: false, foreignConfigDirs: [F.directory("a")])
        // 첫 회차의 두 판독과 둘째 회차의 회차 시작 판독이 제 슬롯이고, 둘째 회차의 사용량 요청 직전 재판독부터 남의
        // 슬롯이다.
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)],
                          ownershipReads: { _ in reads.next() <= 3 ? .none : foreign })
        let first = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(first.state.accounts["a"]?.lastSuccess?.observedAtEpoch == Self.start)
        #expect(reads.count == 2)

        rig.clock.advance(300)
        let second = await rig.collector.runRound(accounts: [Self.account("a")])
        let entry = try #require(second.state.accounts["a"])
        #expect(entry.lastReason == .credentialUnreadable)
        #expect(entry.lastSuccess?.observedAtEpoch == Self.start)
        #expect(entry.nextAttemptAtEpoch == Self.start + 300 + 1800)
        #expect(reads.count == 4)
        #expect(await rig.usageRequests() == 1)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    /// 갱신을 마치고 잠금을 놓은 뒤 대여가 시작됐다 — 되써 넣은 토큰은 이 계정 것이지만 슬롯은 이미 기증자 자격일 수
    /// 있으므로 사용량을 묻지 않는다.
    @Test func borrowThatStartsAfterTheRefreshSendsNoUsageRequest() async throws {
        let reads = CollectReadCount()
        let foreign = UsageSlotOwnership(refusesAll: false, foreignConfigDirs: [F.directory("a")])
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()],
                          ownershipReads: { _ in reads.next() <= 2 ? .none : foreign })
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        let entry = try #require(round.state.accounts["a"])
        #expect(entry.lastReason == .credentialUnreadable)
        #expect(entry.lastSuccess == nil)
        #expect(reads.count == 3)
        #expect(await rig.tokenRequests() == 1)
        #expect(await rig.usageRequests() == 0)
        #expect(await rig.collector.pendingAccounts.isEmpty)
    }

    @Test func unwrittenRefreshIsHeldAndWrittenNextRoundWithoutARequest() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()])
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        let first = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(first.state.accounts["a"]?.lastReason == .refreshWriteFailed)
        #expect(await rig.collector.pendingAccounts == ["a"])
        let bytes = String(decoding: try Data(contentsOf: rig.stateFile), as: UTF8.self)
        #expect(!loginContainsCanary(bytes, [F.accessCanary(9), F.refreshCanary(9)]))
        #expect(first.state.accounts["a"].map { $0.nextAttemptAtEpoch > Self.start + 60 } == true)

        // 다음 시도 시각(첫 백오프 300초)보다 이른 바로 다음 회차다.
        rig.clock.advance(60)
        let second = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(second.attempted == ["a"])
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

    /// 판독 유예 중인 계정은 보류 블롭이 있어도 회차마다 골라지되 키체인을 읽지 않고 보류를 지킨다. 유예가 끝난
    /// 첫 회차에 요청 없이 되쓴다.
    @Test func heldBlobWaitsOutAReadSuspensionAndIsWrittenRightAfter() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()])
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        _ = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(await rig.collector.pendingAccounts == ["a"])
        let record = LoginCarryRecord(token: "unknown", revokedGeneration: nil, revokedByRemote: false,
                                      readSuspensionUntil: (Self.start + 600) * 1000, readFailingSince: nil,
                                      remoteHeldUntil: nil, lastRemoteAttemptAt: nil, configDir: F.directory("a"))
        try rig.writeLedger(["a": LoginFeedEntry(record: record, configDir: F.directory("a"), observedAt: 0)])
        let reads = await rig.keychain.reads(of: F.slot("a"))

        rig.clock.advance(60)
        let suspended = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(suspended.attempted == ["a"])
        #expect(suspended.state.accounts["a"]?.lastReason == .credentialUnreadable)
        #expect(await rig.keychain.reads(of: F.slot("a")) == reads)
        #expect(await rig.collector.pendingAccounts == ["a"])

        rig.clock.advance(600)
        let resumed = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(resumed.attempted == ["a"])
        #expect(resumed.state.accounts["a"]?.lastReason == nil)
        #expect(await rig.collector.pendingAccounts.isEmpty)
        #expect(await rig.tokenRequests() == 1)
        let stored = try #require(await rig.keychain.peek(F.slot("a")))
        guard case .credential(let credential) = LoginRefreshCredential.read(stored) else {
            Issue.record("되써 넣은 자격을 읽지 못했다")
            return
        }
        #expect(credential.refresh.revealedRefreshToken == F.refreshCanary(9))
    }

    /// 요청 마감 뒤에 온 grant 를 되쓰려 다시 쥘 잠금이 쥐어져 있어 보류로 둔 블롭도 바로 다음 회차에 요청 없이
    /// 되쓴다.
    @Test func lateGrantRefusedTheLockIsWrittenNextRoundWithoutARequest() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()],
                          lockAdmits: 1, lateGrant: true)
        let first = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(first.state.accounts["a"]?.lastReason == .refreshWriteFailed)
        #expect(await rig.collector.pendingAccounts == ["a"])
        #expect(await rig.keychain.peek(F.slot("a")) == Self.expiredBlob(1))

        await rig.lock.admitMore(1)
        rig.clock.advance(60)
        let second = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(second.attempted == ["a"])
        #expect(second.state.accounts["a"]?.lastReason == nil)
        #expect(await rig.collector.pendingAccounts.isEmpty)
        #expect(await rig.tokenRequests() == 1)
        #expect(await rig.lock.entries.count == 2)
        let stored = try #require(await rig.keychain.peek(F.slot("a")))
        guard case .credential(let credential) = LoginRefreshCredential.read(stored) else {
            Issue.record("되써 넣은 자격을 읽지 못했다")
            return
        }
        #expect(credential.refresh.revealedRefreshToken == F.refreshCanary(9))
    }

    /// 보류 블롭을 둔 계정은 회차 상한이 뒤로 미루지 않도록 큐 앞에 선다.
    @Test func heldAccountGoesAheadOfTheQueue() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1), "b": Self.expiredBlob(2), "c": Self.freshBlob(3)],
                          replies: [Self.grantReply(), Self.usageReply()], concurrency: 1)
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        _ = await rig.collector.runRound(accounts: [Self.account("b")])
        #expect(await rig.collector.pendingAccounts == ["b"])

        let clock = rig.clock
        rig.onLine { line in if line == "attempt b" { clock.advance(121) } }
        rig.clock.advance(60)
        let round = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b"), Self.account("c")])
        #expect(round.attempted == ["b"])
        #expect(round.deferred == ["a", "c"])
        #expect(round.state.accounts["b"]?.lastReason == nil)
        #expect(await rig.collector.pendingAccounts.isEmpty)
        #expect(await rig.tokenRequests() == 1)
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

    // MARK: - 로그 수준

    /// 수집기 로그 줄은 `notice` 수준으로 남는다 — `log show` 는 기본으로 info·debug 줄을 보이지 않아 그보다 낮은
    /// 수준이면 로그 집계가 0 을 센다. 시험은 주입한 로그 클로저로 문구만 보므로 수준은 소스를 읽어 확인한다.
    @Test func collectorLogsAtNoticeLevel() throws {
        let directory = packageRootDirectory().appendingPathComponent("Sources/CCLaneKit/Collect", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".swift") }.sorted()
        #expect(!names.isEmpty)
        var sink = ""
        for name in names {
            let text = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
            for below in [".info(", ".debug(", ".trace("] {
                #expect(!text.contains(below), "\(name) 에 notice 보다 낮은 수준의 로거 호출 \(below) 가 있다")
            }
            if name == "UsageCollector.swift" { sink = text }
        }
        #expect(sink.contains("logger.notice(\"\\(line, privacy: .public)\")"))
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
