import Foundation
import Testing
@testable import CCLaneKit

/// 수집 회차. 키체인은 인메모리 대역, 전송 계층은 각본 대역, 시계는 주입 시계다. 상태 파일과 원장은 임시
/// 디렉터리에만 쓴다.
@Suite(.offPool) struct UsageCollectorTests {
    private typealias F = LoginFixtures

    static let start: Int64 = 1_800_000_000
    static let roundLimitSeconds = LoginFeedSchedule.collectionRoundLimit.components.seconds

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
        private let makeCollector: @Sendable () -> UsageCollector
        /// 기기가 요청을 보내도 되는 상태인가. `presence` 를 주지 않은 시험이 바꾼다.
        let active = CollectSwitch(true)
        /// 자격 파일 신호를 받은 계정 id.
        let signals = CollectSignals()
        /// 에이전트 수명 마감까지 남은 시간. nil 이면 수명이 없다.
        let lifetime = CollectLifetime()
        private let recorder = LineRecorder()

        /// `owner` 는 계정마다 그 슬롯 자격의 주인을 답한다. 부를 때마다 다시 불린다. 레인 자리·표식·파킹 확인까지
        /// 정하려면 `judgement` 를 준다. `slots` 는 계정 자기 슬롯이 아닌 슬롯에 심는 블롭이다. `random` 은 기본으로
        /// 범위의 아래 끝을 골라 성공 뒤 간격이 600초다.
        init(blobs: [String: Data], slots: [KeychainSlot: Data] = [:],
             replies: [OAuthHTTPReply] = [UsageCollectorTests.usageReply()],
             routes: [String: [OAuthHTTPReply]] = [:], hold: Duration? = nil, concurrency: Int = 4,
             refreshDisabled: Bool = false,
             owner: @escaping @Sendable (InventoryAccount) -> UsageSlotOwner = { _ in .own },
             judgement: (@Sendable (InventoryAccount) -> UsageSlotJudgement)? = nil,
             access: any LoginCredentialAccessChecking = CollectFixedAccess(verdict: .readable),
             lockRefusal: ConfigDirRefreshLock.Refusal? = nil,
             presence: (@Sendable () -> Bool)? = nil,
             random: @escaping @Sendable (ClosedRange<Int64>) -> Int64 = { $0.lowerBound }) throws {
            directory = try CollectScratch.make()
            var seed = slots
            for (name, blob) in blobs { seed[F.slot(name)] = blob }
            keychain = ScriptedBorrowKeychain(seed: seed)
            let transport = ScriptedHTTPTransport(replies: replies, routes: routes, hold: hold)
            self.transport = transport
            let lock = CollectTestLock(refusal: lockRefusal)
            self.lock = lock
            let monotonic = CollectMonotonic()
            self.monotonic = monotonic
            let arming = LoginTestDeadlineArming()
            self.arming = arming
            let reader = LoginKeychainReader(store: keychain, access: access)
            let clock = self.clock
            let now: @Sendable () -> Date = { Date(timeIntervalSince1970: TimeInterval(clock.now)) }
            let refresher = OAuthTokenRefresher(reader: reader, store: keychain, access: access,
                                                transport: transport, lock: lock, now: now,
                                                monotonic: { monotonic.now }, deadlineArming: arming)
            let client = OAuthUsageClient(transport: transport, now: now)
            var configuration = UsageCollector.Configuration(
                stateFile: directory.appendingPathComponent(UsageCollectionStore.fileName),
                loginLedgerFile: LoginFeedLedger.file(in: directory))
            configuration.concurrency = concurrency
            let recorder = self.recorder
            let signals = self.signals
            let attempt = UsageCollectionAttempt(keychainAccount: F.userName, reader: reader, refresher: refresher,
                                                 client: client,
                                                 credentialsSignal: { signals.append($0.id, directory: $1) },
                                                 log: { line in recorder.record(line) }, now: now)
            let lifetime = self.lifetime
            let judge: @Sendable (InventoryAccount) -> UsageSlotJudgement
            if let judgement {
                judge = judgement
            } else {
                judge = { UsageSlotJudgement(position: UsageSlotPosition(owner: owner($0))) }
            }
            let active = self.active
            let settled = configuration
            let requests = directory
            makeCollector = {
                UsageCollector(configuration: settled, attempt: attempt,
                               refreshDisabled: { refreshDisabled }, owner: judge,
                               presence: presence ?? { active.value },
                               readRetries: { ReadRetryRequest.live(directory: requests, now: $0) },
                               lifetimeRemaining: { lifetime.value }, random: random)
            }
            collector = makeCollector()
        }

        /// 같은 파일과 키체인을 쓰는 새 수집기. 프로세스가 다시 뜬 것과 같다.
        func restarted() -> UsageCollector { makeCollector() }

        deinit { CollectScratch.remove(directory) }

        func onLine(_ hook: @escaping @Sendable (String) -> Void) { recorder.onLine(hook) }

        var lines: [String] { recorder.lines }

        var stateFile: URL { directory.appendingPathComponent(UsageCollectionStore.fileName) }

        func writeLedger(_ entries: [String: LoginFeedEntry]) throws {
            let data = try LoginFeedLedger.encode(LoginFeedLedgerContents(entries: entries))
            try data.write(to: LoginFeedLedger.file(in: directory))
        }

        /// 지금 시각에 다시 읽기를 누른다.
        func requestRetry(_ id: String) throws {
            try ReadRetryRequest.request(account: id, at: Date(timeIntervalSince1970: TimeInterval(clock.now)),
                                         directory: directory)
        }

        func tokenRequests() async -> Int {
            await transport.requests(to: OAuthTokenRefresher.endpoint).count
        }

        func usageRequests() async -> Int {
            await transport.requests(to: OAuthUsageClient.endpoint).count
        }
    }

    /// 차례마다 주인 답을 정하는 판정. `answer` 는 1부터 센 호출 번호를 받는다.
    static func scripted(_ reads: CollectReadCount,
                         _ answer: @escaping @Sendable (Int) -> UsageSlotOwner) -> @Sendable (InventoryAccount) -> UsageSlotOwner {
        { _ in answer(reads.next()) }
    }

    // MARK: - 다음 시도 시각

    @Test func scheduleFollowsTheCauseTable() {
        typealias S = UsageCollectionSchedule
        let success = UsageAttemptReport.Result.success(OAuthUsageObservation(fiveHour: nil, sevenDay: nil,
                                                                             observedAtEpoch: 0))
        func delay(_ reason: UsageCollectionReason, _ cause: UsageFailureCause, failures: Int = 1,
                   retryAfter: Int64? = nil) -> Int64 {
            S.delay(.failure(reason, retryAfterSeconds: retryAfter, cause: cause), failures: failures, now: Self.start,
                    random: { $0.lowerBound })
        }
        #expect(S.delay(success, failures: 0, now: Self.start, random: { $0.lowerBound }) == 600)
        #expect(S.delay(success, failures: 0, now: Self.start, random: { $0.upperBound }) == 1200)
        #expect(S.delay(.checked(nextAfterSeconds: 300), failures: 5, now: Self.start, random: { $0.lowerBound }) == 300)
        #expect(delay(.rateLimited, .other, retryAfter: 120) == 120)
        #expect(delay(.rateLimited, .other) == 600)
        #expect(delay(.rateLimited, .other, retryAfter: 9000) == 3600)
        #expect(delay(.rateLimited, .other, retryAfter: 0) == 1)
        // 자격 때문에 끝난 시도와 주인 미확인·잠금 보유는 연속 실패 수와 상관없이 고정이다.
        let byKind: [CredentialReadFailureKind: Int64] = [
            .untrustedAccess: 3600, .interactionNotAllowed: 3600,
            .timedOut: 300, .keychainLocked: 300, .commandFailed: 300, .nativeFailure: 300, .emptyResult: 300,
            .entryMissing: 1800, .slotUnresolved: 1800, .unrecognized: 1800,
        ]
        #expect(byKind.count == CredentialReadFailureKind.allCases.count)
        for failures in [1, 5] {
            for (kind, seconds) in byKind {
                #expect(delay(.credentialUnreadable, .credentialRead(kind), failures: failures) == seconds, "\(kind)")
                #expect(delay(.refreshWriteFailed, .pendingCredential(kind), failures: failures) == 300, "\(kind)")
            }
            #expect(delay(.credentialMissing, .credentialRead(.entryMissing), failures: failures) == 1800)
            #expect(delay(.credentialUnreadable, .ownershipUnconfirmed, failures: failures) == 300)
            #expect(delay(.tokenExpired, .ownershipUnconfirmed, failures: failures) == 300)
            #expect(delay(.tokenExpired, .lockAlreadyHeld, failures: failures) == 300)
        }
        #expect((1...6).map { delay(.networkError, .other, failures: $0) } == [300, 600, 1200, 1800, 1800, 1800])
        #expect((1...5).map { delay(.refreshFailed, .other, failures: $0) } == [300, 600, 1200, 1800, 1800])
        #expect((1...2).map { delay(.unauthorized, .credentialRejected, failures: $0) } == [300, 600])
    }

    /// 접근 거부의 간격은 로그인 판정이 읽기를 멈추는 길이와 같다.
    @Test func denialWaitsAsLongAsTheLoginSuspension() {
        #expect(UsageCollectionSchedule.credentialDeniedSeconds
            == LoginJudgePolicy.deniedReadSuspension.components.seconds)
        #expect(LoginJudgePolicy()?.readSuspensionPeriod == LoginJudgePolicy.deniedReadSuspension)
    }

    /// 판독 유예 중의 다음 시도는 유예의 끝이고, 1초보다 이르거나 한 시간보다 늦지 않다. 초 아래는 올린다.
    @Test func suspendedAttemptWaitsForTheEndOfTheSuspension() {
        let cases: [(after: TimeInterval, delay: Int64)] = [
            (600, 600), (600.25, 601), (0.5, 1), (0, 1), (-30, 1), (3600, 3600), (9000, 3600),
        ]
        for (after, expected) in cases {
            let suspension = CredentialReadSuspension(
                until: Date(timeIntervalSince1970: TimeInterval(Self.start) + after), kind: .untrustedAccess)
            let delay = UsageCollectionSchedule.delay(
                .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .readSuspended(suspension)),
                failures: 4, now: Self.start, random: { $0.lowerBound })
            #expect(delay == expected, "\(after)")
        }
    }

    @Test func roundLimitIsTheWatchdogLessOneTick() throws {
        #expect(LoginFeedSchedule.collectionRoundLimit == LoginFeedSchedule.watchdog - LoginFeedSchedule.tick)
        #expect(LoginFeedSchedule.collectionPeriod == LoginFeedSchedule.tick)
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let configuration = UsageCollector.Configuration(stateFile: directory.appendingPathComponent("state.json"),
                                                         loginLedgerFile: LoginFeedLedger.file(in: directory))
        #expect(configuration.roundLimit == LoginFeedSchedule.collectionRoundLimit)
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
        #expect(entry.nextAttemptAtEpoch == Self.start + 600)
        #expect(entry.lastSuccess == UsageCollectionSuccess(
            fiveHour: UsageCollectionWindow(utilization: 0.1, resetsAtEpoch: nil),
            sevenDay: UsageCollectionWindow(utilization: 0.2, resetsAtEpoch: nil), observedAtEpoch: Self.start))
        #expect(rig.lines == ["attempt a"])
        #expect(rig.signals.all.isEmpty)
        let bytes = String(decoding: try Data(contentsOf: rig.stateFile), as: UTF8.self)
        #expect(!loginContainsCanary(bytes, [F.accessCanary(1), F.refreshCanary(1)]))
    }

    @Test func accountsThatAreNotDueAreSkipped() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        _ = await rig.collector.runRound(accounts: [Self.account("a")])
        rig.clock.advance(599)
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
        rig.clock.advance(600)
        let second = await rig.collector.runRound(accounts: [Self.account("a")])
        let entry = try #require(second.state.accounts["a"])
        #expect(entry.lastReason == .httpError)
        #expect(entry.consecutiveFailures == 1)
        #expect(entry.lastSuccess?.observedAtEpoch == Self.start)
        rig.clock.advance(300)
        let third = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(third.state.accounts["a"]?.consecutiveFailures == 2)
        #expect(third.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + 600 + 300 + 600)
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
        #expect(Set(rig.lines) == ["attempt a", "attempt b", "failed credential-missing a kind=entry-missing",
                                   "failed credential-unreadable b kind=unrecognized"])
    }

    /// 자격을 읽지 못한 시도는 모두 종류를 상태와 로그에 남긴다. 명령이나 API 가 돌려준 숫자는 로그에만 남는다.
    @Test func everyReadFailureRecordsItsKind() async throws {
        let slot = F.slot("a")
        let failures: [(error: KeychainError, kind: CredentialReadFailureKind, wait: Int64, code: String)] = [
            (.timedOut(op: .read, budget: .seconds(5)), .timedOut, 300, ""),
            (.keychainLocked(keychain: KeychainRef(path: "/inmemory/login.keychain-db")), .keychainLocked, 300, ""),
            (.securityCommandFailed(op: .read, exitCode: 36, stderr: "secret"), .interactionNotAllowed, 3600, ""),
            (.securityCommandFailed(op: .read, exitCode: 51, stderr: "secret"), .commandFailed, 300, " code=51"),
            (.nativeFailure(op: .read, status: -25293), .nativeFailure, 300, " code=-25293"),
            (.emptyReadResult(op: .read), .emptyResult, 300, ""),
        ]
        for (error, kind, wait, code) in failures {
            let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
            await rig.keychain.failReads(of: slot, with: error)
            try await Self.expectUnreadable(rig, "a", kind: kind, wait: wait, code: code)
        }
        try await Self.expectUnreadable(
            try Rig(blobs: ["a": Self.freshBlob(1)], access: CollectFixedAccess(verdict: .wouldPrompt(.decryptUntrusted))),
            "a", kind: .untrustedAccess, wait: 3600)
        // 금고 슬롯 이름을 만들 수 없는 id.
        try await Self.expectUnreadable(try Rig(blobs: [:], owner: { _ in .parked }), "no slug", kind: .slotUnresolved,
                                        wait: 1800)
    }

    private static func expectUnreadable(_ rig: Rig, _ id: String, kind: CredentialReadFailureKind, wait: Int64,
                                         code: String = "") async throws {
        let round = await rig.collector.runRound(accounts: [account(id)])
        let entry = try #require(round.state.accounts[id])
        #expect(entry.lastReason == .credentialUnreadable, "\(kind)")
        #expect(entry.lastFailureKind == kind)
        #expect(entry.nextAttemptAtEpoch == start + wait, "\(kind)")
        #expect(UsageCollectionStore.load(from: rig.stateFile).accounts[id] == entry, "\(kind)")
        #expect(rig.lines == ["attempt \(id)", "failed credential-unreadable \(id) kind=\(kind.rawValue)\(code)"])
        #expect(await rig.usageRequests() == 0)
    }

    /// 자격 때문이 아닌 실패는 종류를 남기지 않고, 성공은 앞선 종류를 지운다.
    @Test func otherOutcomesCarryNoKind() async throws {
        let unowned = try Rig(blobs: ["a": Self.freshBlob(1)], owner: { _ in .unknown })
        let blocked = await unowned.collector.runRound(accounts: [Self.account("a")])
        #expect(blocked.state.accounts["a"]?.lastReason == .credentialUnreadable)
        #expect(blocked.state.accounts["a"]?.lastFailureKind == nil)
        #expect(blocked.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + 300)
        #expect(unowned.lines == ["attempt a", "failed credential-unreadable a"])

        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        await rig.keychain.failReads(of: F.slot("a"), with: .timedOut(op: .read, budget: .seconds(5)))
        let failed = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(failed.state.accounts["a"]?.lastFailureKind == .timedOut)
        await rig.keychain.failReads(of: F.slot("a"), with: nil)
        rig.clock.advance(300)
        let recovered = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(recovered.state.accounts["a"]?.lastReason == nil)
        #expect(recovered.state.accounts["a"]?.lastFailureKind == nil)
    }

    /// 로그인 판정 원장의 판독 유예 기록.
    private static func suspended(_ name: String, untilMs: Int64, kind: String?,
                                  failureAt: Int64? = nil) -> LoginFeedEntry {
        LoginFeedEntry(record: LoginCarryRecord(token: "unknown", revokedGeneration: nil, revokedByRemote: false,
                                                readSuspensionUntil: untilMs, readFailingSince: nil,
                                                readFailureKind: kind, readFailureAt: failureAt, remoteHeldUntil: nil,
                                                lastRemoteAttemptAt: nil, configDir: F.directory(name)),
                       configDir: F.directory(name), observedAt: 0)
    }

    /// 유예가 끝나는 시각까지 읽지 않는다. 원장에 적힌 끝이 아무리 멀어도 한 시간을 넘기지 않는다.
    @Test(arguments: [(600, 600), (100_000, 3600)] as [(Int64, Int64)])
    func readSuspensionSkipsTheKeychain(until: Int64, wait: Int64) async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        try rig.writeLedger(["a": Self.suspended("a", untilMs: (Self.start + until) * 1000, kind: "untrusted-access")])
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == .credentialUnreadable)
        #expect(round.state.accounts["a"]?.lastFailureKind == .untrustedAccess)
        #expect(round.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + wait)
        #expect(await rig.keychain.reads(of: F.slot("a")) == 0)
        #expect(await rig.usageRequests() == 0)
        #expect(rig.lines == ["attempt a", "failed credential-unreadable a kind=untrusted-access"])
    }

    @Test func expiredSuspensionReadsAgain() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        try rig.writeLedger(["a": Self.suspended("a", untilMs: Self.start * 1000 - 1, kind: "untrusted-access")])
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == nil)
    }

    /// 접근 거부로 세운 것이 아니거나 까닭을 알 수 없는 유예는 읽기를 막지 않는다.
    @Test(arguments: [nil, "weird", "timed-out"] as [String?])
    func suspensionWithoutADenialReadsAnyway(kind: String?) async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        try rig.writeLedger(["a": Self.suspended("a", untilMs: (Self.start + 600) * 1000, kind: kind)])
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == nil)
        #expect(round.state.accounts["a"]?.lastSuccess != nil)
    }

    // MARK: - 다시 읽기 요청

    private static let denied = KeychainError.securityCommandFailed(op: .read, exitCode: 36, stderr: "")

    /// 접근이 거부돼 한 시간을 쉬는 계정도 요청하면 바로 한 번 읽는다. 같은 요청으로 두 번 읽지 않고, 다시 거부되면
    /// 그때부터 한 시간을 쉰다. `delay` 가 0 이면 앞 시도와 같은 초에 누른 것이다.
    @Test(arguments: [0, 60] as [Int64])
    func requestReadsADeniedAccountOnce(delay: Int64) async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1), "b": Self.freshBlob(2)])
        await rig.keychain.failReads(of: F.slot("a"), with: Self.denied)
        await rig.keychain.failReads(of: F.slot("b"), with: Self.denied)
        let accounts = [Self.account("a"), Self.account("b")]
        _ = await rig.collector.runRound(accounts: accounts)

        rig.clock.advance(delay)
        try rig.requestRetry("a")
        let retried = await rig.collector.runRound(accounts: accounts)
        #expect(retried.attempted == ["a"])
        #expect(retried.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + delay + 3600)
        #expect(await rig.keychain.reads(of: F.slot("a")) == 2)
        #expect(await rig.keychain.reads(of: F.slot("b")) == 1)

        #expect(await rig.collector.runRound(accounts: accounts).attempted.isEmpty)
        rig.clock.advance(5)
        #expect(await rig.collector.runRound(accounts: accounts).attempted.isEmpty)
        #expect(await rig.keychain.reads(of: F.slot("a")) == 2)

        // 다시 누르면 다시 한 번 읽는다.
        try rig.requestRetry("a")
        await rig.keychain.failReads(of: F.slot("a"), with: nil)
        let recovered = await rig.collector.runRound(accounts: accounts)
        #expect(recovered.attempted == ["a"])
        #expect(recovered.state.accounts["a"]?.lastSuccess != nil)
    }

    /// 새로 뜬 수집기는 앞 프로세스가 답한 요청으로 다시 읽지 않고, 답하지 못한 요청은 이어받는다.
    @Test func restartedCollectorFollowsTheAttemptTimes() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        await rig.keychain.failReads(of: F.slot("a"), with: Self.denied)
        let accounts = [Self.account("a")]
        _ = await rig.collector.runRound(accounts: accounts)
        rig.clock.advance(60)
        try rig.requestRetry("a")
        rig.clock.advance(1)
        #expect(await rig.restarted().runRound(accounts: accounts).attempted == ["a"])
        #expect(await rig.restarted().runRound(accounts: accounts).attempted.isEmpty)
        #expect(await rig.keychain.reads(of: F.slot("a")) == 2)
    }

    /// 요청은 앞선 거부가 원장에 남긴 유예를 넘긴다. 요청한 뒤에 다시 거부된 유예는 넘기지 않는다.
    @Test(arguments: [(-1, 1), (0, 1), (1, 0)] as [(Int64, Int)])
    func requestOverridesOnlyAnEarlierSuspension(failure: Int64, reads: Int) async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        try rig.writeLedger(["a": Self.suspended("a", untilMs: (Self.start + 600) * 1000, kind: "untrusted-access",
                                                 failureAt: Self.start * 1000 + failure)])
        try rig.requestRetry("a")
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(await rig.keychain.reads(of: F.slot("a")) == reads)
        #expect((round.state.accounts["a"]?.lastSuccess != nil) == (reads == 1))
    }

    /// 많이 밀린 계정이라도 요청한 계정은 흩지 않고 바로 시도한다.
    @Test func requestedAccountIsNotSpread() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1), "b": Self.freshBlob(2)], random: { $0.upperBound })
        let accounts = [Self.account("a"), Self.account("b")]
        _ = await rig.collector.runRound(accounts: accounts)
        rig.clock.advance(5000)
        try rig.requestRetry("a")
        let round = await rig.collector.runRound(accounts: accounts)
        #expect(round.attempted == ["a"])
        #expect(round.state.accounts["b"]?.nextAttemptAtEpoch == rig.clock.now + 300)
    }

    /// 기기 상태가 요청을 막는 동안의 요청은 남아 있다가 처음 허용된 회차가 답한다. 읽은 뒤에 막힌 시도도 답한 것이 아니다.
    @Test func requestWaitsWhileTheDeviceIsInactive() async throws {
        let calls = CollectReadCount()
        // 첫 회차가 시작과 요청 직전에 두 번 묻는다. 셋째는 둘째 회차의 시작이고, 넷째와 다섯째가 셋째 회차의 것이다.
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)], presence: { ![3, 5].contains(calls.next()) })
        let accounts = [Self.account("a")]
        _ = await rig.collector.runRound(accounts: accounts)
        rig.clock.advance(60)
        try rig.requestRetry("a")
        #expect(await rig.collector.runRound(accounts: accounts).attempted.isEmpty)
        _ = await rig.collector.runRound(accounts: accounts)
        #expect(rig.lines.suffix(2) == ["attempt a", "paused a"])
        #expect(await rig.usageRequests() == 1)
        #expect(await rig.collector.runRound(accounts: accounts).attempted == ["a"])
        #expect(await rig.usageRequests() == 2)
        #expect(await rig.collector.runRound(accounts: accounts).attempted.isEmpty)
    }

    /// 거부된 자격으로 멈춘 계정은 요청해도 다시 읽지 않는다.
    @Test func requestLeavesAStoppedAccountAlone() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        var entry = Self.rejectedEntry(3, stoppedBy: Self.freshBlob(1))
        entry.nextAttemptAtEpoch = Self.start + 600
        try Self.seed(entry, rig)
        try rig.requestRetry("a")
        #expect(await rig.collector.runRound(accounts: [Self.account("a")]).attempted.isEmpty)
        #expect(await rig.keychain.reads(of: F.slot("a")) == 0)
    }

    // MARK: - 조립

    /// 회차의 읽기는 읽기용 저장소로, 갱신 잠금 안의 읽기와 쓰기는 갱신용 저장소로 간다. 시계는 멈춰 있고 마감은
    /// 시험이 당기지 않으면 울리지 않는다. 무장한 길이가 맞으면 넘긴 시계와 마감이 갱신기까지 간 것이다.
    @Test func assemblyKeepsTheReadingAndRefreshStoresApart() async throws {
        let trash = FixtureTrash()
        let fixture = try UsageFixture(trash: trash)
        let configDir = try fixture.account("assembly", org: nil)
        let engine = EngineEnv(vaultRoot: fixture.environment.usageDirectory.appendingPathComponent("vault"),
                               runStateRoot: fixture.environment.usageDirectory, laneConfigRoots: [:])
        try VaultBootstrap.ensure(engine.vault)
        let slot = try #require(BorrowAssembly.slot(configDir: configDir, account: F.userName))
        let expired = F.liveBlob(access: F.accessCanary(1), refresh: F.refreshCanary(1), expiresAt: 1000)
        let reading = ScriptedBorrowKeychain(seed: [slot: expired])
        let refreshing = ScriptedBorrowKeychain(seed: [slot: expired])
        let transport = ScriptedHTTPTransport(replies: [Self.grantReply(), Self.usageReply()])
        let monotonic = CollectMonotonic()
        let arming = LoginTestDeadlineArming()
        let collection = UsageCollection.assemble(
            readingStore: reading, refreshStore: refreshing, access: CollectFixedAccess(verdict: .readable),
            keychainAccount: F.userName, usage: fixture.environment, engine: engine, credentialsSignal: .disabled,
            transport: transport, now: { Date(timeIntervalSince1970: TimeInterval(Self.start)) },
            monotonic: { monotonic.now }, deadlineArming: arming,
            presence: CollectionPresence(powerCapabilities: { CollectionPresence.graphicsCapability },
                                         screenLocked: { false }, runningLeases: { nil }),
            lifetimeRemaining: { nil })
        let round = await collection.collector.runRound(
            accounts: [BorrowPolicyFixture.account("assembly", configDir: configDir)])
        #expect(round.state.accounts["assembly"]?.lastReason == nil)
        #expect(round.state.accounts["assembly"]?.lastAttemptAtEpoch == Self.start)
        #expect(arming.armedDurations == [OAuthTokenRefresher.requestTimeout + OAuthTokenRefresher.requestGrace,
                                          OAuthTokenRefresher.holdLimit])
        #expect(await transport.requests(to: OAuthTokenRefresher.endpoint).count == 1)
        #expect(await reading.reads(of: slot) == 1)
        #expect(await reading.totalWriteAttempts == 0)
        #expect(await refreshing.reads(of: slot) > 0)
        #expect(await refreshing.totalWriteAttempts == 1)
        #expect(await Self.refreshToken(in: refreshing.peek(slot)) == F.refreshCanary(9))
        #expect(await reading.peek(slot) == expired)
    }

    /// 상주 에이전트의 긴 읽기 제한은 판정기와 수집기의 읽기 저장소에만 넘긴다. 저장소를 밖으로 꺼내지 않으므로
    /// 조립 문면에서 센다.
    @Test func onlyTheReadingStoresTakeTheAgentReadDeadline() throws {
        #expect(LoginJudges.agentReadDeadline == .seconds(5))
        let file = packageRootDirectory().appendingPathComponent("Sources/CCLaneKit/Refresh/LoginJudges.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        func count(_ needle: String) -> Int { text.components(separatedBy: needle).count - 1 }
        #expect(count("static let agentReadDeadline") == 1)
        #expect(count("readDeadline: agentReadDeadline") == 2)
        #expect(count("agentReadDeadline") == 3)
        #expect(count("SecurityCLIKeychain(") == 3)
        #expect(count("let refreshStore = SecurityCLIKeychain(environment: environment, runner: SecuritySpawn())") == 1)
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
        #expect(rig.signals.all == ["a"])
    }

    @Test func refreshMarkerStopsRefreshing() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply()], refreshDisabled: true)
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == .tokenExpired)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.keychain.peek(F.slot("a")) == Self.expiredBlob(1))
        #expect(rig.signals.all.isEmpty)
    }

    /// 첫 설치에서 표지를 만들지 못한 회차는 표지가 없어도 갱신하지 않고 사용량만 받는다.
    @Test func roundWithRefreshForcedOffSkipsTheRefreshButFetchesUsage() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1), "b": Self.freshBlob(2)])
        let round = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b")],
                                                 refreshForcedOff: true)
        #expect(round.state.accounts["a"]?.lastReason == .tokenExpired)
        #expect(round.state.accounts["b"]?.lastReason == nil)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.usageRequests() == 1)
        #expect(await rig.keychain.peek(F.slot("a")) == Self.expiredBlob(1))
    }

    // MARK: - 첫 설치의 갱신 중지

    private static func install(_ directory: URL, markerDirectory: URL? = nil) -> UsageCollectionInstall {
        UsageCollectionInstall(
            record: directory.appendingPathComponent("usage-collection-install.json"),
            marker: (markerDirectory ?? directory).appendingPathComponent("usage-refresh.disabled"),
            now: { Date(timeIntervalSince1970: TimeInterval(start)) })
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func firstInstallCreatesTheMarkerThenTheRecord() throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let install = Self.install(directory)
        #expect(install.prepare() == false)
        #expect(Self.exists(install.marker))
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf: install.record)) as? [String: Any]
        #expect(record?["schema"] as? String == UsageCollectionInstall.schema)
        #expect(record?["installed_at_epoch"] as? Int64 == Self.start)
    }

    /// 사람이 지운 표지는 설치 기록이 있는 한 다시 생기지 않는다 — 수집 상태 파일이 없거나 깨져도 같다.
    @Test func recordedInstallNeverRecreatesARemovedMarker() throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let install = Self.install(directory)
        _ = install.prepare()
        try FileManager.default.removeItem(at: install.marker)
        let stateFile = directory.appendingPathComponent(UsageCollectionStore.fileName)
        #expect(install.prepare() == false)
        #expect(!Self.exists(install.marker))
        try Data("{".utf8).write(to: stateFile)
        #expect(install.prepare() == false)
        #expect(!Self.exists(install.marker))
    }

    /// 기록이 있으면 남아 있는 표지도 그대로 둔다.
    @Test func recordedInstallLeavesAPresentMarkerAlone() throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let install = Self.install(directory)
        _ = install.prepare()
        try Data("kept".utf8).write(to: install.marker)
        #expect(install.prepare() == false)
        #expect(try Data(contentsOf: install.marker) == Data("kept".utf8))
    }

    /// 표지를 만들지 못하면 기록을 남기지 않고, 그 회차는 갱신을 끈다. 다음 회차가 다시 시도한다.
    @Test func uncreatableMarkerLeavesNoRecordAndForcesRefreshOff() throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let blocker = directory.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let install = Self.install(directory, markerDirectory: blocker)
        #expect(install.prepare() == true)
        #expect(!Self.exists(install.record))
        #expect(install.prepare() == true)
    }

    /// 남은 수명이 회차 상한보다 짧으면 새 갱신 요청을 시작하지 않는다. 사용량 요청은 그대로 한다.
    @Test func shortLifetimeStartsNoNewRefreshRequest() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1), "b": Self.freshBlob(2)])
        rig.lifetime.set(LoginFeedSchedule.collectionRoundLimit - .seconds(1))
        let round = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b")])
        #expect(round.state.accounts["a"]?.lastReason == .tokenExpired)
        #expect(round.state.accounts["b"]?.lastReason == nil)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.keychain.peek(F.slot("a")) == Self.expiredBlob(1))
    }

    @Test func lifetimeAtTheRoundLimitStillRefreshes() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()])
        rig.lifetime.set(LoginFeedSchedule.collectionRoundLimit)
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == nil)
        #expect(await rig.tokenRequests() == 1)
    }

    /// 수명 마감이 가까워도 이미 받은 grant 의 되쓰기는 마친다.
    @Test func shortLifetimeStillWritesAHeldGrant() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()])
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        _ = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(await rig.collector.pendingAccounts == ["a"])

        rig.lifetime.set(.seconds(1))
        rig.clock.advance(60)
        let second = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(second.state.accounts["a"]?.lastReason == nil)
        #expect(await rig.collector.pendingAccounts.isEmpty)
        #expect(await rig.tokenRequests() == 1)
        #expect(rig.signals.all == ["a"])
    }

    @Test(arguments: [UsageSlotOwner.other, .unknown])
    func unconfirmedSlotIsNotReadOrRefreshed(owner: UsageSlotOwner) async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1), "b": Self.expiredBlob(2)],
                          replies: [Self.grantReply(), Self.usageReply()],
                          owner: { $0.id == "a" ? owner : .own })
        let round = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b")])
        #expect(round.state.accounts["a"]?.lastReason == .credentialUnreadable)
        #expect(round.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + 300)
        #expect(round.state.accounts["b"]?.lastReason == nil)
        #expect(await rig.keychain.peek(F.slot("a")) == Self.expiredBlob(1))
        #expect(await rig.keychain.reads(of: F.slot("a")) == 0)
        #expect(await rig.lock.entries == [F.directory("b")])
        #expect(await rig.usageRequests() == 1)
        #expect(rig.signals.all == ["b"])
    }

    /// 슬롯에 살아 있는 자격이 들었어도 주인을 확인하지 못하면 사용량을 묻지 않는다 — 대여 중이면 그 자격은
    /// 기증자의 것이다. 마지막 성공 관측은 그대로 남고, 다음 시도는 고정 간격 뒤다.
    @Test(arguments: [UsageSlotOwner.other, .unknown])
    func unconfirmedOwnerSendsNoUsageRequestForALiveToken(owner: UsageSlotOwner) async throws {
        let reads = CollectReadCount()
        // 첫 회차는 판독 전과 사용량 요청 직전의 두 판정이 제 슬롯이다.
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)], owner: Self.scripted(reads) { $0 <= 2 ? .own : owner })
        let first = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(first.state.accounts["a"]?.lastSuccess?.observedAtEpoch == Self.start)
        let keychainReads = await rig.keychain.reads(of: F.slot("a"))

        for round in 1...2 {
            rig.clock.advance(round == 1 ? 600 : 300)
            let next = await rig.collector.runRound(accounts: [Self.account("a")])
            let entry = try #require(next.state.accounts["a"])
            #expect(entry.lastReason == .credentialUnreadable)
            #expect(entry.lastSuccess?.observedAtEpoch == Self.start)
            #expect(entry.nextAttemptAtEpoch == Self.start + 600 + 300 * Int64(round))
        }
        #expect(await rig.usageRequests() == 1)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.keychain.reads(of: F.slot("a")) == keychainReads)
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    /// 보류 블롭을 둔 계정의 슬롯이 남의 것이 되면 되쓰지 않고 보류를 지킨다.
    @Test func heldBlobIsKeptWhileTheSlotIsForeign() async throws {
        let reads = CollectReadCount()
        // 첫 회차는 판독 전·갱신 잠금 안·되쓰기 직전의 세 판정이 제 슬롯이다.
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()],
                          owner: Self.scripted(reads) { $0 <= 3 ? .own : .other })
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        _ = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(await rig.collector.pendingAccounts == ["a"])
        #expect(reads.count == 3)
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
        #expect(rig.signals.all.isEmpty)
    }

    /// 회차 시작 때는 제 슬롯이었으나 갱신 잠금 안에서 다시 판정하니 대여가 시작돼 있었다 — 요청도 되쓰기도 없다.
    @Test func borrowThatStartsDuringTheRoundStopsTheRefreshInsideTheLock() async throws {
        let reads = CollectReadCount()
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply()],
                          owner: Self.scripted(reads) { $0 == 1 ? .own : .other })
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == .tokenExpired)
        #expect(round.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + 300)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.lock.entries == [F.directory("a")])
        #expect(reads.count == 2)
    }

    /// 요청을 보낸 뒤 되쓰기 직전에 주인을 잃으면 받은 grant 를 보류로 들고, 주인이 돌아온 회차에 요청 없이 되쓴다.
    @Test func ownerLostBeforeWritebackKeepsTheGrant() async throws {
        let reads = CollectReadCount()
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()],
                          owner: Self.scripted(reads) { $0 == 3 ? .other : .own })
        let first = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(first.state.accounts["a"]?.lastReason == .tokenExpired)
        #expect(await rig.collector.pendingAccounts == ["a"])
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.keychain.peek(F.slot("a")) == Self.expiredBlob(1))
        #expect(rig.signals.all.isEmpty)

        rig.clock.advance(60)
        let second = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(second.state.accounts["a"]?.lastReason == nil)
        #expect(await rig.collector.pendingAccounts.isEmpty)
        #expect(await rig.tokenRequests() == 1)
        #expect(rig.signals.all == ["a"])
        let stored = try #require(await rig.keychain.peek(F.slot("a")))
        guard case .credential(let credential) = LoginRefreshCredential.read(stored) else {
            Issue.record("되써 넣은 자격을 읽지 못했다")
            return
        }
        #expect(credential.refresh.revealedRefreshToken == F.refreshCanary(9))
    }

    /// 회차 시작 때는 제 슬롯이었으나 살아 있는 토큰을 읽은 뒤 대여가 시작돼 있었다 — 읽은 토큰은 기증자의 것일 수
    /// 있으므로 사용량을 묻지 않고, 마지막 성공 관측을 지킨다.
    @Test func borrowThatStartsAfterTheKeychainReadSendsNoUsageRequest() async throws {
        let reads = CollectReadCount()
        // 첫 회차의 두 판정과 둘째 회차의 판독 전 판정이 제 슬롯이고, 둘째 회차의 사용량 요청 직전부터 남의 슬롯이다.
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)], owner: Self.scripted(reads) { $0 <= 3 ? .own : .other })
        let first = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(first.state.accounts["a"]?.lastSuccess?.observedAtEpoch == Self.start)
        #expect(reads.count == 2)

        rig.clock.advance(600)
        let second = await rig.collector.runRound(accounts: [Self.account("a")])
        let entry = try #require(second.state.accounts["a"])
        #expect(entry.lastReason == .credentialUnreadable)
        #expect(entry.lastSuccess?.observedAtEpoch == Self.start)
        #expect(entry.nextAttemptAtEpoch == Self.start + 600 + 300)
        #expect(reads.count == 4)
        #expect(await rig.usageRequests() == 1)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    /// 갱신을 마치고 잠금을 놓은 뒤 대여가 시작됐다 — 되써 넣은 토큰은 이 계정 것이지만 슬롯은 이미 기증자 자격일 수
    /// 있으므로 사용량을 묻지 않는다.
    @Test func borrowThatStartsAfterTheRefreshSendsNoUsageRequest() async throws {
        let reads = CollectReadCount()
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()],
                          owner: Self.scripted(reads) { $0 <= 3 ? .own : .other })
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        let entry = try #require(round.state.accounts["a"])
        #expect(entry.lastReason == .credentialUnreadable)
        #expect(entry.lastSuccess == nil)
        #expect(reads.count == 4)
        #expect(await rig.tokenRequests() == 1)
        #expect(await rig.usageRequests() == 0)
        #expect(await rig.collector.pendingAccounts.isEmpty)
        #expect(rig.signals.all == ["a"])
    }

    @Test func unwrittenRefreshIsHeldAndWrittenNextRoundWithoutARequest() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()])
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        let first = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(first.state.accounts["a"]?.lastReason == .refreshWriteFailed)
        #expect(await rig.collector.pendingAccounts == ["a"])
        #expect(rig.signals.all.isEmpty)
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
        #expect(rig.signals.all == ["a"])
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
        try rig.writeLedger(["a": Self.suspended("a", untilMs: (Self.start + 600) * 1000, kind: "untrusted-access")])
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

    /// 보류 블롭을 되쓰려다 키체인을 읽지 못하면 거부여도 300초 뒤를 적고 응답을 그대로 든다. 읽을 수 있게 되면
    /// 요청 없이 되쓴다.
    @Test func heldBlobSurvivesACredentialFailureAndRetriesSoon() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()])
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        _ = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(await rig.collector.pendingAccounts == ["a"])

        await rig.keychain.failReads(of: F.slot("a"), with: .securityCommandFailed(op: .read, exitCode: 36, stderr: ""))
        rig.clock.advance(60)
        let denied = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(denied.state.accounts["a"]?.lastReason == .refreshWriteFailed)
        #expect(denied.state.accounts["a"]?.lastFailureKind == .interactionNotAllowed)
        #expect(denied.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + 60 + 300)
        #expect(await rig.collector.pendingAccounts == ["a"])
        #expect(rig.lines.last == "failed refresh-write-failed a kind=interaction-not-allowed")

        await rig.keychain.failReads(of: F.slot("a"), with: nil)
        rig.clock.advance(60)
        let written = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(written.state.accounts["a"]?.lastReason == nil)
        #expect(await rig.collector.pendingAccounts.isEmpty)
        #expect(await rig.tokenRequests() == 1)
        #expect(await Self.refreshToken(in: rig.keychain.peek(F.slot("a"))) == F.refreshCanary(9))
    }

    /// 다른 프로세스가 갱신 잠금을 쥐고 있으면 토큰 만료로 남기고 연속 실패 수와 상관없이 고정 간격 뒤에 다시 본다.
    @Test func heldRefreshLockRetriesAtAFixedInterval() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply()], lockRefusal: .alreadyHeld)
        var expected = Self.start
        for _ in 1...3 {
            let round = await rig.collector.runRound(accounts: [Self.account("a")])
            expected += 300
            #expect(round.state.accounts["a"]?.lastReason == .tokenExpired)
            #expect(round.state.accounts["a"]?.nextAttemptAtEpoch == expected)
            rig.clock.advance(300)
        }
        #expect(await rig.tokenRequests() == 0)
    }

    /// 잠금을 만들지 못하면 갱신 실패로 남기고 연속 실패마다 간격을 두 배로 늘린다.
    @Test func uncreatableRefreshLockBacksOff() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply()], lockRefusal: .cannotCreate)
        let first = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(first.state.accounts["a"]?.lastReason == .refreshFailed)
        #expect(first.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + 300)
        rig.clock.advance(300)
        let second = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(second.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + 300 + 600)
        #expect(await rig.tokenRequests() == 0)
    }

    /// 보류 블롭을 둔 계정은 회차 상한이 뒤로 미루지 않도록 큐 앞에 선다.
    @Test func heldAccountGoesAheadOfTheQueue() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1), "b": Self.expiredBlob(2), "c": Self.freshBlob(3)],
                          replies: [Self.grantReply(), Self.usageReply()], concurrency: 1)
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        _ = await rig.collector.runRound(accounts: [Self.account("b")])
        #expect(await rig.collector.pendingAccounts == ["b"])

        let clock = rig.clock
        let past = Self.roundLimitSeconds + 1
        rig.onLine { line in if line == "attempt b" { clock.advance(past) } }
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
        let past = Self.roundLimitSeconds + 1
        rig.onLine { line in if line == "attempt a" { clock.advance(past) } }
        let round = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b"), Self.account("c")])
        #expect(round.attempted == ["a"])
        #expect(round.deferred == ["b", "c"])
        #expect(round.state.accounts["b"]?.nextAttemptAtEpoch == 0)
        #expect(round.state.accounts["b"]?.lastAttemptAtEpoch == nil)
        let next = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b"), Self.account("c")])
        #expect(next.attempted == ["b", "c"])
    }

    @Test func accountsJustInsideTheRoundLimitStillStart() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1), "b": Self.freshBlob(2)], concurrency: 1)
        let clock = rig.clock
        let inside = Self.roundLimitSeconds - 1
        rig.onLine { line in if line == "attempt a" { clock.advance(inside) } }
        let round = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b")])
        #expect(round.attempted == ["a", "b"])
        #expect(round.deferred.isEmpty)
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

    // MARK: - 기기 상태

    /// 잠들었거나 실행 없이 잠긴 기기에서는 토큰 요청도 사용량 요청도 보내지 않고, 시도도 로그도 남기지 않는다.
    @Test(arguments: [
        (0, false, ["a": 1]), (CollectionPresenceTests.darkWake, false, ["a": 1]),
        (CollectionPresenceTests.awake, true, ["a": 0]), (CollectionPresenceTests.awake, true, nil),
    ] as [(Int, Bool, [String: Int]?)])
    func inactiveDeviceSendsNothing(power: Int, locked: Bool, leases: [String: Int]?) async throws {
        let state = CollectionPresenceTests.presence(power, locked, leases)
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1), "b": Self.freshBlob(2)],
                          presence: { state.allowsRequests() })
        let round = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b")])
        #expect(round.attempted.isEmpty)
        #expect(await rig.transport.requests.isEmpty)
        #expect(rig.lines.isEmpty)
        for id in ["a", "b"] {
            #expect(round.state.accounts[id] == UsageCollectionEntry(configDir: F.directory(id)), "\(id)")
        }
    }

    /// 실행이 있는 잠금과, 잠기지 않은 채 화면만 꺼진 기기에서는 그대로 받는다.
    @Test(arguments: [(true, ["a": 1]), (false, [:])] as [(Bool, [String: Int])])
    func deviceInUseStillCollects(locked: Bool, leases: [String: Int]) async throws {
        let state = CollectionPresenceTests.presence(CollectionPresenceTests.awake, locked, leases)
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)], presence: { state.allowsRequests() })
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastSuccess != nil)
        #expect(await rig.usageRequests() == 1)
    }

    /// 회차를 연 뒤 기기가 잠들면 토큰 요청 직전이나 사용량 요청 직전에 멈춘다. 계정의 상태는 그대로다.
    @Test func deviceThatGoesInactiveMidRoundStopsBeforeTheNextRequest() async throws {
        let untouched = UsageCollectionEntry(configDir: F.directory("a"))
        // 판정은 회차 시작, 토큰 요청 직전, 사용량 요청 직전의 순서로 불린다.
        let cases: [(blob: Data, allowed: Int, tokens: Int, lines: [String])] = [
            (Self.expiredBlob(1), 1, 0, ["attempt a", "paused a"]),
            (Self.freshBlob(1), 1, 0, ["attempt a", "paused a"]),
            (Self.expiredBlob(1), 2, 1, ["attempt a", "refresh ok a", "paused a"]),
        ]
        for (blob, allowed, tokens, lines) in cases {
            let calls = CollectReadCount()
            let rig = try Rig(blobs: ["a": blob], replies: [Self.grantReply(), Self.usageReply()],
                              presence: { calls.next() <= allowed })
            let round = await rig.collector.runRound(accounts: [Self.account("a")])
            #expect(round.attempted == ["a"])
            #expect(round.state.accounts["a"] == untouched)
            #expect(await rig.tokenRequests() == tokens)
            #expect(await rig.usageRequests() == 0)
            #expect(await rig.keychain.totalWriteAttempts == tokens)
            #expect(await rig.collector.pendingAccounts.isEmpty)
            #expect(rig.lines == lines)
        }
    }

    /// 요청이 막힌 회차도 되쓰지 못한 갱신 블롭은 되쓴다. 회차 도중 기기가 깨어나도 그 회차는 요청하지 않는다.
    @Test func inactiveRoundWritesAHeldBlobWithoutRequests() async throws {
        let calls = CollectReadCount()
        // 첫 회차가 시작과 토큰 요청 직전에 두 번 묻고, 셋째가 둘째 회차의 시작이다.
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1), "b": Self.freshBlob(2)],
                          replies: [Self.grantReply(), Self.usageReply()], presence: { calls.next() != 3 })
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        let first = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(await rig.collector.pendingAccounts == ["a"])

        rig.clock.advance(60)
        let second = await rig.collector.runRound(accounts: [Self.account("a"), Self.account("b")])
        #expect(second.attempted == ["a"])
        #expect(second.state.accounts["a"] == first.state.accounts["a"])
        #expect(await rig.collector.pendingAccounts.isEmpty)
        #expect(await Self.refreshToken(in: rig.keychain.peek(F.slot("a"))) == F.refreshCanary(9))
        #expect(await rig.tokenRequests() == 1)
        #expect(await rig.usageRequests() == 0)
        #expect(rig.signals.all == ["a"])
        #expect(rig.lines.suffix(3) == ["attempt a", "refresh ok a", "paused a"])
    }

    // MARK: - 간격

    /// 성공 뒤의 간격은 600초와 1200초 사이의 무작위 값이다.
    @Test func successIntervalSpansTheRange() async throws {
        for (longest, expected) in [(false, 600), (true, 1200)] as [(Bool, Int64)] {
            let rig = try Rig(blobs: ["a": Self.freshBlob(1)],
                              random: { longest ? $0.upperBound : $0.lowerBound })
            let round = await rig.collector.runRound(accounts: [Self.account("a")])
            #expect(round.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + expected)
        }
    }

    /// 가장 긴 간격 뒤 일반 실패가 한 번 있어도 다음 성공까지 관측의 나이가 1800초를 넘지 않는다.
    @Test func oneFailureAfterTheLongestIntervalKeepsTheObservationFresh() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)],
                          replies: [Self.usageReply(), .transportFailed, Self.usageReply()],
                          random: { $0.upperBound })
        var state = await rig.collector.runRound(accounts: [Self.account("a")]).state
        for _ in 1...2 {
            let next = try #require(state.accounts["a"]?.nextAttemptAtEpoch)
            rig.clock.advance(next - rig.clock.now)
            state = await rig.collector.runRound(accounts: [Self.account("a")]).state
        }
        let succeeded = try #require(state.accounts["a"]?.lastSuccess?.observedAtEpoch)
        #expect(await rig.usageRequests() == 3)
        #expect(succeeded - Self.start <= 1800)
    }

    /// 요청이 막힌 동안 다음 시각은 그대로 있고, 처음 허용된 회차에서 밀린 계정을 0~300초에 흩는다.
    @Test func overdueAccountsAreSpreadWhenTheDeviceReturns() async throws {
        let draws = CollectReadCount()
        let rig = try Rig(blobs: ["a": Self.freshBlob(1), "b": Self.freshBlob(2)], random: { range in
            guard range == UsageCollectionSchedule.spreadRange else { return range.lowerBound }
            return draws.next() == 1 ? range.lowerBound : range.upperBound
        })
        let accounts = [Self.account("a"), Self.account("b")]
        let before = await rig.collector.runRound(accounts: accounts).state
        rig.active.set(false)
        for _ in 1...3 {
            rig.clock.advance(1000)
            #expect(await rig.collector.runRound(accounts: accounts).state == before)
        }
        #expect(draws.count == 0)

        rig.active.set(true)
        rig.clock.advance(60)
        let back = rig.clock.now
        let spread = await rig.collector.runRound(accounts: accounts)
        #expect(spread.attempted.isEmpty)
        #expect(Set(spread.state.accounts.values.map(\.nextAttemptAtEpoch)) == [back, back + 300])
        #expect(spread.state.accounts.values.allSatisfy { $0.lastAttemptAtEpoch == Self.start })
        #expect(await rig.usageRequests() == 2)

        rig.clock.advance(60)
        #expect(await rig.collector.runRound(accounts: accounts).attempted.count == 1)
        rig.clock.advance(240)
        #expect(await rig.collector.runRound(accounts: accounts).attempted.count == 1)
        #expect(draws.count == 2)
    }

    /// 180초까지 밀린 계정은 바로 시도하고, 그보다 더 밀리면 다시 잡는다.
    @Test(arguments: [(180, ["a"]), (181, [])] as [(Int64, [String])])
    func overdueLimitIsThreeMinutes(late: Int64, attempted: [String]) async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)])
        _ = await rig.collector.runRound(accounts: [Self.account("a")])
        rig.clock.advance(600 + late)
        #expect(await rig.collector.runRound(accounts: [Self.account("a")]).attempted == attempted)
    }

    /// 실패 종류가 없는 읽기 실패는 파일에서 읽을 때 다음 시도가 앞당겨진다. 그래도 한 번 흩은 시각은 지켜지고 그때
    /// 시도한다.
    @Test func spreadAccountWithoutAFailureKindIsStillAttempted() async throws {
        let reads = CollectReadCount()
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)], owner: Self.scripted(reads) { $0 == 1 ? .unknown : .own },
                          random: { $0.upperBound })
        let accounts = [Self.account("a")]
        let failed = await rig.collector.runRound(accounts: accounts)
        #expect(failed.state.accounts["a"]?.lastReason == .credentialUnreadable)
        #expect(failed.state.accounts["a"]?.lastFailureKind == nil)

        rig.clock.advance(300 + 181)
        let back = rig.clock.now
        for gap in [0, 60, 239] as [Int64] {
            rig.clock.advance(gap)
            let waiting = await rig.collector.runRound(accounts: accounts)
            #expect(waiting.attempted.isEmpty)
            #expect(waiting.state.accounts["a"]?.nextAttemptAtEpoch == back + 300)
        }
        rig.clock.advance(1)
        let round = await rig.collector.runRound(accounts: accounts)
        #expect(round.attempted == ["a"])
        #expect(round.state.accounts["a"]?.lastSuccess?.observedAtEpoch == back + 300)
    }

    /// 회차의 시간 상한에 닿아 넘긴 계정은 180초 넘게 밀렸어도 이어지는 회차에서 바로 시도한다. 그 회차가 한참 뒤에야
    /// 열렸으면 다른 계정처럼 흩는다.
    @Test(arguments: [(60, ["b"]), (181, [])] as [(Int64, [String])])
    func handedOverAccountIsTriedInTheNextRound(gap: Int64, attempted: [String]) async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1), "b": Self.freshBlob(2)], concurrency: 1)
        let accounts = [Self.account("a"), Self.account("b")]
        _ = await rig.collector.runRound(accounts: accounts)
        let clock = rig.clock
        let past = Self.roundLimitSeconds + 1
        rig.onLine { line in if line == "attempt a" { clock.advance(past) } }
        rig.clock.advance(600)
        #expect(await rig.collector.runRound(accounts: accounts).deferred == ["b"])
        rig.clock.advance(gap)
        #expect(await rig.collector.runRound(accounts: accounts).attempted == attempted)
    }

    // MARK: - 거부와 멈춤

    static func refusal(_ status: Int) -> OAuthHTTPReply {
        .response(status: status, retryAfter: nil, body: Data("{\"error\":\"body-canary\"}".utf8))
    }

    /// 거부가 `rejections` 번 이어진 계정의 항목. `stoppedBy` 가 있으면 그 블롭의 자격으로 멈췄다.
    static func rejectedEntry(_ rejections: Int, stoppedBy blob: Data? = nil) -> UsageCollectionEntry {
        UsageCollectionEntry(configDir: F.directory("a"), lastAttemptAtEpoch: start - 300, lastReason: .unauthorized,
                             nextAttemptAtEpoch: start, consecutiveFailures: rejections, authRejections: rejections,
                             stoppedAtEpoch: blob == nil ? nil : start - 300,
                             stoppedCredential: blob.map { LoginRefreshCredential.fingerprint(of: $0) })
    }

    static func seed(_ entry: UsageCollectionEntry, _ rig: Rig) throws {
        try UsageCollectionStore.write(UsageCollectionState(accounts: ["a": entry]), to: rig.stateFile)
    }

    /// 사용량 요청과 토큰 갱신의 거부를 합쳐 세 번이면 멈춘다. 그 뒤 같은 자격이면 만료됐어도, 수집기가 다시 떠도,
    /// 한참 뒤에도 요청하지 않으며 다음에 볼 시각만 옮긴다. 자격이 바뀌면 그 회차에 다시 받는다.
    @Test func threeRejectionsStopTheAccountUntilTheCredentialChanges() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1)],
                          replies: [Self.refusal(400), Self.refusal(403), Self.usageReply()],
                          routes: ["Bearer " + F.accessCanary(1): [Self.refusal(401)]])
        let accounts = [Self.account("a")]
        let first = await rig.collector.runRound(accounts: accounts)
        #expect(first.state.accounts["a"]?.lastReason == .unauthorized)
        #expect(first.state.accounts["a"]?.authRejections == 1)

        await rig.keychain.plant(Self.expiredBlob(1), in: F.slot("a"))
        rig.clock.advance(300)
        let second = await rig.collector.runRound(accounts: accounts)
        #expect(second.state.accounts["a"]?.lastReason == .refreshFailed)
        #expect(second.state.accounts["a"]?.authRejections == 2)
        #expect(second.state.accounts["a"]?.isStopped == false)

        rig.clock.advance(600)
        let stoppedAt = rig.clock.now
        let third = await rig.collector.runRound(accounts: accounts)
        var entry = try #require(third.state.accounts["a"])
        #expect(entry.stoppedAtEpoch == stoppedAt)
        #expect(entry.stoppedCredential == LoginRefreshCredential.fingerprint(of: Self.expiredBlob(1)))
        #expect(entry.lastReason == .refreshFailed)
        #expect(entry.nextAttemptAtEpoch == stoppedAt + 300)
        #expect(rig.lines == ["attempt a", "failed unauthorized a",
                              "attempt a", "refresh rejected 400 a", "failed refresh-failed a",
                              "attempt a", "refresh rejected 403 a", "failed refresh-failed a"])

        for (collector, gap) in [(rig.collector, 300), (rig.restarted(), 300), (rig.collector, 4000)]
            as [(UsageCollector, Int64)] {
            rig.clock.advance(gap)
            let round = await collector.runRound(accounts: accounts)
            #expect(round.attempted == ["a"])
            entry.nextAttemptAtEpoch = rig.clock.now + 300
            #expect(round.state.accounts["a"] == entry)
        }
        #expect(await rig.transport.requests.count == 3)

        await rig.keychain.plant(Self.liveBlob(2, until: rig.clock.now + 7200), in: F.slot("a"))
        rig.clock.advance(300)
        let resumed = await rig.collector.runRound(accounts: accounts)
        #expect(resumed.state.accounts["a"] == UsageCollectionEntry(
            configDir: F.directory("a"), lastSuccess: resumed.state.accounts["a"]?.lastSuccess,
            lastAttemptAtEpoch: rig.clock.now, nextAttemptAtEpoch: rig.clock.now + 600))
        #expect(resumed.state.accounts["a"]?.lastSuccess?.observedAtEpoch == rig.clock.now)
        #expect(rig.lines.allSatisfy { !$0.contains("body-canary") })
    }

    static func liveBlob(_ index: Int, until epoch: Int64) -> Data {
        F.liveBlob(access: F.accessCanary(index), refresh: F.refreshCanary(index), expiresAt: epoch * 1000)
    }

    /// 자격을 읽지 못했거나 항목이 없거나 주인을 모르면 자격이 바뀐 것이 아니다. 사유와 멈춤을 그대로 둔다.
    @Test func stopSurvivesAttemptsThatCannotSeeTheCredential() async throws {
        let stopped = Self.rejectedEntry(3, stoppedBy: Self.freshBlob(1))
        let cases: [(blob: Data?, owner: UsageSlotOwner, next: Int64)] = [
            (nil, .own, 300), (Data("{\"claudeAiOauth\":7}".utf8), .own, 1800), (Self.freshBlob(2), .unknown, 300),
        ]
        for (blob, owner, next) in cases {
            let rig = try Rig(blobs: blob.map { ["a": $0] } ?? [:], owner: { _ in owner })
            try Self.seed(stopped, rig)
            let round = await rig.collector.runRound(accounts: [Self.account("a")])
            var expected = stopped
            expected.nextAttemptAtEpoch = Self.start + next
            #expect(round.state.accounts["a"] == expected)
            #expect(await rig.transport.requests.isEmpty)
        }
    }

    /// 멈춘 계정의 자격을 읽지 못하면 실패 종류에 맞는 간격 뒤에 다시 본다. 판독 유예 중이면 유예의 끝까지 읽지 않는다.
    @Test func stoppedAccountWaitsByTheKindOfReadFailure() async throws {
        let stopped = Self.rejectedEntry(3, stoppedBy: Self.freshBlob(1))
        func next(_ rig: Rig) async throws -> Int64 {
            try Self.seed(stopped, rig)
            let round = await rig.collector.runRound(accounts: [Self.account("a")])
            var entry = try #require(round.state.accounts["a"])
            let next = entry.nextAttemptAtEpoch
            entry.nextAttemptAtEpoch = stopped.nextAttemptAtEpoch
            #expect(entry == stopped)
            #expect(rig.lines == ["attempt a"])
            return next - Self.start
        }
        let slow = try Rig(blobs: ["a": Self.freshBlob(2)])
        await slow.keychain.failReads(of: F.slot("a"), with: .timedOut(op: .read, budget: .seconds(5)))
        #expect(try await next(slow) == 300)
        let denied = try Rig(blobs: ["a": Self.freshBlob(2)],
                             access: CollectFixedAccess(verdict: .wouldPrompt(.decryptUntrusted)))
        #expect(try await next(denied) == 3600)
        let suspended = try Rig(blobs: ["a": Self.freshBlob(2)])
        try suspended.writeLedger(["a": Self.suspended("a", untilMs: (Self.start + 700) * 1000,
                                                       kind: "untrusted-access")])
        #expect(try await next(suspended) == 700)
        #expect(await suspended.keychain.reads(of: F.slot("a")) == 0)
    }

    /// 자격이 바뀌어 다시 요청했으면 그 요청이 실패해도 멈춤과 거부 수가 지워지고 실패는 처음부터 센다.
    @Test func resumedAttemptThatFailsIsNoLongerStopped() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(2)], replies: [.transportFailed])
        try Self.seed(Self.rejectedEntry(3, stoppedBy: Self.freshBlob(1)), rig)
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"] == UsageCollectionEntry(
            configDir: F.directory("a"), lastAttemptAtEpoch: Self.start, lastReason: .networkError,
            nextAttemptAtEpoch: Self.start + 300, consecutiveFailures: 1))
    }

    /// 자격이 바뀐 것을 보았어도 기기가 잠들어 요청하지 못했으면 멈춤을 그대로 둔다.
    @Test func resumeWaitsWhileTheDeviceIsInactive() async throws {
        let calls = CollectReadCount()
        let rig = try Rig(blobs: ["a": Self.freshBlob(2)], presence: { calls.next() == 1 })
        let stopped = Self.rejectedEntry(3, stoppedBy: Self.freshBlob(1))
        try Self.seed(stopped, rig)
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"] == stopped)
        #expect(await rig.transport.requests.isEmpty)
    }

    /// 잠금 안에서 다시 읽은 새 토큰이 거부돼 멈추면 처음 읽은 만료 토큰이 아니라 그 토큰의 지문으로 멈춘다.
    @Test func stopRemembersTheCredentialThatWasActuallyRejected() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.refusal(401)])
        try Self.seed(Self.rejectedEntry(2), rig)
        await rig.keychain.onRead(F.slot("a"), occurrence: 2,
                                  ScriptedBorrowKeychain.ReadHook(plant: [F.slot("a"): Self.freshBlob(2)]))
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(await rig.tokenRequests() == 0)
        #expect(round.state.accounts["a"]?.stoppedCredential == LoginRefreshCredential.fingerprint(of: Self.freshBlob(2)))

        rig.clock.advance(300)
        let next = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(next.state.accounts["a"]?.isStopped == true)
        #expect(await rig.usageRequests() == 1)
    }

    /// 멈춘 계정도 되쓰지 못한 갱신 블롭이 있으면 되쓰기부터 하고, 바뀐 자격으로 다시 받는다.
    @Test func stoppedAccountStillWritesAHeldBlobFirst() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()])
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        _ = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(await rig.collector.pendingAccounts == ["a"])
        try Self.seed(Self.rejectedEntry(3, stoppedBy: Self.expiredBlob(1)), rig)

        rig.clock.advance(60)
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(await rig.collector.pendingAccounts.isEmpty)
        #expect(await Self.refreshToken(in: rig.keychain.peek(F.slot("a"))) == F.refreshCanary(9))
        #expect(round.state.accounts["a"]?.isStopped == false)
        #expect(round.state.accounts["a"]?.lastSuccess != nil)
        #expect(await rig.tokenRequests() == 1)
    }

    /// 자격 거부가 아닌 실패는 거부 수를 늘리지도 지우지도 않는다. 성공은 지운다.
    @Test func onlyRejectionsCountAndOnlySuccessClears() async throws {
        let cases: [(blob: Data, reply: OAuthHTTPReply, rejections: Int)] = [
            (Self.freshBlob(1), Self.refusal(429), 2), (Self.freshBlob(1), Self.refusal(500), 2),
            (Self.freshBlob(1), .transportFailed, 2), (Self.expiredBlob(1), Self.refusal(429), 2),
            (Self.expiredBlob(1), Self.refusal(503), 2), (Self.expiredBlob(1), .transportFailed, 2),
            (Self.freshBlob(1), Self.usageReply(), 0), (Self.freshBlob(1), Self.refusal(403), 3),
        ]
        for (blob, reply, rejections) in cases {
            let rig = try Rig(blobs: ["a": blob], replies: [reply])
            try Self.seed(Self.rejectedEntry(2), rig)
            let round = await rig.collector.runRound(accounts: [Self.account("a")])
            #expect(round.state.accounts["a"]?.authRejections == rejections, "\(reply)")
            #expect(round.state.accounts["a"]?.isStopped == (rejections == 3), "\(reply)")
            #expect(rig.lines.allSatisfy { !$0.contains("body-canary") })
        }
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

    // MARK: - 자격의 주인

    static func borrowRecord(phase: BorrowPhase, lane: String, donor: String? = nil,
                             share: Bool = false) -> BorrowRecord {
        BorrowRecord(phase: phase, laneConfigDir: lane,
                     donor: donor.map { BorrowRecordDonor(id: "donor", configDir: $0, group: []) },
                     triggerWindow: nil, homeWindows: .unknown, home: nil, sinceEpoch: 0, nonce: "n",
                     writtenAtEpoch: 0, notBeforeEpoch: nil, attempt: 0, share: share)
    }

    static func backup(target: String, after: Int64, restored: Int64? = nil) throws -> RebindBackup {
        RebindBackup(lane: .cc, previousSlug: try #require(AccountSlug("p")), targetSlug: try #require(AccountSlug(target)),
                     generationBefore: after - 1, generationAfter: after, snapshot: AccountSnapshot(),
                     restoredGeneration: restored)
    }

    static let laneRoots = ["cc": URL(fileURLWithPath: "/lanes/cc"), "other": URL(fileURLWithPath: "/lanes/other")]

    static func laneAccount(_ id: String, _ dir: String) -> InventoryAccount {
        BorrowPolicyFixture.account(id, configDir: dir)
    }

    @Test func laneLinkMatchesTheLaneRootsAndTheBorrowLane() {
        func link(_ configDir: String, borrowing lane: String?, roots: [String: URL] = Self.laneRoots) -> UsageLaneLink? {
            let record = lane.map { BorrowRecordRead.valid(Self.borrowRecord(phase: .borrowed(.steady), lane: $0)) }
            return UsageLaneLink.link(configDir: configDir, borrowRecord: record ?? .absent, laneConfigRoots: roots)
        }
        #expect(link("/acct/x", borrowing: "/lanes/other") == nil)
        #expect(link("/lanes/cc", borrowing: "/lanes/other") == UsageLaneLink(lane: .cc, borrowLane: false))
        #expect(link("/lanes/cc", borrowing: "/lanes/cc") == UsageLaneLink(lane: .cc, borrowLane: true))
        // 이름을 모르는 레인의 디렉터리는 대여 레인일 때만 걸린다.
        #expect(link("/lanes/other", borrowing: "/lanes/other") == UsageLaneLink(lane: nil, borrowLane: true))
        #expect(link("/lanes/other", borrowing: nil) == nil)
        #expect(link("/lanes/cc", borrowing: "/lanes/cc", roots: [:]) == UsageLaneLink(lane: nil, borrowLane: true))
        #expect(link("/lanes/cc", borrowing: nil, roots: [:]) == nil)
    }

    /// 대여 레인 슬롯의 주인은 대여 단계로 정한다. 모든 단계를 빠짐없이 가른다.
    @Test func borrowPhaseDecidesTheBorrowLaneOwner() {
        let own: Set<BorrowPhase> = [.none, .intent(.admit), .intent(.park), .returning(.settle), .returning(.publish)]
        let unknown: Set<BorrowPhase> = [.intent(.inject), .returning(.writeback), .returning(.reinject)]
        for phase in BorrowPhase.allPhases {
            let expected: UsageSlotOwner = own.contains(phase) ? .own : unknown.contains(phase) ? .unknown : .other
            #expect(UsageSlotRecords.owner(during: phase) == expected, "\(phase)")
        }
        #expect(UsageSlotRecords.owner(during: .intent(.empty)) == .other)
        for borrowed in BorrowPhase.Borrowed.allCases {
            #expect(UsageSlotRecords.owner(during: .borrowed(borrowed)) == .other)
        }
    }

    @Test func corruptBorrowRecordLeavesEverySlotUnknown() {
        let records = UsageSlotRecords(borrow: .corrupt, pool: .absent, backups: [:])
        #expect(records.owner(of: Self.laneAccount("x", "/acct/x"), laneConfigRoots: Self.laneRoots) == .unknown)
        #expect(records.owner(of: Self.laneAccount("a", "/lanes/cc"), laneConfigRoots: Self.laneRoots) == .unknown)
    }

    /// 레인에 걸리지 않은 계정은 대여 기록의 기증자가 아니면 차용 중에도 그 계정 것이다.
    @Test func accountOffTheLanesOwnsItsSlot() {
        let borrowing = BorrowRecordRead.valid(Self.borrowRecord(phase: .borrowed(.steady), lane: "/lanes/cc",
                                                                 donor: "/acct/donor"))
        let records = UsageSlotRecords(borrow: borrowing, pool: .unreadable, backups: [.cc: .unreadable])
        #expect(records.owner(of: Self.laneAccount("x", "/acct/x"), laneConfigRoots: Self.laneRoots) == .own)
    }

    /// 비공유 차용 동안 기증자 자격은 대여 기록의 레인 슬롯에 든다 — 기증자는 그 레인 슬롯으로, 레인에 걸린 홈
    /// 계정은 다른 계정 것으로 판정한다.
    @Test func nonShareBorrowAttributesTheLaneSlotToTheDonor() throws {
        let home = Self.laneAccount("a", "/lanes/cc")
        let donor = Self.laneAccount("donor", "/acct/donor")
        let bound = UsagePoolRead.file(PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: "a", generation: 4)]))
        func owner(_ account: InventoryAccount, _ phase: BorrowPhase, share: Bool = false,
                   donorDir: String = "/acct/donor", pool: UsagePoolRead? = nil,
                   backup: RebindBackup.Read = .absent) -> UsageSlotOwner {
            let record = Self.borrowRecord(phase: phase, lane: "/lanes/cc", donor: donorDir, share: share)
            return UsageSlotRecords(borrow: .valid(record), pool: pool ?? bound, backups: [.cc: backup])
                .owner(of: account, laneConfigRoots: Self.laneRoots)
        }
        for step in [BorrowPhase.Borrowed.settle, .steady, .convert] {
            #expect(owner(donor, .borrowed(step)) == .donorLane(configDir: "/lanes/cc"), "\(step)")
            #expect(owner(home, .borrowed(step)) == .other, "\(step)")
        }
        // 공유 차용은 기증자 슬롯을 비우지 않는다.
        #expect(owner(donor, .borrowed(.steady), share: true) == .own)
        #expect(owner(donor, .borrowed(.shared), share: true) == .own)
        #expect(owner(donor, .borrowed(.shared)) == .own)
        // 넣기 전과 되돌리는 동안의 기증자는 레인에 걸리지 않은 계정이다.
        for phase in BorrowPhase.allPhases {
            if case .borrowed = phase { continue }
            #expect(owner(donor, phase) == .own, "\(phase)")
        }
        // 기증자 디렉터리가 어긋나거나 레인의 재결속이 주인을 정하지 못하면 확인 불가다.
        #expect(owner(donor, .borrowed(.steady), donorDir: "/acct/elsewhere") == .unknown)
        #expect(owner(donor, .borrowed(.steady), pool: .unreadable) == .unknown)
        #expect(owner(donor, .borrowed(.steady), backup: .unreadable) == .unknown)
        #expect(owner(donor, .borrowed(.steady), backup: .valid(try Self.backup(target: "a", after: 5))) == .unknown)
        #expect(owner(donor, .borrowed(.steady), backup: .valid(try Self.backup(target: "a", after: 4)))
                == .donorLane(configDir: "/lanes/cc"))
    }

    // MARK: - 기증자 레인 시도

    static let laneSlotOwner = UsageSlotOwner.donorLane(configDir: F.directory("lane"))

    /// 비공유 차용의 기증자는 레인 슬롯의 살아 있는 토큰으로 사용량만 받는다 — 갱신 요청·되쓰기·자격 파일 신호가
    /// 없고, 비어 있는 자기 슬롯은 읽지 않으며, 관측은 기증자 id 의 성공으로 실린다.
    @Test func donorOnTheLaneSlotFetchesUsageOnly() async throws {
        let rig = try Rig(blobs: ["lane": Self.freshBlob(1)], replies: [Self.usageReply(30, 40)],
                          owner: { $0.id == "donor" ? Self.laneSlotOwner : .own })
        let round = await rig.collector.runRound(accounts: [Self.account("donor")])
        let entry = try #require(round.state.accounts["donor"])
        #expect(entry.lastReason == nil)
        #expect(entry.nextAttemptAtEpoch == Self.start + 600)
        #expect(entry.lastSuccess == UsageCollectionSuccess(
            fiveHour: UsageCollectionWindow(utilization: 0.3, resetsAtEpoch: nil),
            sevenDay: UsageCollectionWindow(utilization: 0.4, resetsAtEpoch: nil), observedAtEpoch: Self.start))
        let usage = await rig.transport.requests(to: OAuthUsageClient.endpoint)
        #expect(usage.count == 1)
        #expect(usage.first?.value(forHTTPHeaderField: "Authorization") == "Bearer " + F.accessCanary(1))
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.keychain.reads(of: F.slot("donor")) == 0)
        #expect(await rig.lock.entries.isEmpty)
        #expect(rig.signals.all.isEmpty)
    }

    /// 레인 슬롯의 토큰이 만료됐으면 갱신하지 않고 요청 없이 토큰 만료로 남긴다 — 레인 슬롯의 갱신은 대여 장치 몫이다.
    @Test func expiredLaneSlotTokenIsNotRefreshedForTheDonor() async throws {
        let rig = try Rig(blobs: ["lane": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()],
                          owner: { $0.id == "donor" ? Self.laneSlotOwner : .own })
        let round = await rig.collector.runRound(accounts: [Self.account("donor")])
        #expect(round.state.accounts["donor"]?.lastReason == .tokenExpired)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.usageRequests() == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.keychain.peek(F.slot("lane")) == Self.expiredBlob(1))
        #expect(await rig.lock.entries.isEmpty)
        #expect(rig.signals.all.isEmpty)
    }

    /// 요청 직전 다시 판정한 주인이 같은 레인의 기증자가 아니면(단계·공유·기증자가 바뀜, 기록 판독 불가) 사용량을
    /// 묻지 않고 확인 불가로 남겨 고정 간격 뒤에 다시 본다.
    @Test(arguments: [UsageSlotOwner.own, .other, .unknown, .donorLane(configDir: F.directory("elsewhere"))])
    func donorLaneJudgmentChangedBeforeTheRequestSendsNothing(recheck: UsageSlotOwner) async throws {
        let reads = CollectReadCount()
        let rig = try Rig(blobs: ["lane": Self.freshBlob(1)],
                          owner: Self.scripted(reads) { $0 == 1 ? Self.laneSlotOwner : recheck })
        let round = await rig.collector.runRound(accounts: [Self.account("donor")])
        let entry = try #require(round.state.accounts["donor"])
        #expect(entry.lastReason == .credentialUnreadable)
        #expect(entry.nextAttemptAtEpoch == Self.start + 300)
        #expect(entry.lastSuccess == nil)
        #expect(reads.count == 2)
        #expect(await rig.usageRequests() == 0)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    @Test func laneBindingDecidesTheLaneOwner() throws {
        let account = Self.laneAccount("a", "/lanes/cc")
        func owner(_ pool: UsagePoolRead, _ backup: RebindBackup.Read = .absent) -> UsageSlotOwner {
            UsageSlotRecords(borrow: .absent, pool: pool, backups: [.cc: backup])
                .owner(of: account, laneConfigRoots: Self.laneRoots)
        }
        let boundToA = PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: "a", generation: 4)])
        let boundToB = PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: "b", generation: 4)])
        #expect(owner(.absent) == .own)
        #expect(owner(.file(PoolFile())) == .own)
        #expect(owner(.file(boundToA)) == .own)
        #expect(owner(.file(boundToB)) == .parked)
        #expect(owner(.unreadable) == .unknown)
        #expect(owner(.file(boundToA), .unreadable) == .unknown)

        // 레인당 마지막 재결속의 백업은 늘 남는다. 끝난 재결속의 백업은 바인딩을 따르고, 끝나지 않은 것만 확인 불가다.
        #expect(owner(.file(boundToA), .valid(try Self.backup(target: "a", after: 4))) == .own)
        #expect(owner(.file(boundToB), .valid(try Self.backup(target: "b", after: 4))) == .parked)
        #expect(owner(.file(boundToA), .valid(try Self.backup(target: "b", after: 9, restored: 10))) == .own)
        #expect(owner(.file(boundToA), .valid(try Self.backup(target: "a", after: 5))) == .unknown)
        #expect(owner(.file(boundToA), .valid(try Self.backup(target: "b", after: 4))) == .unknown)
        #expect(owner(.absent, .valid(try Self.backup(target: "a", after: 4))) == .unknown)
    }

    @Test func borrowLaneFollowsThePhaseAfterTheBinding() {
        let account = Self.laneAccount("a", "/lanes/cc")
        let pool = UsagePoolRead.file(PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: "a", generation: 1)]))
        for phase in BorrowPhase.allPhases {
            let records = UsageSlotRecords(borrow: .valid(Self.borrowRecord(phase: phase, lane: "/lanes/cc")),
                                           pool: pool, backups: [:])
            #expect(records.owner(of: account, laneConfigRoots: Self.laneRoots)
                    == UsageSlotRecords.owner(during: phase), "\(phase)")
        }
        // 바인딩이 이미 다른 계정이면 이 계정은 파킹이다.
        let other = UsageSlotRecords(borrow: .valid(Self.borrowRecord(phase: .none, lane: "/lanes/cc")),
                                     pool: .file(PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: "b",
                                                                                      generation: 1)])),
                                     backups: [:])
        #expect(other.owner(of: account, laneConfigRoots: Self.laneRoots) == .parked)
    }

    /// 대여 기록의 홈 계정은 바인딩보다 대여 단계를 먼저 본다. 차용 중 바인딩은 기증자를 가리키므로 바인딩만
    /// 보면 되돌린 뒤의 단계까지 파킹으로 읽는다. 파킹하기 전 단계만 바인딩을 따른다.
    @Test func borrowedHomeAccountIsParkedByThePhase() {
        let home = Self.laneAccount("a", "/lanes/cc")
        func owner(_ phase: BorrowPhase, boundTo slug: String, share: Bool = false) -> UsageSlotOwner {
            var record = Self.borrowRecord(phase: phase, lane: "/lanes/cc", donor: "/acct/donor", share: share)
            record.home = "a"
            let pool = UsagePoolRead.file(PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: slug, generation: 4)]))
            return UsageSlotRecords(borrow: .valid(record), pool: pool, backups: [:])
                .owner(of: home, laneConfigRoots: Self.laneRoots)
        }
        let beforeParking: Set<BorrowPhase> = [.none, .intent(.admit), .intent(.park)]
        let moving: Set<BorrowPhase> = [.intent(.inject), .intent(.empty), .returning(.reinject)]
        let returned: Set<BorrowPhase> = [.returning(.settle), .returning(.publish)]
        for phase in BorrowPhase.allPhases {
            if beforeParking.contains(phase) {
                #expect(owner(phase, boundTo: "a") == .own, "\(phase)")
                #expect(owner(phase, boundTo: "donor") == .parked, "\(phase)")
                continue
            }
            let expected: UsageSlotOwner = moving.contains(phase) ? .unknown : returned.contains(phase) ? .own : .parked
            #expect(owner(phase, boundTo: "a") == expected, "\(phase)")
            #expect(owner(phase, boundTo: "donor") == expected, "\(phase)")
        }
        #expect(owner(.borrowed(.shared), boundTo: "donor", share: true) == .parked)
    }

    /// 다른 계정이 홈인 차용 중에 레인에 걸린 계정은 바인딩을 따른다. 바인딩이 자기면 그 계정 것이고 다른
    /// 계정이면 파킹이다.
    @Test func laneAccountOutsideTheBorrowFollowsTheBinding() {
        func owner(boundTo slug: String) -> UsageSlotOwner {
            var record = Self.borrowRecord(phase: .borrowed(.steady), lane: "/lanes/cc", donor: "/acct/donor")
            record.home = "r1"
            let pool = UsagePoolRead.file(PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: slug, generation: 4)]))
            return UsageSlotRecords(borrow: .valid(record), pool: pool, backups: [:])
                .owner(of: Self.laneAccount("a", "/lanes/cc"), laneConfigRoots: Self.laneRoots)
        }
        #expect(owner(boundTo: "a") == .own)
        #expect(owner(boundTo: "donor") == .parked)
    }

    /// 금고 슬롯 이름을 만들 수 없는 id 는 파킹 자리를 알 수 없어 확인 불가다.
    @Test func parkedAccountWithoutAVaultNameIsUnknown() {
        let account = Self.laneAccount("../a", "/lanes/cc")
        #expect(AccountSlug(account.id) == nil)
        let bound = UsagePoolRead.file(PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: "b", generation: 4)]))
        #expect(UsageSlotRecords(borrow: .absent, pool: bound, backups: [:])
            .owner(of: account, laneConfigRoots: Self.laneRoots) == .unknown)
        var record = Self.borrowRecord(phase: .borrowed(.steady), lane: "/lanes/cc", donor: "/acct/donor")
        record.home = account.id
        #expect(UsageSlotRecords(borrow: .valid(record), pool: bound, backups: [:])
            .owner(of: account, laneConfigRoots: Self.laneRoots) == .unknown)
    }

    /// 행의 조직은 그 계정 것이다. 레인에 걸린 계정은 파킹이면 금고 조직, 위치를 모르면 nil 이고, 레인에 걸리지
    /// 않은 계정은 위치와 상관없이 자기 설정 디렉터리의 조직이다.
    @Test func rowOrganizationFollowsThePosition() {
        let directory = OrgHash(organizationUUID: "directory"), vault = OrgHash(organizationUUID: "vault")
        func org(_ pool: UsagePoolRead, borrow: BorrowRecordRead = .absent, dir: String? = nil) -> OrgHash? {
            let positions = UsageAccountPositions(
                records: UsageSlotRecords(borrow: borrow, pool: pool, backups: [:]), laneConfigRoots: Self.laneRoots,
                vaultOrg: { $0 == "a" ? vault : nil })
            return positions.orgHash(of: Self.laneAccount("a", dir ?? "/lanes/cc"), directoryOrg: directory)
        }
        func bound(_ slug: String) -> UsagePoolRead {
            .file(PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: slug, generation: 4)]))
        }
        #expect(org(bound("a")) == directory)
        #expect(org(bound("b")) == vault)
        #expect(org(.unreadable) == nil)
        #expect(org(bound("a"), borrow: .corrupt) == nil)
        #expect(org(.unreadable, dir: "/acct/a") == directory)
        #expect(org(bound("b"), borrow: .corrupt, dir: "/acct/a") == directory)
    }

    // MARK: - 파킹 슬롯과 결속 레인 슬롯의 시도

    static func parkingSlot(_ slug: String) throws -> KeychainSlot {
        VaultSlotNaming.accountSlot(slug: try #require(AccountSlug(slug)), account: F.userName)
    }

    /// `name` 디렉터리를 레인으로 삼아 거기 결속된 계정의 판정.
    static func boundJudgement(_ name: String, lane: String = "other", generation: Int64 = 4) -> UsageSlotJudgement {
        UsageSlotJudgement(position: UsageSlotPosition(
            owner: .boundLane(configDir: F.directory(name), generation: generation),
            seat: UsageSlotPosition.Seat(configDir: F.directory(name), lane: lane),
            marks: UsageSlotPosition.Marks(generations: [lane: generation])))
    }

    static func usageBearers(_ rig: Rig) async -> [String?] {
        await rig.transport.requests(to: OAuthUsageClient.endpoint)
            .map { $0.value(forHTTPHeaderField: "Authorization") }
    }

    static func refreshToken(in blob: Data?) -> String? {
        guard let blob, case .credential(let credential) = LoginRefreshCredential.read(blob) else { return nil }
        return credential.refresh.revealedRefreshToken
    }

    /// 파킹된 계정은 금고 슬롯의 토큰으로 사용량을 받는다. 자기 디렉터리의 슬롯에는 다른 계정이 들었으므로 읽지 않는다.
    @Test func parkedAccountIsCollectedFromItsVaultSlot() async throws {
        let rig = try Rig(blobs: ["home": Self.freshBlob(1)], slots: [try Self.parkingSlot("home"): Self.freshBlob(2)],
                          owner: { _ in .parked })
        let round = await rig.collector.runRound(accounts: [Self.account("home")])
        let entry = try #require(round.state.accounts["home"])
        #expect(entry.lastReason == nil)
        #expect(entry.lastSuccess?.observedAtEpoch == Self.start)
        #expect(await Self.usageBearers(rig) == ["Bearer " + F.accessCanary(2)])
        #expect(await rig.keychain.reads(of: F.slot("home")) == 0)
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.lock.entries.isEmpty)
    }

    /// 파킹된 만료 토큰은 볼트 잠금만 쥐고 금고 슬롯에서 갱신한다. 그 슬롯을 읽는 CLI 가 없어 신호도 없다.
    @Test func expiredParkedTokenIsRefreshedInTheVaultSlot() async throws {
        let parking = try Self.parkingSlot("home")
        let rig = try Rig(blobs: ["home": Self.freshBlob(1)], slots: [parking: Self.expiredBlob(2)],
                          replies: [Self.grantReply(), Self.usageReply()], owner: { _ in .parked })
        let round = await rig.collector.runRound(accounts: [Self.account("home")])
        #expect(round.state.accounts["home"]?.lastReason == nil)
        #expect(await rig.lock.taken == [.vault(OAuthVaultHolder(accountID: "home", lane: ""))])
        #expect(await Self.refreshToken(in: rig.keychain.peek(parking)) == F.refreshCanary(9))
        #expect(await rig.keychain.peek(F.slot("home")) == Self.freshBlob(1))
        #expect(await Self.usageBearers(rig) == ["Bearer " + F.accessCanary(9)])
        #expect(rig.lines == ["attempt home", "refresh ok home"])
        #expect(rig.signals.all.isEmpty)
    }

    /// 기록이 파킹이라는데 금고 슬롯에 항목이 없으면 자격이 없는 것이 아니라 읽지 못한 것이다.
    @Test func parkedAccountWithoutAVaultItemIsUnreadable() async throws {
        let rig = try Rig(blobs: ["home": Self.freshBlob(1)], owner: { _ in .parked })
        let round = await rig.collector.runRound(accounts: [Self.account("home")])
        #expect(round.state.accounts["home"]?.lastReason == .credentialUnreadable)
        #expect(round.state.accounts["home"]?.lastFailureKind == .entryMissing)
        #expect(round.state.accounts["home"]?.nextAttemptAtEpoch == Self.start + 1800)
        #expect(await rig.usageRequests() == 0)
        #expect(await rig.keychain.reads(of: F.slot("home")) == 0)
    }

    /// 다른 레인에 결속된 계정은 그 레인 슬롯에서 갱신하고, 신호도 그 레인 디렉터리로 보낸다.
    @Test func boundAccountIsRefreshedInItsLaneSlot() async throws {
        let rig = try Rig(blobs: ["a": Self.freshBlob(1), "lane": Self.expiredBlob(2)],
                          replies: [Self.grantReply(), Self.usageReply()],
                          judgement: { _ in Self.boundJudgement("lane") })
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == nil)
        #expect(await rig.lock.taken == [.vaultThenConfigDir(OAuthVaultHolder(accountID: "a", lane: "other"),
                                                             F.directory("lane"))])
        #expect(await Self.refreshToken(in: rig.keychain.peek(F.slot("lane"))) == F.refreshCanary(9))
        #expect(await rig.keychain.reads(of: F.slot("a")) == 0)
        #expect(await Self.usageBearers(rig) == ["Bearer " + F.accessCanary(9)])
        #expect(rig.signals.all == ["a"])
        #expect(rig.signals.directories == [F.directory("lane")])
    }

    /// 자기 디렉터리가 레인인 계정도 재결속·차용과 같은 슬롯을 쓰므로 볼트 잠금까지 쥔다.
    @Test func accountOnItsOwnLaneAlsoTakesTheVaultLock() async throws {
        let rig = try Rig(blobs: ["a": Self.expiredBlob(1)], replies: [Self.grantReply(), Self.usageReply()],
                          judgement: { _ in
            UsageSlotJudgement(position: UsageSlotPosition(
                owner: .own, seat: UsageSlotPosition.Seat(configDir: F.directory("a"), lane: "cc"), linkedLane: "cc"))
        })
        let round = await rig.collector.runRound(accounts: [Self.account("a")])
        #expect(round.state.accounts["a"]?.lastReason == nil)
        #expect(await rig.lock.taken == [.vaultThenConfigDir(OAuthVaultHolder(accountID: "a", lane: "cc"),
                                                             F.directory("a"))])
        #expect(rig.signals.directories == [F.directory("a")])
    }

    /// 갱신 중지 표지는 파킹·결속 슬롯의 갱신도 멈춘다.
    @Test func refreshMarkerAlsoStopsVaultAndLaneRefreshes() async throws {
        let parking = try Self.parkingSlot("home")
        let rig = try Rig(blobs: ["lane": Self.expiredBlob(2)], slots: [parking: Self.expiredBlob(1)],
                          replies: [Self.grantReply()], refreshDisabled: true,
                          judgement: { account in
            account.id == "home" ? UsageSlotJudgement(position: UsageSlotPosition(owner: .parked))
                : Self.boundJudgement("lane")
        })
        let round = await rig.collector.runRound(accounts: [Self.account("home"), Self.account("b")])
        for id in ["home", "b"] { #expect(round.state.accounts[id]?.lastReason == .tokenExpired, "\(id)") }
        #expect(await rig.tokenRequests() == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.lock.taken.isEmpty)
    }

    // MARK: - 결속되지 않은 풀 계정의 파킹 확인

    static let unboundPoolJudgement = UsageSlotJudgement(position: UsageSlotPosition(owner: .own), checksParking: true)

    /// 금고 슬롯에 자격이 있으면 파킹이고, 항목이 없거나 자격 없는 봉투면 자기 슬롯이다.
    @Test func parkingSlotDecidesWhereAnUnboundPoolAccountLives() async throws {
        let parking = try Self.parkingSlot("p")
        let cases: [(parked: Data?, bearer: Int)] = [
            (Self.freshBlob(2), 2), (Data("{\"mcpOAuth\":{}}".utf8), 1), (nil, 1),
        ]
        for (parked, bearer) in cases {
            var slots: [KeychainSlot: Data] = [:]
            slots[parking] = parked
            let rig = try Rig(blobs: ["p": Self.freshBlob(1)], slots: slots,
                              judgement: { _ in Self.unboundPoolJudgement })
            let round = await rig.collector.runRound(accounts: [Self.account("p")])
            #expect(round.state.accounts["p"]?.lastReason == nil)
            #expect(await Self.usageBearers(rig) == ["Bearer " + F.accessCanary(bearer)])
        }
    }

    /// 금고 슬롯을 읽지 못하면 자격이 어디 있는지 알 수 없다. 자기 슬롯도 읽지 않고 요청도 보내지 않는다.
    @Test(arguments: [
        (LoginAccessVerdict.wouldPrompt(.decryptUntrusted), CredentialReadFailureKind.untrustedAccess, 3600),
        (.unknown(-25293), .nativeFailure, 300),
    ] as [(LoginAccessVerdict, CredentialReadFailureKind, Int64)])
    func unreadableParkingSlotLeavesTheAccountUnknown(verdict: LoginAccessVerdict, kind: CredentialReadFailureKind,
                                                      wait: Int64) async throws {
        let parking = try Self.parkingSlot("p")
        let rig = try Rig(blobs: ["p": Self.freshBlob(1)], slots: [parking: Self.freshBlob(2)],
                          judgement: { _ in Self.unboundPoolJudgement },
                          access: CollectSlotAccess(verdicts: [parking: verdict]))
        let round = await rig.collector.runRound(accounts: [Self.account("p")])
        #expect(round.state.accounts["p"]?.lastReason == .credentialUnreadable)
        #expect(round.state.accounts["p"]?.lastFailureKind == kind)
        #expect(round.state.accounts["p"]?.nextAttemptAtEpoch == Self.start + wait)
        #expect(await rig.usageRequests() == 0)
        #expect(await rig.keychain.reads(of: F.slot("p")) == 0)
    }

    // MARK: - 판독과 요청 사이의 이동

    /// 읽는 사이 다른 계정이 들어갔다 나와 주인이 같아 보여도 표식이 다르면 읽은 토큰을 쓰지 않는다.
    @Test func recordThatMovedDuringTheReadSendsNothing() async throws {
        let before = UsageSlotPosition.Marks(generations: ["cc": 4], borrow: "n steady")
        let moved = [UsageSlotPosition.Marks(generations: ["cc": 6], borrow: "n steady"),
                     UsageSlotPosition.Marks(generations: ["cc": 4], borrow: "m steady"),
                     UsageSlotPosition.Marks(generations: ["cc": 4], borrow: "n convert")]
        for after in moved {
            let reads = CollectReadCount()
            let rig = try Rig(blobs: ["a": Self.freshBlob(1)], judgement: { _ in
                UsageSlotJudgement(position: UsageSlotPosition(owner: .own, marks: reads.next() == 1 ? before : after))
            })
            let round = await rig.collector.runRound(accounts: [Self.account("a")])
            #expect(round.state.accounts["a"]?.lastReason == .credentialUnreadable)
            #expect(round.state.accounts["a"]?.nextAttemptAtEpoch == Self.start + 300)
            #expect(reads.count == 2)
            #expect(await rig.usageRequests() == 0)
        }
    }

    /// 금고 슬롯에 되쓰지 못한 응답은 자격이 레인으로 옮겨 가면 그 레인 슬롯에 요청 없이 되쓴다.
    @Test func heldBlobFollowsTheAccountToItsNewLane() async throws {
        let parking = try Self.parkingSlot("p")
        let reads = CollectReadCount()
        // 첫 회차는 판독 전·갱신 잠금 안·되쓰기 직전의 세 판정이 파킹이다.
        let rig = try Rig(blobs: ["lane": Self.expiredBlob(1)], slots: [parking: Self.expiredBlob(1)],
                          replies: [Self.grantReply(), Self.usageReply()], judgement: { _ in
            reads.next() <= 3 ? UsageSlotJudgement(position: UsageSlotPosition(owner: .parked))
                : Self.boundJudgement("lane")
        })
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        let first = await rig.collector.runRound(accounts: [Self.account("p")])
        #expect(first.state.accounts["p"]?.lastReason == .refreshWriteFailed)
        #expect(await rig.collector.pendingAccounts == ["p"])
        #expect(reads.count == 3)

        rig.clock.advance(60)
        let second = await rig.collector.runRound(accounts: [Self.account("p")])
        #expect(second.state.accounts["p"]?.lastReason == nil)
        #expect(await rig.collector.pendingAccounts.isEmpty)
        #expect(await rig.tokenRequests() == 1)
        #expect(await Self.refreshToken(in: rig.keychain.peek(F.slot("lane"))) == F.refreshCanary(9))
        #expect(await rig.keychain.peek(parking) == Self.expiredBlob(1))
        #expect(rig.signals.directories == [F.directory("lane")])
    }

    // MARK: - 풀 계정의 위치 판정

    static func pool(_ slugs: [String], _ bindings: [(lane: String, slug: String, generation: Int64)]) -> UsagePoolRead {
        .file(PoolFile(
            accounts: slugs.map { PoolFile.Account(slug: $0, label: $0, credentialService: "svc-\($0)") },
            bindings: bindings.map { PoolFile.Binding(lane: $0.lane, slug: $0.slug, generation: $0.generation) }))
    }

    static func judge(_ id: String, _ dir: String, pool: UsagePoolRead, borrow: BorrowRecordRead = .absent,
                      backups: [LaneID: RebindBackup.Read] = [:]) -> UsageSlotJudgement {
        UsageSlotRecords(borrow: borrow, pool: pool, backups: backups)
            .judgement(of: laneAccount(id, dir), laneConfigRoots: laneRoots)
    }

    @Test func poolAccountLivesInTheLaneItIsBoundTo() {
        let pool = Self.pool(["a", "b", "c"], [("cc", "b", 4)])
        let bound = Self.judge("b", "/acct/b", pool: pool)
        #expect(bound.position.owner == .boundLane(configDir: "/lanes/cc", generation: 4))
        #expect(bound.position.seat == UsageSlotPosition.Seat(configDir: "/lanes/cc", lane: "cc"))
        #expect(!bound.checksParking)
        // 결속되지 않은 풀 계정만 금고 슬롯을 확인한다. 풀에 없는 계정은 확인하지 않는다.
        let unbound = Self.judge("c", "/acct/c", pool: pool)
        #expect(unbound.position.owner == .own)
        #expect(unbound.checksParking)
        #expect(!Self.judge("x", "/acct/x", pool: pool).checksParking)
        // 두 레인에 결속되면 어느 사본이 살아 있는지 알 수 없다.
        let twice = Self.pool(["b"], [("cc", "b", 4), ("other", "b", 2)])
        #expect(Self.judge("b", "/acct/b", pool: twice).position.owner == .unknown)
    }

    /// 디렉터리를 모르는 레인에만 묶인 계정은 자격이 어느 슬롯에 있는지 알 수 없다. 자기 디렉터리가 레인 밖이든
    /// 레인 `cc` 이든 자기 슬롯으로 읽지 않는다.
    @Test(arguments: ["/acct/b", "/lanes/cc"])
    func accountBoundToALaneWithoutADirectoryIsUnknown(directory: String) {
        let pool = Self.pool(["b"], [("cci", "b", 4)])
        #expect(Self.judge("b", directory, pool: pool).position.owner == .unknown)
    }

    /// 끝나지 않은 재결속은 거기 이름이 오른 계정만 확인 불가로 만든다. 무관한 계정의 수집은 이어진다.
    @Test func unfinishedRebindBlocksOnlyTheAccountsItNames() throws {
        let slugs = ["p", "b", "c"]
        let moving: [LaneID: RebindBackup.Read] = [.cc: .valid(try Self.backup(target: "b", after: 5))]
        let before = Self.pool(slugs, [("cc", "p", 4)])
        for id in ["p", "b"] {
            #expect(Self.judge(id, "/acct/\(id)", pool: before, backups: moving).position.owner == .unknown, "\(id)")
        }
        #expect(Self.judge("c", "/acct/c", pool: before, backups: moving).position.owner == .own)

        var settled = try Self.backup(target: "b", after: 5)
        let after = Self.pool(slugs, [("cc", "b", 5)])
        #expect(Self.judge("b", "/acct/b", pool: after, backups: [.cc: .valid(settled)]).position.owner
                == .boundLane(configDir: "/lanes/cc", generation: 5))
        // 바인딩이 아직 대상이어도 되돌리기가 시작됐으면 슬롯은 옮겨지는 중이다.
        settled.phase = .restoring
        for id in ["p", "b"] {
            #expect(Self.judge(id, "/acct/\(id)", pool: after, backups: [.cc: .valid(settled)]).position.owner
                    == .unknown, "\(id)")
        }
    }

    @Test func unreadableRecordsBlockOnlyTheAccountsTheyReach() throws {
        let pool = Self.pool(["b", "c"], [("cc", "b", 4)])
        #expect(Self.judge("b", "/acct/b", pool: pool, backups: [.cc: .unreadable]).position.owner == .unknown)
        #expect(Self.judge("c", "/acct/c", pool: pool, backups: [.cc: .unreadable]).position.owner == .own)
        let backup: [LaneID: RebindBackup.Read] = [.cc: .valid(try Self.backup(target: "b", after: 4))]
        #expect(Self.judge("b", "/acct/b", pool: .unreadable, backups: backup).position.owner == .unknown)
        #expect(Self.judge("x", "/acct/x", pool: .unreadable, backups: backup).position.owner == .own)
    }

    /// 홈이 없는 대여 기록의 레인에 결속된 계정은 그 슬롯의 대여 단계로 가른다.
    @Test func boundAccountOnABorrowLaneWithoutAHomeFollowsThePhase() {
        let pool = Self.pool(["b"], [("cc", "b", 4)])
        for phase in BorrowPhase.allPhases {
            let during = UsageSlotRecords.owner(during: phase)
            let expected = during == .own ? UsageSlotOwner.boundLane(configDir: "/lanes/cc", generation: 4) : during
            let actual = Self.judge("b", "/acct/b", pool: pool,
                                    borrow: .valid(Self.borrowRecord(phase: phase, lane: "/lanes/cc")))
            #expect(actual.position.owner == expected, "\(phase)")
        }
    }

    /// 위치의 표식은 그 계정에 닿는 기록만 싣는다 — 무관한 재결속·차용이 수집을 헛되이 멈추지 않는다.
    @Test func positionChangesOnlyWithTheRecordsThatReachTheAccount() {
        var first = Self.borrowRecord(phase: .borrowed(.steady), lane: "/lanes/other", donor: "/acct/donor")
        first.home = "h"
        var renewed = first
        renewed.nonce = "m"
        var converting = Self.borrowRecord(phase: .borrowed(.convert), lane: "/lanes/other", donor: "/acct/donor")
        converting.home = "h"
        func judge(_ id: String, _ dir: String, cc: Int64, _ record: BorrowRecord) -> UsageSlotJudgement {
            Self.judge(id, dir, pool: Self.pool(["b", "h", "x"], [("cc", "b", cc)]), borrow: .valid(record))
        }
        // 결속 계정은 자기 레인의 재결속에만 움직인다.
        let bound = judge("b", "/acct/b", cc: 4, first)
        #expect(judge("b", "/acct/b", cc: 6, first) != bound)
        #expect(judge("b", "/acct/b", cc: 4, renewed) == bound)
        #expect(judge("b", "/acct/b", cc: 4, converting) == bound)
        // 대여의 홈과 기증자는 그 대여에만 움직인다.
        for (id, dir) in [("h", "/lanes/other"), ("donor", "/acct/donor")] {
            let position = judge(id, dir, cc: 4, first)
            #expect(judge(id, dir, cc: 6, first) == position, "\(id)")
            #expect(judge(id, dir, cc: 4, renewed) != position, "\(id)")
            #expect(judge(id, dir, cc: 4, converting) != position, "\(id)")
        }
        // 어디에도 닿지 않는 계정은 움직이지 않는다.
        let free = judge("x", "/acct/x", cc: 4, first)
        #expect(judge("x", "/acct/x", cc: 6, converting) == free)
    }

    /// 레인에 걸린 계정이 다른 레인에 결속되면 자기 디렉터리의 신원은 남의 것이라 발행은 파킹과 같게 읽는다.
    @Test func rowOfALaneAccountBoundElsewhereUsesTheVaultOrganization() {
        let directory = OrgHash(organizationUUID: "directory"), vault = OrgHash(organizationUUID: "vault")
        let positions = UsageAccountPositions(
            records: UsageSlotRecords(borrow: .absent, pool: Self.pool(["a", "b"], [("cc", "b", 4), ("other", "a", 2)]),
                                      backups: [:]),
            laneConfigRoots: Self.laneRoots, vaultOrg: { $0 == "a" ? vault : nil })
        let linked = Self.laneAccount("a", "/lanes/cc")
        #expect(positions.owner(of: linked) == .parked)
        #expect(positions.orgHash(of: linked, directoryOrg: directory) == vault)
        let free = Self.laneAccount("a", "/acct/a")
        #expect(positions.owner(of: free) == .boundLane(configDir: "/lanes/other", generation: 2))
        #expect(positions.orgHash(of: free, directoryOrg: directory) == directory)
    }

    /// 프로덕션 판독은 판정마다 풀 파일·재결속 백업·대여 기록을 다시 읽는다.
    @Test func productionReaderRereadsTheFiles() throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let env = EngineEnv(vaultRoot: directory.appendingPathComponent("vault", isDirectory: true),
                            runStateRoot: directory, laneConfigRoots: [:])
        try VaultBootstrap.ensure(env.vault)
        let store = InMemoryBorrowRecordStore()
        let reader = UsageSlotOwnerReader(borrowRecord: store, layout: env.vault, laneConfigRoots: Self.laneRoots)
        let lane = Self.laneAccount("a", "/lanes/cc")
        let free = Self.laneAccount("x", "/acct/x")
        #expect(reader.owner(of: lane) == .own)

        try Data("{".utf8).write(to: env.vault.poolFile)
        #expect(reader.owner(of: lane) == .unknown)
        #expect(reader.owner(of: free) == .own)

        try PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: "b", generation: 2)]).encoded()
            .write(to: env.vault.poolFile)
        #expect(reader.owner(of: lane) == .parked)

        try PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: "a", generation: 2)]).encoded()
            .write(to: env.vault.poolFile)
        #expect(reader.owner(of: lane) == .own)
        let backupFile = RebindBackup.file(in: env.vault, lane: .cc)
        try Data("{".utf8).write(to: backupFile)
        #expect(reader.owner(of: lane) == .unknown)
        try Self.backup(target: "a", after: 2).encoded().write(to: backupFile)
        #expect(reader.owner(of: lane) == .own)
        try Self.backup(target: "a", after: 3).encoded().write(to: backupFile)
        #expect(reader.owner(of: lane) == .unknown)
        try FileManager.default.removeItem(at: backupFile)

        store.set(.corrupt)
        #expect(reader.owner(of: free) == .unknown)
        store.set(.valid(Self.borrowRecord(phase: .borrowed(.steady), lane: "/lanes/cc")))
        #expect(reader.owner(of: lane) == .other)
        #expect(reader.owner(of: free) == .own)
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

/// 주인 판정이 불린 횟수.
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

/// 자격 파일 신호를 받은 계정 id 와 그 신호가 향한 설정 디렉터리.
final class CollectSignals: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [(id: String, directory: String)] = []

    func append(_ id: String, directory: String) { lock.lock(); sent.append((id, directory)); lock.unlock() }

    var all: [String] { lock.lock(); defer { lock.unlock() }; return sent.map(\.id) }

    var directories: [String] { lock.lock(); defer { lock.unlock() }; return sent.map(\.directory) }
}

/// 정한 슬롯에만 다른 판정을 답하는 접근 점검. 나머지 슬롯은 읽을 수 있다.
struct CollectSlotAccess: LoginCredentialAccessChecking {
    let verdicts: [KeychainSlot: LoginAccessVerdict]

    func check(_ slot: KeychainSlot) -> LoginAccessVerdict { verdicts[slot] ?? .readable }
}

/// 시험이 켜고 끄는 값.
final class CollectSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var on: Bool

    init(_ on: Bool) { self.on = on }

    func set(_ value: Bool) { lock.lock(); on = value; lock.unlock() }

    var value: Bool { lock.lock(); defer { lock.unlock() }; return on }
}

/// 시험이 정하는 남은 수명.
final class CollectLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Duration?

    func set(_ value: Duration?) { lock.lock(); remaining = value; lock.unlock() }

    var value: Duration? { lock.lock(); defer { lock.unlock() }; return remaining }
}
