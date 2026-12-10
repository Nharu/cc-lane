import Foundation
import Testing
@testable import CCLaneKit

/// 토큰 갱신기. 키체인은 인메모리 대역, 전송 계층은 각본 대역, 잠금은 대역과 임시 디렉터리의 실제 잠금이다.
@Suite(.offPool) struct OAuthTokenRefresherTests {
    private typealias F = LoginFixtures
    private let trash = FixtureTrash()

    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let nowMs: Int64 = 1_800_000_000_000
    static let name = "refresher"
    static var slot: KeychainSlot { F.slot(name) }
    static var configDir: String { F.directory(name) }

    static func expiredBlob(refreshTokenExpiresAt: Int64? = 1_900_000_000_000) -> Data {
        F.liveBlob(access: F.accessCanary(1), refresh: F.refreshCanary(1), expiresAt: nowMs - 1,
                   refreshTokenExpiresAt: refreshTokenExpiresAt)
    }

    static func grant(access: String = F.accessCanary(2), refresh: String? = F.refreshCanary(2),
                      expiresIn: String = "3600", status: Int = 200) -> OAuthHTTPReply {
        var fields = "\"access_token\":\"\(access)\",\"expires_in\":\(expiresIn),\"token_type\":\"Bearer\""
        if let refresh { fields += ",\"refresh_token\":\"\(refresh)\"" }
        return .response(status: status, retryAfter: nil, body: Data("{\(fields)}".utf8))
    }

    struct Rig {
        let keychain: ScriptedBorrowKeychain
        let transport: ScriptedHTTPTransport
        let lock: CollectTestLock
        let monotonic: CollectMonotonic
        let arming: LoginTestDeadlineArming
        let refresher: OAuthTokenRefresher
        /// 무장마다 그때 갱신 잠금이 쥐어져 있었는지.
        let armedWhileLocked: CollectFlags
        private let owns: Bool

        /// `duringRequest` 는 토큰 요청이 나가 있는 동안 일어나는 일이다(응답을 돌려주기 직전에 돈다).
        /// `late` 면 토큰 요청은 나간 직후 요청 마감의 방아쇠를 당기고, 갱신기가 늦은 응답의 마감을 무장할 때까지
        /// 응답하지 않는다 — 응답이 요청 마감보다 늦게 오는 경우다. `.answers` 면 그때 각본 응답을 돌려주고,
        /// `.never` 면 늦은 응답의 마감도 당겨 끝내 응답하지 않는다. `onArm` 은 무장 번호마다 불린다.
        /// `lockAdmits` 는 잠금 대역이 들여보내는 횟수다 — 그 뒤로는 쥐어져 있는 것처럼 본문을 돌리지 않는다.
        init(blob: Data? = OAuthTokenRefresherTests.expiredBlob(), replies: [OAuthHTTPReply] = [grant()],
             verdict: LoginAccessVerdict = .readable, reader: (any LoginCredentialReading)? = nil,
             lockHeld: Bool = false, lockAdmits: Int = .max, owns: Bool = true, late: CollectLateTransport.Mode? = nil,
             onArm: (@Sendable (Int, LoginTestDeadlineArming) -> Void)? = nil,
             duringRequest: (@Sendable (ScriptedBorrowKeychain, CollectMonotonic) async -> Void)? = nil) {
            let keychain = ScriptedBorrowKeychain(seed: blob.map { [OAuthTokenRefresherTests.slot: $0] } ?? [:])
            let monotonic = CollectMonotonic()
            let arming = LoginTestDeadlineArming()
            self.keychain = keychain
            self.monotonic = monotonic
            self.arming = arming
            self.owns = owns
            let transport = ScriptedHTTPTransport(replies: replies)
            self.transport = transport
            let lock = CollectTestLock(held: lockHeld, admits: lockAdmits)
            self.lock = lock
            let access = CollectFixedAccess(verdict: verdict)
            let observed = CollectObservedArming(inner: arming)
            let armedWhileLocked = CollectFlags()
            self.armedWhileLocked = armedWhileLocked
            let sending: any OAuthHTTPTransport
            if let late {
                // 요청은 떨어져 나간 작업에서 나가므로 요청 마감의 무장보다 먼저 나갈 수 있다. 무장과 송신이 모두
                // 일어난 뒤에 한 번만 당긴다.
                let requestDeadline = CollectRendezvous()
                let lateTransport = CollectLateTransport(inner: transport, onSend: {
                    if requestDeadline.arrive() { arming.pull(0) }
                })
                sending = lateTransport
                observed.observe { index in
                    armedWhileLocked.append(lock.holding.value)
                    onArm?(index, arming)
                    if index == 0, requestDeadline.arrive() { arming.pull(0) }
                    guard index == 1 else { return }
                    switch late {
                    case .answers: lateTransport.release()
                    case .never: arming.pull(1)
                    }
                }
            } else {
                observed.observe { index in
                    armedWhileLocked.append(lock.holding.value)
                    onArm?(index, arming)
                }
                if let duringRequest {
                    sending = CollectHookTransport(inner: transport, hook: { await duringRequest(keychain, monotonic) })
                } else {
                    sending = transport
                }
            }
            refresher = OAuthTokenRefresher(reader: reader ?? LoginKeychainReader(store: keychain, access: access),
                                            store: keychain, access: access, transport: sending, lock: lock,
                                            now: { OAuthTokenRefresherTests.now }, monotonic: { monotonic.now },
                                            deadlineArming: observed)
        }

        func refresh() async -> OAuthRefreshOutcome {
            let owns = owns
            return await refresher.refresh(slot: OAuthTokenRefresherTests.slot,
                                           configDir: OAuthTokenRefresherTests.configDir, ownsSlot: { owns })
        }

        func writePending(_ pending: LoginRefreshBlob) async -> OAuthRefreshOutcome {
            let owns = owns
            return await refresher.writePending(pending, slot: OAuthTokenRefresherTests.slot,
                                                configDir: OAuthTokenRefresherTests.configDir, ownsSlot: { owns })
        }

        var tokenRequests: Int {
            get async { await transport.requests(to: OAuthTokenRefresher.endpoint).count }
        }

        var stored: Data? {
            get async { await keychain.peek(OAuthTokenRefresherTests.slot) }
        }
    }

    // MARK: - 판정

    @Test func marginDecidesWhetherToRefresh() {
        #expect(OAuthTokenRefresher.needsRefresh(expiresAt: Self.nowMs, at: Self.now))
        #expect(OAuthTokenRefresher.needsRefresh(expiresAt: Self.nowMs + 60_000, at: Self.now))
        #expect(!OAuthTokenRefresher.needsRefresh(expiresAt: Self.nowMs + 60_001, at: Self.now))
    }

    // MARK: - 갱신과 되쓰기

    @Test func expiredTokenIsRefreshedAndOnlyTokenFieldsChange() async throws {
        let rig = Rig()
        let outcome = await rig.refresh()
        guard case .refreshed(let bearer) = outcome else {
            Issue.record("만료 토큰이 갱신되지 않았다: \(outcome)")
            return
        }
        #expect(bearer.isSameCredential(as: F.bearer(2)))
        let expected = F.liveBlob(access: F.accessCanary(2), refresh: F.refreshCanary(2),
                                  expiresAt: Self.nowMs + 3_600_000, refreshTokenExpiresAt: 1_900_000_000_000)
        #expect(await rig.stored == expected)
        #expect(await rig.tokenRequests == 1)
        #expect(await rig.lock.entries == [Self.configDir])
    }

    @Test func requestBodyIsTheAdoptedJSONForm() async throws {
        let rig = Rig()
        _ = await rig.refresh()
        let request = try #require(await rig.transport.requests.first)
        #expect(request.url?.absoluteString == "https://platform.claude.com/v1/oauth/token")
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 5)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try #require(request.httpBody)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: String])
        #expect(object == ["grant_type": "refresh_token", "client_id": "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
                           "refresh_token": F.refreshCanary(1)])
    }

    @Test func missingRefreshTokenInTheResponseKeepsStoredRefreshBytes() async throws {
        let rig = Rig(replies: [Self.grant(refresh: nil, expiresIn: "28800")])
        guard case .refreshed = await rig.refresh() else {
            Issue.record("갱신되지 않았다")
            return
        }
        let expected = F.liveBlob(access: F.accessCanary(2), refresh: F.refreshCanary(1),
                                  expiresAt: Self.nowMs + 28_800_000, refreshTokenExpiresAt: 1_900_000_000_000)
        #expect(await rig.stored == expected)
    }

    @Test func rereadFreshTokenSendsNoRequest() async {
        let fresh = F.liveBlob(access: F.accessCanary(3), refresh: F.refreshCanary(3), expiresAt: Self.nowMs + 600_000)
        let rig = Rig(blob: fresh)
        guard case .alreadyFresh(let bearer) = await rig.refresh() else {
            Issue.record("다시 읽은 새 토큰을 쓰지 않았다")
            return
        }
        #expect(bearer.isSameCredential(as: F.bearer(3)))
        #expect(await rig.tokenRequests == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    @Test func heldLockRefreshesNothing() async {
        let rig = Rig(lockHeld: true)
        guard case .lockHeld = await rig.refresh() else {
            Issue.record("잠금이 쥐어져 있는데 갱신을 시도했다")
            return
        }
        #expect(await rig.tokenRequests == 0)
        #expect(await rig.stored == Self.expiredBlob())
    }

    @Test func promptingWriteSendsNoRequest() async {
        // 판독은 통과했으나 되쓰기 선확인의 허용 창 점검이 창을 띄울 것이라고 답한다.
        let reader = LoginScriptedCredentials(reads: [F.service(Self.name): [.blob(Self.expiredBlob())]])
        let rig = Rig(verdict: .wouldPrompt(.decryptUntrusted), reader: reader)
        guard case .failed(.credentialUnreadable, nil) = await rig.refresh() else {
            Issue.record("허용 창이 뜰 되쓰기에서 credential-unreadable 로 끝나지 않았다")
            return
        }
        #expect(await rig.tokenRequests == 0)
    }

    @Test func promptingReadSendsNoRequest() async {
        let rig = Rig(verdict: .wouldPrompt(.decryptUntrusted))
        guard case .failed(.credentialUnreadable, nil) = await rig.refresh() else {
            Issue.record("허용 창이 뜰 판독에서 credential-unreadable 로 끝나지 않았다")
            return
        }
        #expect(await rig.tokenRequests == 0)
    }

    @Test func projectionShapesMapToTheirReasons() async {
        let dead = Rig(blob: F.deadBlob)
        guard case .failed(.tokenExpired, nil) = await dead.refresh() else {
            Issue.record("죽은 표시가 token-expired 가 아니다")
            return
        }
        let idp = Rig(blob: Data("{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAt\":1,\"idpRefreshToken\":\"i\"}}".utf8))
        guard case .failed(.credentialUnreadable, nil) = await idp.refresh() else {
            Issue.record("idp 리프레시 토큰을 든 자격이 credential-unreadable 이 아니다")
            return
        }
        let missing = Rig(blob: nil)
        guard case .failed(.credentialMissing, nil) = await missing.refresh() else {
            Issue.record("항목이 없는데 credential-missing 이 아니다")
            return
        }
        #expect(await dead.tokenRequests == 0)
        #expect(await idp.tokenRequests == 0)
        #expect(await missing.tokenRequests == 0)
    }

    @Test(arguments: [
        OAuthTokenRefresherTests.grant(status: 400),
        OAuthTokenRefresherTests.grant(access: ""),
        OAuthTokenRefresherTests.grant(expiresIn: "0"),
        OAuthTokenRefresherTests.grant(expiresIn: "\"3600\""),
        OAuthTokenRefresherTests.grant(refresh: ""),
        OAuthHTTPReply.response(status: 200, retryAfter: nil, body: Data("nope".utf8)),
        OAuthHTTPReply.transportFailed,
    ])
    func failedGrantLeavesTheEntryUntouched(_ reply: OAuthHTTPReply) async {
        let rig = Rig(replies: [reply])
        guard case .failed(.refreshFailed, nil) = await rig.refresh() else {
            Issue.record("갱신 응답 실패가 refresh-failed 가 아니다")
            return
        }
        #expect(await rig.stored == Self.expiredBlob())
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    // MARK: - 되쓰기 실패 복구

    @Test func writeFailureRetriesThreeTimesThenHoldsTheBlob() async throws {
        let rig = Rig()
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        guard case .failed(.refreshWriteFailed, let pending?) = await rig.refresh() else {
            Issue.record("세 번 실패한 되쓰기가 보류 블롭을 돌려주지 않았다")
            return
        }
        #expect(await rig.keychain.totalWriteAttempts == 3)
        #expect(await rig.stored == Self.expiredBlob())
        let expected = F.liveBlob(access: F.accessCanary(2), refresh: F.refreshCanary(2),
                                  expiresAt: Self.nowMs + 3_600_000, refreshTokenExpiresAt: 1_900_000_000_000)
        #expect(pending.isSameBytes(as: expected))

        // 다음 회차는 갱신 요청 없이 보류 블롭부터 되쓴다.
        let next = await rig.writePending(pending)
        guard case .refreshed(let bearer) = next else {
            Issue.record("보류 블롭의 되쓰기가 성공하지 않았다: \(next)")
            return
        }
        #expect(bearer.isSameCredential(as: F.bearer(2)))
        #expect(await rig.tokenRequests == 1)
        #expect(await rig.stored == expected)
    }

    @Test func secondWriteSucceedsWithinTheAttempt() async {
        let rig = Rig()
        await rig.keychain.failWrite(attempt: 1)
        guard case .refreshed = await rig.refresh() else {
            Issue.record("두 번째 되쓰기가 성공했는데 갱신으로 끝나지 않았다")
            return
        }
        #expect(await rig.keychain.totalWriteAttempts == 2)
    }

    @Test func pendingWriteYieldsToAFreshEntry() async {
        let fresh = F.liveBlob(access: F.accessCanary(4), refresh: F.refreshCanary(4), expiresAt: Self.nowMs + 600_000)
        let rig = Rig(blob: fresh)
        let pending = LoginRefreshBlob(Self.expiredBlob())
        guard case .alreadyFresh(let bearer) = await rig.writePending(pending) else {
            Issue.record("항목이 이미 새 토큰인데 보류 블롭을 덮어썼다")
            return
        }
        #expect(bearer.isSameCredential(as: F.bearer(4)))
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    // MARK: - 대여·재결속과 레인 CLI 인계

    /// 회차 시작 뒤에 대여가 그 슬롯을 남의 것으로 만들었으면, 잠금 안의 소유 재확인이 요청도 되쓰기도 막는다.
    @Test func slotTakenAfterTheRoundStartedIsNeitherRefreshedNorWritten() async {
        let rig = Rig(owns: false)
        guard case .failed(.tokenExpired, nil) = await rig.refresh() else {
            Issue.record("남의 것이 된 슬롯을 갱신했다")
            return
        }
        #expect(await rig.tokenRequests == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == Self.expiredBlob())

        let pending = LoginRefreshBlob(F.liveBlob(access: F.accessCanary(2), refresh: F.refreshCanary(2),
                                                  expiresAt: Self.nowMs + 3_600_000))
        guard case .failed(.tokenExpired, let kept?) = await rig.writePending(pending) else {
            Issue.record("남의 것이 된 슬롯에 보류 블롭을 되썼거나 보류를 버렸다")
            return
        }
        #expect(kept.isSameBytes(as: pending.revealedBytes))
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == Self.expiredBlob())
    }

    /// 남의 것이 된 슬롯에 새 토큰이 들었으면(대여가 넣은 기증자 자격) 그 토큰을 이 계정의 새 토큰으로 돌려주지
    /// 않고, 보류 블롭도 버리지 않는다.
    @Test func freshTokenInATakenSlotIsNotReturnedAndThePendingBlobIsKept() async {
        let donor = F.liveBlob(access: F.accessCanary(6), refresh: F.refreshCanary(6), expiresAt: Self.nowMs + 600_000)
        let rig = Rig(blob: donor, owns: false)
        guard case .failed(.tokenExpired, nil) = await rig.refresh() else {
            Issue.record("남의 것이 된 슬롯의 새 토큰을 이 계정의 것으로 돌려줬다")
            return
        }
        let pending = LoginRefreshBlob(F.liveBlob(access: F.accessCanary(2), refresh: F.refreshCanary(2),
                                                  expiresAt: Self.nowMs + 3_600_000))
        guard case .failed(.tokenExpired, let kept?) = await rig.writePending(pending) else {
            Issue.record("남의 것이 된 슬롯의 새 토큰을 보고 보류 블롭을 버렸다")
            return
        }
        #expect(kept.isSameBytes(as: pending.revealedBytes))
        #expect(await rig.tokenRequests == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == donor)
    }

    /// 요청이 나가 있는 동안 다른 쓰기 주체(인계한 레인 CLI)가 슬롯을 바꿨으면, 그 바이트를 덮지 않고 보류도
    /// 남기지 않는다.
    @Test func slotRewrittenDuringTheRequestIsNotOverwritten() async {
        let cli = F.liveBlob(access: F.accessCanary(5), refresh: F.refreshCanary(5), expiresAt: Self.nowMs + 600_000)
        let rig = Rig(duringRequest: { keychain, _ in await keychain.plant(cli, in: OAuthTokenRefresherTests.slot) })
        guard case .failed(.refreshWriteFailed, nil) = await rig.refresh() else {
            Issue.record("요청 중 바뀐 슬롯을 덮었거나 보류 블롭을 남겼다")
            return
        }
        #expect(await rig.tokenRequests == 1)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == cli)
    }

    /// 요청이 보유 예산을 넘겨 끝나면(레인 CLI 가 잠금을 인계했을 수 있다) 되쓰지 않고 새 블롭을 보류로 든다.
    @Test func holdBudgetSpentDuringTheRequestWritesNothingAndKeepsTheBlob() async {
        let rig = Rig(duringRequest: { _, clock in clock.advance(.seconds(7)) })
        guard case .failed(.refreshWriteFailed, let pending?) = await rig.refresh() else {
            Issue.record("보유 예산을 넘긴 뒤에 되썼다")
            return
        }
        let expected = F.liveBlob(access: F.accessCanary(2), refresh: F.refreshCanary(2),
                                  expiresAt: Self.nowMs + 3_600_000, refreshTokenExpiresAt: 1_900_000_000_000)
        #expect(pending.isSameBytes(as: expected))
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == Self.expiredBlob())
    }

    /// 전송이 5초 안에 응답하지 않으면(세션의 시간 제한이 더 길어도) 5초 마감에서 잠금 아래 기다림을 끝낸다.
    /// 보낸 요청은 취소하지 않고, 잠금을 놓은 뒤 받은 grant 를 같은 시도 안에서 잠금을 다시 쥐고 되쓴다 — 서버가
    /// 리프레시 토큰을 회전했으면 그 grant 만이 유효한 자격이라, 다음 시도까지 미루면 슬롯에 폐기된 토큰이 남는다.
    @Test func grantArrivingAfterTheRequestDeadlineIsWrittenInTheSameAttempt() async {
        let rig = Rig(late: .answers)
        guard case .refreshed(let bearer) = await rig.refresh() else {
            Issue.record("마감 뒤에 온 grant 를 같은 시도 안에서 되쓰지 않았다")
            return
        }
        let expected = F.liveBlob(access: F.accessCanary(2), refresh: F.refreshCanary(2),
                                  expiresAt: Self.nowMs + 3_600_000, refreshTokenExpiresAt: 1_900_000_000_000)
        #expect(bearer.isSameCredential(as: F.bearer(2)))
        #expect(rig.arming.armedDurations == [OAuthTokenRefresher.requestTimeout, OAuthTokenRefresher.lateReplyTimeout,
                                              OAuthTokenRefresher.holdLimit])
        #expect(OAuthTokenRefresher.requestTimeout == .seconds(5))
        #expect(OAuthTokenRefresher.lateReplyTimeout == .seconds(10))
        // 요청 마감은 잠금 안에서, 늦은 응답의 마감은 잠금을 놓은 뒤에, 되쓰기 단계의 마감은 다시 쥔 잠금 안에서
        // 무장됐다.
        #expect(rig.armedWhileLocked.all == [true, false, true])
        #expect(await rig.lock.entries.count == 2)
        #expect(rig.arming.isDisarmed(0))
        #expect(rig.arming.isDisarmed(1))
        #expect(rig.arming.isDisarmed(2))
        #expect(await rig.tokenRequests == 1)
        #expect(await rig.keychain.totalWriteAttempts == 1)
        #expect(await rig.stored == expected)
    }

    /// 늦은 응답을 기다리는 사이 다른 쓰기 주체가 슬롯을 바꿨으면, 다시 쥔 잠금 아래의 비교가 grant 가 나온 원래
    /// 바이트와 달라 덮지 않는다.
    @Test func slotRewrittenWhileTheLateGrantWasAwaitedIsNotOverwritten() async {
        let other = F.liveBlob(access: F.accessCanary(5), refresh: F.refreshCanary(5), expiresAt: Self.nowMs + 600_000)
        let rig = Rig(late: .answers)
        // 판독 1 은 첫 잠금 안 재읽기, 2 는 다시 쥔 잠금 안의 첫 되쓰기 반복이다.
        await rig.keychain.onRead(Self.slot, occurrence: 2, .init(plant: [Self.slot: other]))
        guard case .failed(.refreshWriteFailed, nil) = await rig.refresh() else {
            Issue.record("늦은 창 동안 바뀐 슬롯을 덮었거나 보류 블롭을 남겼다")
            return
        }
        #expect(await rig.lock.entries.count == 2)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == other)
    }

    /// 늦은 grant 를 되쓰려고 다시 쥘 잠금이 쥐어져 있으면, 되쓰지 않고 블롭을 보류로 돌려준다.
    @Test func lateGrantWhoseLockIsTakenMeanwhileIsKeptAsPending() async {
        let rig = Rig(lockAdmits: 1, late: .answers)
        guard case .failed(.refreshWriteFailed, let pending?) = await rig.refresh() else {
            Issue.record("다시 쥘 잠금이 쥐어져 있는데 보류 블롭을 돌려주지 않았다")
            return
        }
        let expected = F.liveBlob(access: F.accessCanary(2), refresh: F.refreshCanary(2),
                                  expiresAt: Self.nowMs + 3_600_000, refreshTokenExpiresAt: 1_900_000_000_000)
        #expect(pending.isSameBytes(as: expected))
        #expect(await rig.lock.entries.count == 1)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == Self.expiredBlob())
    }

    /// 늦은 응답의 마감까지도 응답이 없으면 요청을 버리고, 되쓰지도 보류를 남기지도 않는다.
    @Test func tokenRequestUnansweredPastTheLateReplyTimeoutIsDropped() async {
        let rig = Rig(late: .never)
        guard case .failed(.refreshFailed, nil) = await rig.refresh() else {
            Issue.record("늦은 응답의 마감이 지났는데 다른 결과로 끝났다")
            return
        }
        #expect(rig.arming.armedDurations == [OAuthTokenRefresher.requestTimeout, OAuthTokenRefresher.lateReplyTimeout])
        #expect(rig.armedWhileLocked.all == [true, false])
        #expect(await rig.tokenRequests == 1)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == Self.expiredBlob())
    }

    /// 마감 전에 온 응답은 그대로 쓰이고, 요청 마감과 되쓰기 단계의 마감은 해제된다.
    @Test func tokenRequestAnsweredBeforeItsDeadlineDisarmsIt() async {
        let rig = Rig()
        guard case .refreshed = await rig.refresh() else {
            Issue.record("마감 전에 온 응답으로 갱신되지 않았다")
            return
        }
        #expect(rig.arming.armedDurations == [OAuthTokenRefresher.requestTimeout, OAuthTokenRefresher.holdLimit])
        #expect(rig.arming.isDisarmed(0))
        #expect(rig.arming.isDisarmed(1))
    }

    /// 되쓰기 단계의 마감은 잠금을 쥔 때부터 잰 보유 상한에 울린다. 상한은 레인 CLI 의 인계 기준(7.5초)보다 짧다.
    @Test func writeBackDeadlineIsMeasuredFromTakingTheLock() async {
        let rig = Rig(duringRequest: { _, clock in clock.advance(.seconds(2)) })
        guard case .refreshed = await rig.refresh() else {
            Issue.record("예산 안에 끝난 요청의 되쓰기가 성공하지 않았다")
            return
        }
        #expect(OAuthTokenRefresher.holdLimit == .seconds(7))
        #expect(OAuthTokenRefresher.holdLimit < .milliseconds(7_500))
        #expect(rig.arming.armedDurations == [OAuthTokenRefresher.requestTimeout, .seconds(5)])
    }

    /// 되쓰기 반복이 키체인 호출에 붙들린 채 보유 상한을 맞으면, 그 호출을 기다리지 않고 블롭을 보류로 돌려준다.
    @Test func writeBackStalledAtTheHoldLimitReturnsTheBlobAsPending() async {
        let rig = Rig()
        await rig.keychain.failWrite(attempt: 1)
        // 판독 1 은 잠금 안 재읽기, 2 는 첫 되쓰기 반복, 3 은 첫 쓰기가 실패한 뒤의 두 번째 반복이다.
        let arming = rig.arming
        await rig.keychain.onRead(Self.slot, occurrence: 3, .init(run: { arming.pull(1) }))
        guard case .failed(.refreshWriteFailed, let pending?) = await rig.refresh() else {
            Issue.record("보유 상한을 맞은 되쓰기가 블롭을 보류로 돌려주지 않았다")
            return
        }
        let expected = F.liveBlob(access: F.accessCanary(2), refresh: F.refreshCanary(2),
                                  expiresAt: Self.nowMs + 3_600_000, refreshTokenExpiresAt: 1_900_000_000_000)
        #expect(pending.isSameBytes(as: expected))
        #expect(rig.arming.armedDurations == [OAuthTokenRefresher.requestTimeout, OAuthTokenRefresher.holdLimit])
        #expect(rig.arming.isDisarmed(1))
    }

    /// 잠금 안의 사전 단계가 예산을 먹어 요청이 상한까지 걸리면 예산을 넘길 때는 요청을 보내지 않는다.
    @Test func preflightThatLeavesNoRoomForTheRequestSendsNothing() async {
        let rig = Rig()
        let clock = rig.monotonic
        await rig.keychain.onRead(Self.slot, occurrence: 1, .init(run: { clock.advance(.seconds(2)) }))
        guard case .failed(.refreshFailed, nil) = await rig.refresh() else {
            Issue.record("요청이 예산 안에 끝날 수 없는데 보냈다")
            return
        }
        #expect(await rig.tokenRequests == 0)
        #expect(await rig.stored == Self.expiredBlob())
    }

    /// 대여는 기증자 슬롯 판독부터 비우기까지 레인과 기증자의 갱신 잠금을 쥔다.
    @Test func borrowHoldsBothRefreshLocksWhileItMovesTheDonorGrant() async throws {
        let fx = try BorrowFixture(trash: trash)
        let lane = URL(fileURLWithPath: fx.laneDirectory).appendingPathComponent(".oauth_refresh.lock").path
        let donor = URL(fileURLWithPath: fx.donorDirectory).appendingPathComponent(".oauth_refresh.lock").path
        let seen = CollectFlags()
        await fx.keychain.onRead(fx.donorSlot, occurrence: 1, .init(run: {
            seen.append(FileManager.default.fileExists(atPath: lane) && FileManager.default.fileExists(atPath: donor))
        }))
        try await fx.borrow()
        #expect(seen.all == [true])
        #expect(!FileManager.default.fileExists(atPath: lane))
        #expect(!FileManager.default.fileExists(atPath: donor))
    }

    /// 기증자의 갱신 잠금이 쥐어져 있으면(수집기의 갱신 중) 대여는 레인 슬롯도 기증자 슬롯도 쓰지 않는다.
    @Test func borrowYieldsToAHeldDonorRefreshLock() async throws {
        let fx = try BorrowFixture(trash: trash)
        let donorLock = URL(fileURLWithPath: fx.donorDirectory).appendingPathComponent(".oauth_refresh.lock")
        try FileManager.default.createDirectory(at: donorLock, withIntermediateDirectories: false)
        await #expect(throws: MutationFault.self) { try await fx.borrow() }
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        #expect(try await fx.access(fx.donorSlot) == "donor-acc")
        #expect(fx.phase == .intent(.park))
        #expect(FileManager.default.fileExists(atPath: donorLock.path))
    }

    // MARK: - 실제 잠금

    @Test func fileLockHeldByAnotherHolderRefusesTheBody() async throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let fresh = directory.appendingPathComponent(".oauth_refresh.lock", isDirectory: true)
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: false)
        var ran = false
        let entered = await OAuthRefreshFileLock().withLock(configDir: directory.path) { ran = true }
        #expect(!entered)
        #expect(!ran)
        #expect(FileManager.default.fileExists(atPath: fresh.path))
    }

    @Test func fileLockIsTakenAndReleased() async throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let fresh = directory.appendingPathComponent(".oauth_refresh.lock").path
        let legacy = directory.resolvingSymlinksInPath().path + ".lock"
        var heldInside = false
        let entered = await OAuthRefreshFileLock().withLock(configDir: directory.path) {
            heldInside = FileManager.default.fileExists(atPath: fresh) && FileManager.default.fileExists(atPath: legacy)
        }
        #expect(entered)
        #expect(heldInside)
        #expect(!FileManager.default.fileExists(atPath: fresh))
        #expect(!FileManager.default.fileExists(atPath: legacy))
    }

    /// 보유 중에 레인 CLI 가 두 잠금을 인계해 같은 자리에 자기 디렉터리를 만들었으면, 해제는 그것을 지우지 않는다.
    @Test func releaseLeavesLocksTheCLITookOver() async throws {
        let directory = try CollectScratch.make()
        let fresh = directory.appendingPathComponent(".oauth_refresh.lock").path
        let legacy = directory.resolvingSymlinksInPath().path + ".lock"
        defer {
            CollectScratch.remove(directory)
            _ = rmdir(legacy)
        }
        let entered = await OAuthRefreshFileLock().withLock(configDir: directory.path) {
            for path in [fresh, legacy] {
                _ = rmdir(path)
                _ = mkdir(path, 0o700)
            }
        }
        #expect(entered)
        #expect(FileManager.default.fileExists(atPath: fresh))
        #expect(FileManager.default.fileExists(atPath: legacy))
    }
}

/// 각본 전송을 감싸, 응답을 돌려주기 직전에 `hook` 을 돌린다 — 요청이 나가 있는 동안 일어나는 일을 흉내 낸다.
struct CollectHookTransport: OAuthHTTPTransport {
    let inner: ScriptedHTTPTransport
    let hook: @Sendable () async -> Void

    func send(_ request: URLRequest) async -> OAuthHTTPReply {
        let reply = await inner.send(request)
        await hook()
        return reply
    }
}

/// 각본 전송에 요청을 남긴 뒤 바로 응답하지 않고, `onSend` 를 부르고 나서 `release()` 나 취소가 올 때까지 붙든다 —
/// 요청 마감보다 늦게 오는 응답을 흉내 낸다. 풀리면 각본 응답을, 취소되면 전송 실패를 돌려준다.
final class CollectLateTransport: OAuthHTTPTransport, @unchecked Sendable {
    enum Mode: Sendable {
        /// 늦은 응답의 마감이 무장되면 응답한다.
        case answers
        /// 끝내 응답하지 않는다.
        case never
    }

    private let inner: ScriptedHTTPTransport
    private let onSend: @Sendable () -> Void
    private let lock = NSLock()
    private var released = false
    private var cancelled = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(inner: ScriptedHTTPTransport, onSend: @escaping @Sendable () -> Void) {
        self.inner = inner
        self.onSend = onSend
    }

    func release() {
        settle { $0.released = true }
    }

    func send(_ request: URLRequest) async -> OAuthHTTPReply {
        let reply = await inner.send(request)
        onSend()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                let resumeNow = released || cancelled
                if !resumeNow { waiter = continuation }
                lock.unlock()
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            settle { $0.cancelled = true }
        }
        return answered ? reply : .transportFailed
    }

    private var answered: Bool {
        lock.lock(); defer { lock.unlock() }; return released && !cancelled
    }

    private func settle(_ change: (CollectLateTransport) -> Void) {
        lock.lock()
        change(self)
        let pending = waiter
        waiter = nil
        lock.unlock()
        pending?.resume()
    }
}

/// 무장을 안쪽 시험 방아쇠에 맡기고, 무장할 때마다 그 번호로 관찰자를 부른다. 관찰자는 무장이 끝난 뒤에 불리므로
/// 그 안에서 방아쇠를 당길 수 있다.
final class CollectObservedArming: LoginDeadlineArming, @unchecked Sendable {
    private let inner: LoginTestDeadlineArming
    private let lock = NSLock()
    private var observer: (@Sendable (Int) -> Void)?

    init(inner: LoginTestDeadlineArming) {
        self.inner = inner
    }

    func observe(_ observer: @escaping @Sendable (Int) -> Void) {
        lock.lock(); self.observer = observer; lock.unlock()
    }

    func arm(after: Duration, _ fire: @escaping @Sendable () -> Void) -> any LoginDeadlineDisarming {
        let disarming = inner.arm(after: after, fire)
        let index = inner.armCount - 1
        lock.lock()
        let observer = self.observer
        lock.unlock()
        observer?(index)
        return disarming
    }
}

/// 잠금 대역이 지금 본문을 돌리고 있는지.
final class CollectHolding: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false

    var value: Bool { lock.lock(); defer { lock.unlock() }; return held }

    func set(_ value: Bool) { lock.lock(); held = value; lock.unlock() }
}

/// 손으로 움직이는 단조 시계.
final class CollectMonotonic: @unchecked Sendable {
    private let lock = NSLock()
    private let base = ContinuousClock.now
    private var offset: Duration = .zero

    var now: ContinuousClock.Instant { lock.lock(); defer { lock.unlock() }; return base.advanced(by: offset) }

    func advance(_ by: Duration) { lock.lock(); offset += by; lock.unlock() }
}

/// 두 쪽이 모두 도착했는지. 두 번째로 도착한 쪽만 참을 받는다.
final class CollectRendezvous: @unchecked Sendable {
    private let lock = NSLock()
    private var arrivals = 0

    func arrive() -> Bool { lock.lock(); defer { lock.unlock() }; arrivals += 1; return arrivals == 2 }
}

/// 판독 훅이 남긴 관찰.
final class CollectFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var flags: [Bool] = []

    func append(_ flag: Bool) { lock.lock(); flags.append(flag); lock.unlock() }

    var all: [Bool] { lock.lock(); defer { lock.unlock() }; return flags }
}

/// 정해진 답만 내는 허용 창 사전 점검 대역.
struct CollectFixedAccess: LoginCredentialAccessChecking {
    let verdict: LoginAccessVerdict

    func check(_ slot: KeychainSlot) -> LoginAccessVerdict { verdict }
}

/// 잠금 대역. 쥐어져 있거나 `admits` 번 들여보낸 뒤면 본문을 돌리지 않는다. 들어간 설정 디렉터리를 남긴다.
/// `admitMore` 로 들여보낼 횟수를 늘린다 — 다른 쓰기 주체가 잠금을 놓은 뒤다.
actor CollectTestLock: OAuthRefreshLocking {
    private let held: Bool
    private var admits: Int
    private(set) var entries: [String] = []
    nonisolated let holding = CollectHolding()

    init(held: Bool, admits: Int = .max) {
        self.held = held
        self.admits = admits
    }

    nonisolated func withLock(configDir: String, _ body: () async -> Void) async -> Bool {
        guard await enter(configDir) else { return false }
        holding.set(true)
        await body()
        holding.set(false)
        return true
    }

    func admitMore(_ count: Int) {
        admits += count
    }

    private func enter(_ configDir: String) -> Bool {
        guard !held, entries.count < admits else { return false }
        entries.append(configDir)
        return true
    }
}

/// 시험마다 새 임시 디렉터리. 시험 임시 루트 아래에 만든다.
enum CollectScratch {
    static func make() throws -> URL {
        let url = testTemporaryRoot
            .appendingPathComponent("cc-lane-collect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
