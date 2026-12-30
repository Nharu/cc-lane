import Darwin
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

    static var refreshedBlob: Data {
        F.liveBlob(access: F.accessCanary(2), refresh: F.refreshCanary(2), expiresAt: nowMs + 3_600_000,
                   refreshTokenExpiresAt: 1_900_000_000_000)
    }

    static func grant(access: String = F.accessCanary(2), refresh: String? = F.refreshCanary(2),
                      expiresIn: String = "3600", status: Int = 200) -> OAuthHTTPReply {
        var fields = "\"access_token\":\"\(access)\",\"expires_in\":\(expiresIn),\"token_type\":\"Bearer\""
        if let refresh { fields += ",\"refresh_token\":\"\(refresh)\"" }
        return .response(status: status, retryAfter: nil, body: Data("{\(fields)}".utf8))
    }

    static func target(owner: UsageSlotOwner = .own, locks: OAuthRefreshLocks = .configDir(configDir),
                       missing: UsageCollectionReason = .credentialMissing) -> OAuthRefreshTarget {
        let position = UsageSlotPosition(owner: owner)
        return OAuthRefreshTarget(slot: slot, locks: locks, position: position,
                                  judgement: UsageSlotJudgement(position: position), missing: missing)
    }

    static func target(judgement: UsageSlotJudgement, locks: OAuthRefreshLocks = .configDir(configDir))
        -> OAuthRefreshTarget {
        OAuthRefreshTarget(slot: slot, locks: locks, position: judgement.position, judgement: judgement)
    }

    /// 카나리 1 의 리프레시 토큰으로 요청해 받았으나 되쓰지 못한 블롭.
    static func pending(_ blob: Data = refreshedBlob, from owner: UsageSlotOwner = .own) -> OAuthPendingRefresh {
        OAuthPendingRefresh(position: UsageSlotPosition(owner: owner), blob: LoginRefreshBlob(blob),
                            used: LoginRefreshSecret(F.refreshCanary(1)))
    }

    struct Rig {
        let keychain: ScriptedBorrowKeychain
        let transport: ScriptedHTTPTransport
        let lock: CollectTestLock
        let monotonic: CollectMonotonic
        let arming: LoginTestDeadlineArming
        let refresher: OAuthTokenRefresher
        /// 주인 판정이 불린 차례마다 돌려줄 답. 마지막 답을 그 뒤로도 되풀이한다.
        let owners: CollectOwnerScript
        /// 무장마다 그때 갱신 잠금이 쥐어져 있었는지.
        let armedWhileLocked: CollectFlags
        private let requestAllowed: Bool
        private let presenceAllowed: Bool
        /// 갱신할 슬롯과 시도를 시작할 때의 판정. 기본은 레인이 아닌 설정 디렉터리의 자기 슬롯이다.
        var target = OAuthTokenRefresherTests.target()

        /// `judgements` 를 주면 `owners` 대신 그 판정을 차례로 답한다.
        /// `duringRequest` 는 토큰 요청이 나가 있는 동안 일어나는 일이다(응답을 돌려주기 직전에 돈다).
        /// `stalls` 면 토큰 요청은 응답하지 않고 취소될 때까지 붙들리며, 요청이 나가고 요청 마감이 무장되면 그
        /// 마감을 당긴다. `onArm` 은 무장 번호마다 불린다.
        init(blob: Data? = OAuthTokenRefresherTests.expiredBlob(), replies: [OAuthHTTPReply] = [grant()],
             verdict: LoginAccessVerdict = .readable, reader: (any LoginCredentialReading)? = nil,
             lockRefusal: ConfigDirRefreshLock.Refusal? = nil, owners: [UsageSlotOwner] = [.own],
             judgements: [UsageSlotJudgement]? = nil, requestAllowed: Bool = true,
             presenceAllowed: Bool = true, stalls: Bool = false,
             onArm: (@Sendable (Int, LoginTestDeadlineArming) -> Void)? = nil,
             duringRequest: (@Sendable (ScriptedBorrowKeychain, CollectMonotonic) async -> Void)? = nil) {
            let keychain = ScriptedBorrowKeychain(seed: blob.map { [OAuthTokenRefresherTests.slot: $0] } ?? [:])
            let monotonic = CollectMonotonic()
            let arming = LoginTestDeadlineArming()
            self.keychain = keychain
            self.monotonic = monotonic
            self.arming = arming
            self.owners = judgements.map { CollectOwnerScript(judgements: $0) } ?? CollectOwnerScript(owners)
            self.requestAllowed = requestAllowed
            self.presenceAllowed = presenceAllowed
            let transport = ScriptedHTTPTransport(replies: replies)
            self.transport = transport
            let lock = CollectTestLock(refusal: lockRefusal)
            self.lock = lock
            let access = CollectFixedAccess(verdict: verdict)
            let observed = CollectObservedArming(inner: arming)
            let armedWhileLocked = CollectFlags()
            self.armedWhileLocked = armedWhileLocked
            // 붙드는 전송이면 요청 마감은 그 무장과 요청 송신이 모두 일어난 뒤에 한 번만 당긴다 — 송신은 떨어져
            // 나간 자식 작업에서 나가 무장보다 먼저일 수도 나중일 수도 있다.
            let requestDeadline = CollectRendezvous()
            observed.observe { index in
                armedWhileLocked.append(lock.holding.value)
                if stalls, index == 0, requestDeadline.arrive() { arming.pull(0) }
                onArm?(index, arming)
            }
            let sending: any OAuthHTTPTransport
            if stalls {
                sending = CollectStalledTransport(inner: transport, onSend: {
                    if requestDeadline.arrive() { arming.pull(0) }
                })
            } else if let duringRequest {
                sending = CollectHookTransport(inner: transport, hook: { await duringRequest(keychain, monotonic) })
            } else {
                sending = transport
            }
            refresher = OAuthTokenRefresher(reader: reader ?? LoginKeychainReader(store: keychain, access: access),
                                            store: keychain, access: access, transport: sending, lock: lock,
                                            now: { OAuthTokenRefresherTests.now }, monotonic: { monotonic.now },
                                            deadlineArming: observed)
        }

        func refresh() async -> OAuthRefreshOutcome {
            let owners = owners
            let allowed = requestAllowed
            let present = presenceAllowed
            return await refresher.refresh(target, owner: { owners.next() }, requestAllowed: { allowed },
                                           presenceAllowed: { present })
        }

        func writePending(_ pending: OAuthPendingRefresh) async -> OAuthRefreshOutcome {
            let owners = owners
            return await refresher.writePending(pending, to: target, owner: { owners.next() })
        }

        var tokenRequests: Int {
            get async { await transport.requests(to: OAuthTokenRefresher.endpoint).count }
        }

        var stored: Data? {
            get async { await keychain.peek(OAuthTokenRefresherTests.slot) }
        }
    }

    // MARK: - 판정과 상수

    @Test func marginDecidesWhetherToRefresh() {
        #expect(OAuthTokenRefresher.needsRefresh(expiresAt: Self.nowMs, at: Self.now))
        #expect(OAuthTokenRefresher.needsRefresh(expiresAt: Self.nowMs + 60_000, at: Self.now))
        #expect(!OAuthTokenRefresher.needsRefresh(expiresAt: Self.nowMs + 60_001, at: Self.now))
    }

    /// 보유 상한은 갱신 요청 10초와 되쓰기 복구 세 번을 담고, 레인 CLI 가 잠금을 오래됐다고 보는 60초보다 짧다.
    /// mtime 갱신 주기는 5초보다 짧다.
    @Test func holdLimitFitsTheRequestAndThreeWriteRecoveriesUnderTheCLIStaleLimit() {
        typealias R = OAuthTokenRefresher
        #expect(R.requestTimeout == .seconds(10))
        #expect(R.requestTimeout == OAuthURLSessionTransport.timeout)
        #expect(R.writeAttempts == 3)
        #expect(R.holdLimit >= R.preRequestAllowance + R.requestTimeout + R.requestGrace
            + R.writeAttemptAllowance * R.writeAttempts)
        #expect(R.holdLimit < R.cliStaleLimit)
        #expect(R.cliStaleLimit == .seconds(60))
        #expect(ConfigDirRefreshLock.keepAliveInterval < .seconds(5))
    }

    // MARK: - 갱신과 되쓰기

    @Test func expiredTokenIsRefreshedAndOnlyTokenFieldsChange() async throws {
        let rig = Rig()
        let outcome = await rig.refresh()
        guard case .refreshed(let bearer, let credential) = outcome else {
            Issue.record("만료 토큰이 갱신되지 않았다: \(outcome)")
            return
        }
        #expect(bearer.isSameCredential(as: F.bearer(2)))
        #expect(credential == LoginRefreshCredential.fingerprint(of: Self.refreshedBlob))
        #expect(await rig.stored == Self.refreshedBlob)
        #expect(await rig.tokenRequests == 1)
        #expect(await rig.lock.entries == [Self.configDir])
        // 잠금 안에서 토큰 요청 직전과 되쓰기 직전, 두 번 주인을 판정한다.
        #expect(rig.owners.calls == 2)
    }

    @Test func requestBodyIsTheAdoptedJSONForm() async throws {
        let rig = Rig()
        _ = await rig.refresh()
        let request = try #require(await rig.transport.requests.first)
        #expect(request.url?.absoluteString == "https://platform.claude.com/v1/oauth/token")
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 10)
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
        guard case .alreadyFresh(let bearer, let credential) = await rig.refresh() else {
            Issue.record("다시 읽은 새 토큰을 쓰지 않았다")
            return
        }
        #expect(credential == LoginRefreshCredential.fingerprint(of: fresh))
        #expect(bearer.isSameCredential(as: F.bearer(3)))
        #expect(await rig.tokenRequests == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    /// 「이미 쥐어짐」은 `token-expired` 와 300초 고정 원인, 「만들 수 없음」은 `refresh-failed` 와 두 배 규칙 원인이다.
    @Test func lockRefusalsMapToTheirReasonsAndCauses() async {
        let held = Rig(lockRefusal: .alreadyHeld)
        guard case .failed(.tokenExpired, .lockAlreadyHeld, nil) = await held.refresh() else {
            Issue.record("잠금이 쥐어져 있는데 token-expired·잠금 원인으로 끝나지 않았다")
            return
        }
        let broken = Rig(lockRefusal: .cannotCreate)
        guard case .failed(.refreshFailed, .other, nil) = await broken.refresh() else {
            Issue.record("잠금을 만들 수 없는데 refresh-failed 로 끝나지 않았다")
            return
        }
        for rig in [held, broken] {
            #expect(await rig.tokenRequests == 0)
            #expect(await rig.stored == Self.expiredBlob())
            #expect(rig.owners.calls == 0)
        }
    }

    @Test func refusedLockKeepsThePendingBlob() async {
        let rig = Rig(lockRefusal: .alreadyHeld)
        guard case .failed(.tokenExpired, .lockAlreadyHeld, let kept?) = await rig.writePending(Self.pending()) else {
            Issue.record("잠금을 쥐지 못한 보류 되쓰기가 블롭을 버렸다")
            return
        }
        #expect(kept.blob.isSameBytes(as: Self.refreshedBlob))
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    @Test func promptingWriteSendsNoRequest() async {
        // 판독은 통과했으나 되쓰기 선확인의 허용 창 점검이 창을 띄울 것이라고 답한다.
        let reader = LoginScriptedCredentials(reads: [F.service(Self.name): [.blob(Self.expiredBlob())]])
        let rig = Rig(verdict: .wouldPrompt(.decryptUntrusted), reader: reader)
        guard case .failed(.credentialUnreadable, .credentialRead(.untrustedAccess, code: nil), nil) = await rig.refresh()
        else {
            Issue.record("허용 창이 뜰 되쓰기에서 credential-unreadable 로 끝나지 않았다")
            return
        }
        #expect(await rig.tokenRequests == 0)
    }

    @Test func promptingReadSendsNoRequest() async {
        let rig = Rig(verdict: .wouldPrompt(.decryptUntrusted))
        guard case .failed(.credentialUnreadable, .credentialRead(.untrustedAccess, code: nil), nil) = await rig.refresh()
        else {
            Issue.record("허용 창이 뜰 판독에서 credential-unreadable 로 끝나지 않았다")
            return
        }
        #expect(await rig.tokenRequests == 0)
    }

    /// 잠금 안의 다시 읽기와 되쓰기 선확인의 실패는 저마다의 종류와, 명령이나 API 가 돌려준 숫자를 싣는다.
    @Test func refreshFailuresCarryTheirKindAndCode() async {
        let timedOut = Rig()
        await timedOut.keychain.failReads(of: Self.slot, with: .timedOut(op: .read, budget: .seconds(2)))
        let command = Rig()
        await command.keychain.failReads(of: Self.slot, with: .securityCommandFailed(op: .read, exitCode: 51, stderr: ""))
        let native = Rig(verdict: .unknown(-25293))
        let reader = LoginScriptedCredentials(reads: [F.service(Self.name): [.blob(Self.expiredBlob())]])
        let unwritable = Rig(verdict: .unknown(-25293), reader: reader)
        let cases: [(rig: Rig, cause: UsageFailureCause, label: Comment)] = [
            (timedOut, .credentialRead(.timedOut), "판독 시간 초과"),
            (command, .credentialRead(.commandFailed, code: 51), "판독 명령 실패"),
            (native, .credentialRead(.nativeFailure, code: -25293), "판독 상태 코드"),
            (unwritable, .credentialRead(.nativeFailure, code: -25293), "되쓰기 선확인 상태 코드"),
        ]
        for (rig, expected, label) in cases {
            guard case .failed(.credentialUnreadable, let cause, nil) = await rig.refresh() else {
                Issue.record(label)
                continue
            }
            #expect(cause == expected, label)
            #expect(await rig.tokenRequests == 0, label)
        }
    }

    @Test func projectionShapesMapToTheirReasons() async {
        let dead = Rig(blob: F.deadBlob)
        guard case .failed(.tokenExpired, .other, nil) = await dead.refresh() else {
            Issue.record("죽은 표시가 token-expired 가 아니다")
            return
        }
        let idp = Rig(blob: Data("{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAt\":1,\"idpRefreshToken\":\"i\"}}".utf8))
        guard case .failed(.credentialUnreadable, .credentialRead(.unrecognized, code: nil), nil) = await idp.refresh() else {
            Issue.record("idp 리프레시 토큰을 든 자격이 credential-unreadable 이 아니다")
            return
        }
        let missing = Rig(blob: nil)
        guard case .failed(.credentialMissing, .credentialRead(.entryMissing, code: nil), nil) = await missing.refresh() else {
            Issue.record("항목이 없는데 credential-missing 이 아니다")
            return
        }
        #expect(await dead.tokenRequests == 0)
        #expect(await idp.tokenRequests == 0)
        #expect(await missing.tokenRequests == 0)
    }

    @Test(arguments: [
        OAuthTokenRefresherTests.grant(access: ""),
        OAuthTokenRefresherTests.grant(expiresIn: "0"),
        OAuthTokenRefresherTests.grant(expiresIn: "\"3600\""),
        OAuthTokenRefresherTests.grant(refresh: ""),
        OAuthHTTPReply.response(status: 200, retryAfter: nil, body: Data("nope".utf8)),
        OAuthHTTPReply.oversizedBody(status: 200),
        OAuthHTTPReply.transportFailed,
    ])
    func failedGrantLeavesTheEntryUntouched(_ reply: OAuthHTTPReply) async {
        let rig = Rig(replies: [reply])
        guard case .failed(.refreshFailed, .other, nil) = await rig.refresh() else {
            Issue.record("갱신 응답 실패가 refresh-failed 가 아니다")
            return
        }
        #expect(await rig.stored == Self.expiredBlob())
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    /// 200 이 아닌 응답은 상태 코드와 요청에 쓴 자격의 지문을 돌려준다. 본문에 grant 가 들었어도 쓰지 않는다. 자격을
    /// 거부한 답은 400·401·403·404 뿐이고, 상한을 넘은 본문은 읽을 수 없는 응답이라 거부가 아니다.
    @Test(arguments: [
        (OAuthTokenRefresherTests.grant(status: 400), 400, true),
        (OAuthTokenRefresherTests.grant(status: 401), 401, true),
        (OAuthTokenRefresherTests.grant(status: 403), 403, true),
        (OAuthTokenRefresherTests.grant(status: 404), 404, true),
        (OAuthTokenRefresherTests.grant(status: 408), 408, false),
        (OAuthTokenRefresherTests.grant(status: 429), 429, false),
        (OAuthTokenRefresherTests.grant(status: 500), 500, false),
        (OAuthTokenRefresherTests.grant(status: 503), 503, false),
        (OAuthHTTPReply.oversizedBody(status: 400), 400, false),
        (OAuthHTTPReply.oversizedBody(status: 502), 502, false),
    ])
    func httpFailureCarriesTheStatusAndWhetherItRejectsTheCredential(_ reply: OAuthHTTPReply, _ status: Int,
                                                                     _ rejects: Bool) async {
        let rig = Rig(replies: [reply])
        guard case .httpFailed(let actual, let credential, let rejected) = await rig.refresh() else {
            Issue.record("200 이 아닌 응답이 상태 코드로 끝나지 않았다")
            return
        }
        #expect(actual == status)
        #expect(rejected == rejects)
        #expect(credential == LoginRefreshCredential.fingerprint(of: Self.expiredBlob()))
        #expect(await rig.stored == Self.expiredBlob())
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    // MARK: - 기기 상태

    /// 기기가 쓰이지 않으면 토큰 요청을 보내지 않는다. 수명 마감 때문인 거절보다 먼저 가리므로 원인이 섞이지 않는다.
    /// 이미 받은 grant 의 보류 되쓰기는 막지 않는다.
    @Test(arguments: [true, false])
    func inactiveDeviceSendsNoRequestButAPendingWriteStillLands(requestAllowed: Bool) async {
        let rig = Rig(requestAllowed: requestAllowed, presenceAllowed: false)
        guard case .failed(.tokenExpired, .deviceInactive, nil) = await rig.refresh() else {
            Issue.record("기기가 쓰이지 않는데 그 원인으로 끝나지 않았다")
            return
        }
        #expect(await rig.tokenRequests == 0)
        #expect(await rig.stored == Self.expiredBlob())

        guard case .refreshed(_, let credential) = await rig.writePending(Self.pending()) else {
            Issue.record("기기가 쓰이지 않아도 보류 블롭은 되써야 한다")
            return
        }
        #expect(credential == LoginRefreshCredential.fingerprint(of: Self.refreshedBlob))
        #expect(await rig.stored == Self.refreshedBlob)
        #expect(await rig.tokenRequests == 0)
    }

    // MARK: - 수명 마감 정지

    /// 수명 마감이 가까우면 새 갱신 요청을 시작하지 않는다. 이미 받은 grant 의 보류 되쓰기는 막지 않는다.
    @Test func lifetimeStopSendsNoNewRequestButAPendingWriteStillLands() async {
        let rig = Rig(requestAllowed: false)
        guard case .failed(.tokenExpired, .other, nil) = await rig.refresh() else {
            Issue.record("수명 마감이 가까운데 갱신 요청을 보냈다")
            return
        }
        #expect(await rig.tokenRequests == 0)
        #expect(await rig.stored == Self.expiredBlob())

        guard case .refreshed = await rig.writePending(Self.pending()) else {
            Issue.record("수명 마감이 가까워도 보류 블롭은 되써야 한다")
            return
        }
        #expect(await rig.stored == Self.refreshedBlob)
    }

    // MARK: - 되쓰기 실패 복구

    @Test func writeFailureRetriesThreeTimesThenHoldsTheBlob() async throws {
        let rig = Rig()
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        guard case .failed(.refreshWriteFailed, .other, let pending?) = await rig.refresh() else {
            Issue.record("세 번 실패한 되쓰기가 보류 블롭을 돌려주지 않았다")
            return
        }
        #expect(await rig.keychain.totalWriteAttempts == 3)
        #expect(await rig.stored == Self.expiredBlob())
        #expect(pending.blob.isSameBytes(as: Self.refreshedBlob))

        // 다음 회차는 갱신 요청 없이 보류 블롭부터 되쓴다.
        let next = await rig.writePending(pending)
        guard case .refreshed(let bearer, _) = next else {
            Issue.record("보류 블롭의 되쓰기가 성공하지 않았다: \(next)")
            return
        }
        #expect(bearer.isSameCredential(as: F.bearer(2)))
        #expect(await rig.tokenRequests == 1)
        #expect(await rig.stored == Self.refreshedBlob)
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
        let pending = Self.pending(Self.expiredBlob())
        guard case .alreadyFresh(let bearer, let credential) = await rig.writePending(pending) else {
            Issue.record("항목이 이미 새 토큰인데 보류 블롭을 덮어썼다")
            return
        }
        #expect(credential == LoginRefreshCredential.fingerprint(of: fresh))
        #expect(bearer.isSameCredential(as: F.bearer(4)))
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    // MARK: - 자격의 주인

    /// 잠금을 쥔 뒤의 판정이 서지 않으면(다른 계정 것·확인 불가) 요청도 되쓰기도 하지 않는다.
    @Test(arguments: [UsageSlotOwner.other, .unknown])
    func ownerNotConfirmedInsideTheLockStopsTheRefresh(_ owner: UsageSlotOwner) async {
        let rig = Rig(owners: [owner])
        guard case .failed(.tokenExpired, .ownershipUnconfirmed, nil) = await rig.refresh() else {
            Issue.record("주인을 확인하지 못한 슬롯을 갱신했다")
            return
        }
        #expect(await rig.tokenRequests == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == Self.expiredBlob())

        let pending = Self.pending()
        guard case .failed(.tokenExpired, .ownershipUnconfirmed, let kept?) = await rig.writePending(pending) else {
            Issue.record("주인을 확인하지 못한 슬롯에 보류 블롭을 되썼거나 보류를 버렸다")
            return
        }
        #expect(kept.blob.isSameBytes(as: Self.refreshedBlob))
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == Self.expiredBlob())
    }

    /// 남의 것이 된 슬롯에 새 토큰이 들었으면(대여가 넣은 기증자 자격) 그 토큰을 이 계정의 새 토큰으로 돌려주지
    /// 않고, 보류 블롭도 버리지 않는다.
    @Test func freshTokenInATakenSlotIsNotReturnedAndThePendingBlobIsKept() async {
        let donor = F.liveBlob(access: F.accessCanary(6), refresh: F.refreshCanary(6), expiresAt: Self.nowMs + 600_000)
        let rig = Rig(blob: donor, owners: [.other])
        guard case .failed(.tokenExpired, .ownershipUnconfirmed, nil) = await rig.refresh() else {
            Issue.record("남의 것이 된 슬롯의 새 토큰을 이 계정의 것으로 돌려줬다")
            return
        }
        let pending = Self.pending()
        guard case .failed(.tokenExpired, .ownershipUnconfirmed, let kept?) = await rig.writePending(pending) else {
            Issue.record("남의 것이 된 슬롯의 새 토큰을 보고 보류 블롭을 버렸다")
            return
        }
        #expect(kept.blob.isSameBytes(as: Self.refreshedBlob))
        #expect(await rig.tokenRequests == 0)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == donor)
    }

    /// 토큰 요청 직전에는 그 계정 것이었으나 되쓰기 직전 판정이 서지 않으면, 되쓰지 않고 받은 grant 를 보류로 둔다.
    @Test(arguments: [UsageSlotOwner.other, .unknown])
    func ownerLostBeforeTheWriteBackKeepsTheGrantAsPending(_ owner: UsageSlotOwner) async {
        let rig = Rig(owners: [.own, owner])
        guard case .failed(.tokenExpired, .ownershipUnconfirmed, let pending?) = await rig.refresh() else {
            Issue.record("되쓰기 직전 주인 판정이 서지 않았는데 되썼거나 grant 를 버렸다")
            return
        }
        #expect(pending.blob.isSameBytes(as: Self.refreshedBlob))
        #expect(await rig.tokenRequests == 1)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == Self.expiredBlob())
        #expect(rig.owners.calls == 2)
    }

    // MARK: - 갱신 중에 시작된 차용

    private static func marked(_ borrow: String?, owner: UsageSlotOwner = .own, seat: UsageSlotPosition.Seat? = nil,
                               linkedLane: String = "", generations: [String: Int64] = [:],
                               checksParking: Bool = false) -> UsageSlotJudgement {
        UsageSlotJudgement(
            position: UsageSlotPosition(owner: owner, seat: seat, linkedLane: linkedLane,
                                        marks: UsageSlotPosition.Marks(generations: generations, borrow: borrow)),
            checksParking: checksParking)
    }

    /// 기증자의 토큰 요청이 나가 있는 동안 차용이 기록을 열거나 단계를 옮겨도, 자격은 아직 이 슬롯에 있으므로
    /// 회전한 토큰을 되쓴다.
    @Test(arguments: [nil, "n intent/admit"] as [String?], ["n intent/admit", "n intent/park", "m intent/park", nil])
    func borrowRecordThatMovesDuringTheRequestDoesNotStopTheWriteBack(before: String?, after: String?) async {
        var rig = Rig(judgements: [Self.marked(before), Self.marked(after)])
        rig.target = Self.target(judgement: Self.marked(before))
        guard case .refreshed(let bearer, _) = await rig.refresh() else {
            Issue.record("대여 표식만 달라졌는데 회전한 토큰을 되쓰지 않았다")
            return
        }
        #expect(bearer.isSameCredential(as: F.bearer(2)))
        #expect(await rig.stored == Self.refreshedBlob)
        #expect(await rig.tokenRequests == 1)
    }

    /// 대여 표식이 달라졌어도 다른 쓰기 주체가 바꾼 슬롯은 덮지 않는다.
    @Test func movedBorrowRecordDoesNotOverwriteARewrittenSlot() async {
        let cli = F.liveBlob(access: F.accessCanary(5), refresh: F.refreshCanary(5), expiresAt: Self.nowMs + 600_000)
        var rig = Rig(judgements: [Self.marked(nil), Self.marked("n intent/park")],
                      duringRequest: { keychain, _ in await keychain.plant(cli, in: OAuthTokenRefresherTests.slot) })
        rig.target = Self.target(judgement: Self.marked(nil))
        guard case .failed(.refreshWriteFailed, _, nil) = await rig.refresh() else {
            Issue.record("요청 중 바뀐 슬롯을 덮었거나 보류 블롭을 남겼다")
            return
        }
        #expect(await rig.stored == cli)
        #expect(await rig.keychain.totalWriteAttempts == 0)
    }

    /// 대여 표식 말고 다른 것이 함께 달라졌으면 자격이 이 슬롯을 떠났을 수 있다. 되쓰지 않고 보류로 둔다.
    @Test func anyOtherMovedMarkStillKeepsTheGrantAsPending() async {
        let before = Self.marked(nil, generations: ["cc": 4])
        let borrow = "n intent/park"
        let moved = [
            Self.marked(borrow, owner: .unknown, generations: ["cc": 4]),
            Self.marked(borrow, owner: .donorLane(configDir: "/lanes/cc"), generations: ["cc": 4]),
            Self.marked(borrow, seat: UsageSlotPosition.Seat(configDir: "/lanes/cc", lane: "cc"),
                        generations: ["cc": 4]),
            Self.marked(borrow, linkedLane: "cc", generations: ["cc": 4]),
            Self.marked(borrow, generations: ["cc": 5]),
            Self.marked(borrow, generations: ["cc": 4], checksParking: true),
        ]
        for after in moved {
            var rig = Rig(judgements: [before, after])
            rig.target = Self.target(judgement: before)
            guard case .failed(.tokenExpired, .ownershipUnconfirmed, let pending?) = await rig.refresh() else {
                Issue.record("자격이 떠났을 수 있는 슬롯에 되썼거나 grant 를 버렸다: \(after)")
                continue
            }
            #expect(pending.blob.isSameBytes(as: Self.refreshedBlob))
            #expect(await rig.keychain.totalWriteAttempts == 0)
        }
    }

    /// 볼트 잠금을 쥔 갱신 중에는 차용이 기록을 옮길 수 없다. 표식이 달라졌으면 잠금을 잃은 것이라 되쓰지 않는다.
    @Test func movedBorrowRecordUnderTheVaultLockKeepsTheGrantAsPending() async {
        let holder = OAuthVaultHolder(accountID: "a", lane: "cc")
        for locks in [OAuthRefreshLocks.vault(holder), .vaultThenConfigDir(holder, Self.configDir)] {
            var rig = Rig(judgements: [Self.marked(nil), Self.marked("n intent/park")])
            rig.target = Self.target(judgement: Self.marked(nil), locks: locks)
            guard case .failed(.tokenExpired, .ownershipUnconfirmed, .some) = await rig.refresh() else {
                Issue.record("볼트 잠금 아래에서 표식이 달라졌는데 되썼거나 grant 를 버렸다: \(locks)")
                continue
            }
            #expect(await rig.keychain.totalWriteAttempts == 0)
        }
    }

    /// 보류를 되쓰는 동안 대여 표식만 달라졌으면, 슬롯이 요청에 쓴 토큰을 들었을 때만 되쓴다.
    @Test func pendingIsWrittenThroughAMovedBorrowRecordOnlyOverTheUsedToken() async {
        let judged = [Self.marked("n intent/park")]
        var same = Rig(judgements: judged)
        same.target = Self.target(judgement: Self.marked(nil))
        guard case .refreshed = await same.writePending(Self.pending()) else {
            Issue.record("대여 표식만 달라졌는데 보류를 되쓰지 않았다")
            return
        }
        #expect(await same.stored == Self.refreshedBlob)
        #expect(await same.tokenRequests == 0)

        let stale = F.liveBlob(access: F.accessCanary(3), refresh: F.refreshCanary(3), expiresAt: Self.nowMs - 1)
        var other = Rig(blob: stale, judgements: judged)
        other.target = Self.target(judgement: Self.marked(nil))
        guard case .failed(.tokenExpired, .other, nil) = await other.writePending(Self.pending()) else {
            Issue.record("다른 토큰이 든 슬롯에 보류를 되썼거나 보류를 남겼다")
            return
        }
        #expect(await other.stored == stale)
        #expect(await other.keychain.totalWriteAttempts == 0)
    }

    // MARK: - 다른 쓰기 주체와 보유 상한

    /// 요청이 나가 있는 동안 다른 쓰기 주체가 슬롯을 바꿨으면, 그 바이트를 덮지 않고 보류도 남기지 않는다.
    @Test func slotRewrittenDuringTheRequestIsNotOverwritten() async {
        let cli = F.liveBlob(access: F.accessCanary(5), refresh: F.refreshCanary(5), expiresAt: Self.nowMs + 600_000)
        let rig = Rig(duringRequest: { keychain, _ in await keychain.plant(cli, in: OAuthTokenRefresherTests.slot) })
        guard case .failed(.refreshWriteFailed, _, nil) = await rig.refresh() else {
            Issue.record("요청 중 바뀐 슬롯을 덮었거나 보류 블롭을 남겼다")
            return
        }
        #expect(await rig.tokenRequests == 1)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == cli)
    }

    /// 요청이 보유 상한을 다 쓰고 돌아오면(레인 CLI 가 잠금을 인계했을 수 있다) 되쓰지 않고 새 블롭을 보류로 든다.
    @Test func holdLimitSpentDuringTheRequestWritesNothingAndKeepsTheBlob() async {
        let rig = Rig(duringRequest: { _, clock in clock.advance(OAuthTokenRefresher.holdLimit) })
        guard case .failed(.refreshWriteFailed, _, let pending?) = await rig.refresh() else {
            Issue.record("보유 상한을 넘긴 뒤에 되썼다")
            return
        }
        #expect(pending.blob.isSameBytes(as: Self.refreshedBlob))
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == Self.expiredBlob())
    }

    /// 토큰 요청은 요청 상한에 여유를 더한 마감과 경주한다. 마감까지 응답이 없으면 되쓰지도 보류를 남기지도 않는다.
    @Test func tokenRequestUnansweredByItsDeadlineIsDropped() async {
        let rig = Rig(stalls: true)
        guard case .failed(.refreshFailed, .other, nil) = await rig.refresh() else {
            Issue.record("요청 마감이 지났는데 다른 결과로 끝났다")
            return
        }
        #expect(rig.arming.armedDurations == [OAuthTokenRefresher.requestTimeout + OAuthTokenRefresher.requestGrace])
        #expect(rig.armedWhileLocked.all == [true])
        #expect(await rig.tokenRequests == 1)
        #expect(await rig.keychain.totalWriteAttempts == 0)
        #expect(await rig.stored == Self.expiredBlob())
    }

    /// 마감 전에 온 응답은 그대로 쓰이고, 요청 마감과 되쓰기 단계의 마감은 잠금 안에서 무장되고 해제된다.
    @Test func tokenRequestAnsweredBeforeItsDeadlineDisarmsIt() async {
        let rig = Rig()
        guard case .refreshed = await rig.refresh() else {
            Issue.record("마감 전에 온 응답으로 갱신되지 않았다")
            return
        }
        #expect(rig.arming.armedDurations == [OAuthTokenRefresher.requestTimeout + OAuthTokenRefresher.requestGrace,
                                              OAuthTokenRefresher.holdLimit])
        #expect(rig.armedWhileLocked.all == [true, true])
        #expect(rig.arming.isDisarmed(0))
        #expect(rig.arming.isDisarmed(1))
    }

    /// 되쓰기 단계의 마감은 잠금을 쥔 때부터 잰 보유 상한에 울린다.
    @Test func writeBackDeadlineIsMeasuredFromTakingTheLock() async {
        let rig = Rig(duringRequest: { _, clock in clock.advance(.seconds(2)) })
        guard case .refreshed = await rig.refresh() else {
            Issue.record("상한 안에 끝난 요청의 되쓰기가 성공하지 않았다")
            return
        }
        #expect(rig.arming.armedDurations == [OAuthTokenRefresher.requestTimeout + OAuthTokenRefresher.requestGrace,
                                              OAuthTokenRefresher.holdLimit - .seconds(2)])
    }

    /// 되쓰기 반복이 키체인 호출에 붙들린 채 보유 상한을 맞으면, 그 호출을 기다리지 않고 블롭을 보류로 돌려준다.
    @Test func writeBackStalledAtTheHoldLimitReturnsTheBlobAsPending() async {
        let rig = Rig()
        await rig.keychain.failWrite(attempt: 1)
        // 판독 1 은 잠금 안 재읽기, 2 는 첫 되쓰기 반복, 3 은 첫 쓰기가 실패한 뒤의 두 번째 반복이다.
        let arming = rig.arming
        await rig.keychain.onRead(Self.slot, occurrence: 3, .init(run: { arming.pull(1) }))
        guard case .failed(.refreshWriteFailed, _, let pending?) = await rig.refresh() else {
            Issue.record("보유 상한을 맞은 되쓰기가 블롭을 보류로 돌려주지 않았다")
            return
        }
        #expect(pending.blob.isSameBytes(as: Self.refreshedBlob))
        #expect(rig.arming.isDisarmed(1))
    }

    /// 잠금 안의 사전 단계가 요청 전 몫을 다 쓰면 요청을 보내지 않는다 — 보낸 요청은 리프레시 토큰을 소모한다.
    @Test func preflightThatLeavesNoRoomForTheRequestSendsNothing() async {
        let rig = Rig()
        let clock = rig.monotonic
        await rig.keychain.onRead(Self.slot, occurrence: 1, .init(run: {
            clock.advance(OAuthTokenRefresher.preRequestAllowance + .seconds(1))
        }))
        guard case .failed(.refreshFailed, .other, nil) = await rig.refresh() else {
            Issue.record("요청이 상한 안에 끝날 수 없는데 보냈다")
            return
        }
        #expect(await rig.tokenRequests == 0)
        #expect(await rig.stored == Self.expiredBlob())
    }

    // MARK: - 대여와의 경합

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

    /// 수집기가 기증자의 갱신 잠금을 쥔 동안 대여가 오면, 대여는 「이미 쥐어짐」으로 멈추고 어느 슬롯도 쓰지 않는다.
    @Test func borrowYieldsWhileTheCollectorHoldsTheDonorRefreshLock() async throws {
        let fx = try BorrowFixture(trash: trash)
        let result = await ConfigDirRefreshLock.withLock(configDir: fx.donorDirectory) { _ in
            await #expect(throws: MutationFault.self) { try await fx.borrow() }
        }
        guard case .success = result else {
            Issue.record("수집기 쪽 잠금을 쥐지 못했다")
            return
        }
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        #expect(try await fx.access(fx.donorSlot) == "donor-acc")
        #expect(fx.phase == .intent(.park))
    }

    /// 수집기가 레인의 갱신 잠금을 쥔 동안 대여가 오면 같은 식으로 멈춘다.
    @Test func borrowYieldsWhileTheCollectorHoldsTheLaneRefreshLock() async throws {
        let fx = try BorrowFixture(trash: trash)
        let result = await ConfigDirRefreshLock.withLock(configDir: fx.laneDirectory) { _ in
            await #expect(throws: MutationFault.self) { try await fx.borrow() }
        }
        guard case .success = result else {
            Issue.record("수집기 쪽 잠금을 쥐지 못했다")
            return
        }
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        #expect(try await fx.access(fx.donorSlot) == "donor-acc")
        #expect(fx.phase == .intent(.park))
    }

    /// 기증자의 토큰 요청이 나가 있는 동안 온 차용은 기록만 남기고 물러나고, 갱신은 회전한 토큰을 기증자 슬롯에
    /// 되쓴다. 판정은 차용이 남긴 실제 기록으로 한다.
    @Test func donorRefreshWritesBackWhenABorrowStartsDuringTheRequest() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.keychain.write(Self.expiredBlob(), to: fx.donorSlot)
        let donor = try #require(fx.inventory.first { $0.id == "u1" })
        let owner: @Sendable () -> UsageSlotJudgement = {
            UsageSlotRecords(borrow: fx.records.read(), pool: .absent, backups: [:])
                .judgement(of: donor, laneConfigRoots: fx.env.laneConfigRoots)
        }
        let transport = CollectHookTransport(inner: ScriptedHTTPTransport(replies: [Self.grant()]), hook: {
            await #expect(throws: MutationFault.self) { try await fx.borrow() }
        })
        let access = CollectFixedAccess(verdict: .readable)
        // 잠금을 쥔 동안 협력 풀을 기다린 시간이 보유 시간 예산을 쓰지 않게 멈춘 시계로 잰다.
        let monotonic = CollectMonotonic()
        let refresher = OAuthTokenRefresher(reader: LoginKeychainReader(store: fx.keychain, access: access),
                                            store: fx.keychain, access: access, transport: transport,
                                            lock: OAuthRefreshFileLock(), now: { Self.now },
                                            monotonic: { monotonic.now },
                                            deadlineArming: LoginTestDeadlineArming())
        let before = owner()
        let target = OAuthRefreshTarget(slot: fx.donorSlot, locks: .configDir(fx.donorDirectory),
                                        position: before.position, judgement: before)
        let outcome = await refresher.refresh(target, owner: owner, requestAllowed: { true },
                                              presenceAllowed: { true })
        guard case .refreshed = outcome else {
            Issue.record("차용이 기록을 남긴 뒤 회전한 토큰을 되쓰지 않았다: \(outcome)")
            return
        }
        #expect(fx.phase == .intent(.park))
        #expect(owner() != before)
        #expect(await fx.keychain.peek(fx.donorSlot) == Self.refreshedBlob)
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
    }

    // MARK: - 실제 잠금

    @Test func fileLockHeldByAnotherHolderRefusesTheBody() async throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let fresh = directory.appendingPathComponent(".oauth_refresh.lock", isDirectory: true)
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: false)
        let ran = CollectFlags()
        let refusal = await OAuthRefreshFileLock().withLock(.configDir(directory.path)) { ran.append(true) }
        #expect(refusal == .alreadyHeld)
        #expect(ran.all.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fresh.path))
    }

    @Test func fileLockThatCannotBeCreatedRefusesTheBody() async throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let missing = directory.appendingPathComponent("absent", isDirectory: true).path
        let ran = CollectFlags()
        let refusal = await OAuthRefreshFileLock().withLock(.configDir(missing)) { ran.append(true) }
        #expect(refusal == .cannotCreate)
        #expect(ran.all.isEmpty)
    }

    @Test func fileLockIsTakenAndReleased() async throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let fresh = directory.appendingPathComponent(".oauth_refresh.lock").path
        let legacy = directory.resolvingSymlinksInPath().path + ".lock"
        let heldInside = CollectFlags()
        let refusal = await OAuthRefreshFileLock().withLock(.configDir(directory.path)) {
            heldInside.append(FileManager.default.fileExists(atPath: fresh) && FileManager.default.fileExists(atPath: legacy))
        }
        #expect(refusal == nil)
        #expect(heldInside.all == [true])
        #expect(!FileManager.default.fileExists(atPath: fresh))
        #expect(!FileManager.default.fileExists(atPath: legacy))
    }

    /// 수집기가 쥔 동안 레인 CLI 가 같은 잠금을 잡으려 하면 「이미 있음」을 받고 기다린다. 쥔 쪽은 잠금 디렉터리의
    /// mtime 을 주기마다 올려, CLI 가 그 잠금을 오래됐다고 보지 않게 한다.
    @Test func holderKeepsTheLockFreshWhileTheCLIWaits() async throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let fresh = directory.appendingPathComponent(".oauth_refresh.lock").path
        let legacy = directory.resolvingSymlinksInPath().path + ".lock"
        let old = Date(timeIntervalSinceNow: -600)
        let result = await ConfigDirRefreshLock.withLock(configDir: directory.path) { holding -> [Bool] in
            #expect(mkdir(fresh, 0o700) == -1 && errno == EEXIST)
            for path in [fresh, legacy] {
                try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
            }
            holding.keepAlive(every: .milliseconds(50))
            await OffPool.pause(.milliseconds(400))
            return [fresh, legacy].map { path in
                let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
                return (modified ?? old).timeIntervalSince(old) > 300
            }
        }
        guard case .success(let refreshed) = result else {
            Issue.record("잠금을 쥐지 못했다")
            return
        }
        #expect(refreshed == [true, true])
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
        let refusal = await OAuthRefreshFileLock().withLock(.configDir(directory.path)) {
            for path in [fresh, legacy] {
                _ = rmdir(path)
                _ = mkdir(path, 0o700)
            }
        }
        #expect(refusal == nil)
        #expect(FileManager.default.fileExists(atPath: fresh))
        #expect(FileManager.default.fileExists(atPath: legacy))
    }

    // MARK: - 볼트 잠금

    static let holder = OAuthVaultHolder(accountID: "work", lane: "cc")

    /// 상한 안에 조건이 참이 되면 참. 토큰 요청과 되쓰기는 협력 풀의 태스크에서 돌아 풀이 포화되면 그만큼 늦으므로,
    /// 그 앞의 단계만 이 창으로 기다린다. 요청이 나간 것은 전송 대역이 여는 관문으로 기다린다.
    static func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await condition() { return true }
            await OffPool.pause(.milliseconds(10))
        }
        return await condition()
    }

    private static func holderFile(_ directory: URL) -> URL {
        directory.appendingPathComponent("cc-lane.lock.holder")
    }

    /// 쥔 동안 다른 보유자는 잠금을 얻지 못하고 사이드카가 이 수집기를 가리킨다. 끝나면 둘 다 풀린다.
    @Test func vaultLockIsHeldWithItsHolderSidecarOnlyForTheBody() async throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let other = try LaneLock(vaultDirectory: directory)
        let excluded = CollectFlags()
        let described = CollectFlags()
        let refusal = await OAuthRefreshFileLock(vaultDirectory: directory).withLock(.vault(Self.holder)) {
            excluded.append((try? other.acquireExclusive(within: .zero)) == .timedOut)
            let data = (try? Data(contentsOf: Self.holderFile(directory))) ?? Data()
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            described.append(object?["slug"] as? String == "work" && object?["lane"] as? String == "cc"
                && object?["actor"] as? String == "usage-collector" && object?["pid"] as? Int == Int(getpid()))
        }
        #expect(refusal == nil)
        #expect(excluded.all == [true])
        #expect(described.all == [true])
        #expect(!FileManager.default.fileExists(atPath: Self.holderFile(directory).path))
        #expect(try other.acquireExclusive(within: .zero) == .acquired)
        try other.release()
    }

    /// 재결속·차용이 볼트 잠금을 쥐고 있으면 기다리지 않고 「이미 쥐어짐」으로 물러난다.
    @Test func vaultLockHeldElsewhereRefusesTheBody() async throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let other = try LaneLock(vaultDirectory: directory)
        #expect(try other.acquireExclusive(within: .zero) == .acquired)
        // 설정 디렉터리는 없는 경로다 — 볼트 잠금을 먼저 시도하므로 「만들 수 없음」이 아니라 「이미 쥐어짐」이다.
        let absent = directory.appendingPathComponent("absent", isDirectory: true).path
        let ran = CollectFlags()
        for locks in [OAuthRefreshLocks.vault(Self.holder), .vaultThenConfigDir(Self.holder, absent)] {
            let refusal = await OAuthRefreshFileLock(vaultDirectory: directory).withLock(locks) { ran.append(true) }
            #expect(refusal == .alreadyHeld)
        }
        #expect(ran.all.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: Self.holderFile(directory).path))
        try other.release()
    }

    @Test func vaultLockThatCannotBeOpenedRefusesTheBody() async throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let ran = CollectFlags()
        for vault in [nil, directory.appendingPathComponent("absent", isDirectory: true)] {
            let refusal = await OAuthRefreshFileLock(vaultDirectory: vault).withLock(.vault(Self.holder)) {
                ran.append(true)
            }
            #expect(refusal == .cannotCreate)
        }
        #expect(ran.all.isEmpty)
    }

    /// 볼트 잠금을 얻고 레인 디렉터리 잠금을 얻지 못하면 볼트 잠금과 사이드카까지 놓고 물러난다.
    @Test func laneDirectoryLockHeldElsewhereAlsoReleasesTheVaultLock() async throws {
        let directory = try CollectScratch.make()
        defer { CollectScratch.remove(directory) }
        let vault = directory.appendingPathComponent("vault", isDirectory: true)
        let lane = directory.appendingPathComponent("lane", isDirectory: true)
        let fresh = lane.appendingPathComponent(".oauth_refresh.lock", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        let ran = CollectFlags()
        let lock = OAuthRefreshFileLock(vaultDirectory: vault)
        #expect(await lock.withLock(.vaultThenConfigDir(Self.holder, lane.path)) { ran.append(true) } == .alreadyHeld)
        #expect(ran.all.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: Self.holderFile(vault).path))
        #expect(try LaneLock(vaultDirectory: vault).probe() == .free)

        try FileManager.default.removeItem(at: fresh)
        let other = try LaneLock(vaultDirectory: vault)
        let both = CollectFlags()
        let refusal = await lock.withLock(.vaultThenConfigDir(Self.holder, lane.path)) {
            both.append((try? other.acquireExclusive(within: .zero)) == .timedOut
                && FileManager.default.fileExists(atPath: fresh.path))
        }
        #expect(refusal == nil)
        #expect(both.all == [true])
    }

    // MARK: - 볼트 잠금이 드는 갱신의 차례

    private static func parkedRig(duringRequest: (@Sendable () async -> Void)? = nil) -> Rig {
        var rig = Rig(owners: [.parked], duringRequest: { _, _ in await duringRequest?() })
        rig.target = target(owner: .parked, locks: .vault(holder))
        return rig
    }

    /// 앞선 갱신이 잠금을 쥔 동안 온 갱신은 잠금을 시도하지 않고 기다렸다가, 차례가 오면 잠금 안에서 다시 읽는다.
    @Test func vaultRefreshesRunOneAtATime() async {
        let sent = LoginHangGate()
        let gate = LoginHangGate()
        let rig = Self.parkedRig {
            sent.open()
            await gate.wait()
        }
        async let first = rig.refresh()
        await sent.wait()
        #expect(await rig.tokenRequests == 1)
        async let second = rig.refresh()
        #expect(await Self.eventually { await rig.refresher.turns.waitingCount == 1 })
        #expect(await rig.lock.taken.count == 1)
        gate.open()
        guard case .refreshed = await first, case .alreadyFresh = await second else {
            Issue.record("줄을 선 두 갱신이 갱신과 재판독으로 끝나지 않았다")
            return
        }
        #expect(await rig.lock.taken == [.vault(Self.holder), .vault(Self.holder)])
        #expect(await rig.tokenRequests == 1)
    }

    /// 기다리는 동안 취소된 갱신은 잠금도 요청도 하지 않고 차례를 넘긴다.
    @Test func refreshCancelledWhileWaitingPassesItsTurn() async {
        let sent = LoginHangGate()
        let gate = LoginHangGate()
        let rig = Self.parkedRig {
            sent.open()
            await gate.wait()
        }
        async let first = rig.refresh()
        await sent.wait()
        #expect(await rig.tokenRequests == 1)
        let cancelled = await withTaskGroup(of: OAuthRefreshOutcome.self) { group in
            group.addTask { await rig.refresh() }
            #expect(await Self.eventually { await rig.refresher.turns.waitingCount == 1 })
            group.cancelAll()
            gate.open()
            return await group.next()
        }
        guard case .failed(.tokenExpired, .other, nil)? = cancelled, case .refreshed = await first else {
            Issue.record("취소된 갱신이 요청 없이 끝나지 않았거나 앞선 갱신을 깨뜨렸다")
            return
        }
        #expect(await rig.lock.taken.count == 1)
        guard case .alreadyFresh = await rig.refresh() else {
            Issue.record("취소된 갱신이 차례를 넘기지 않았다")
            return
        }
        #expect(await rig.tokenRequests == 1)
    }

    /// 차례를 얻었으나 회차 상한을 넘겼으면 잠금도 요청도 하지 않고 차례를 넘긴다.
    @Test func turnThatComesTooLateStartsNothing() async {
        let rig = Self.parkedRig()
        let owners = rig.owners
        guard case .failed(.tokenExpired, .other, nil) = await rig.refresher.refresh(
            rig.target, owner: { owners.next() }, requestAllowed: { true }, presenceAllowed: { true },
            turnAllowed: { false }) else {
            Issue.record("늦게 온 차례의 갱신이 시작됐다")
            return
        }
        #expect(await rig.lock.taken.isEmpty)
        #expect(await rig.tokenRequests == 0)
        guard case .refreshed = await rig.refresh() else {
            Issue.record("늦게 온 차례를 넘기지 않았다")
            return
        }
    }

    /// 레인이 아닌 설정 디렉터리의 갱신은 볼트 잠금을 쓰지 않으므로 줄을 서지 않는다.
    @Test func configDirRefreshDoesNotWaitForATurn() async {
        let rig = Rig()
        await rig.refresher.turns.take()
        async let outcome = rig.refresh()
        // 차례가 아직 쥐어진 채로 잠금에 들어갔으면 줄을 서지 않은 것이다.
        #expect(await Self.eventually { await rig.lock.taken.count == 1 })
        #expect(await rig.refresher.turns.waitingCount == 0)
        await rig.refresher.turns.pass()
        guard case .refreshed = await outcome else {
            Issue.record("설정 디렉터리의 갱신이 끝나지 않았다")
            return
        }
        #expect(await rig.stored == Self.refreshedBlob)
    }

    // MARK: - 자격이 옮겨 간 뒤의 보류

    /// 자격이 다른 슬롯으로 옮겨 갔고 그 슬롯이 요청에 쓴 리프레시 토큰을 아직 들었으면, 토큰 칸만 옮겨 쓴다.
    @Test func pendingFollowsTheCredentialToItsNewSlot() async {
        let other: Int64 = 1_950_000_000_000
        let rig = Rig(blob: Self.expiredBlob(refreshTokenExpiresAt: other))
        guard case .refreshed(let bearer, let credential) = await rig.writePending(Self.pending(from: .parked)) else {
            Issue.record("옮겨 간 슬롯에 보류를 되쓰지 않았다")
            return
        }
        #expect(bearer.isSameCredential(as: F.bearer(2)))
        let expected = F.liveBlob(access: F.accessCanary(2), refresh: F.refreshCanary(2),
                                  expiresAt: Self.nowMs + 3_600_000, refreshTokenExpiresAt: other)
        #expect(credential == LoginRefreshCredential.fingerprint(of: expected))
        #expect(await rig.stored == expected)
        #expect(await rig.tokenRequests == 0)
    }

    @Test func movedPendingThatCannotBeWrittenRemembersTheNewSlot() async {
        let rig = Rig()
        for attempt in 1...3 { await rig.keychain.failWrite(attempt: attempt) }
        guard case .failed(.refreshWriteFailed, .other, let kept?) = await rig.writePending(Self.pending(from: .parked))
        else {
            Issue.record("되쓰지 못한 보류를 버렸다")
            return
        }
        #expect(kept.position == rig.target.position)
        #expect(kept.blob.isSameBytes(as: Self.refreshedBlob))
        #expect(await rig.stored == Self.expiredBlob())
    }

    /// 옮겨 간 슬롯이 다른 리프레시 토큰을 들었으면 보류는 그 자격의 것이 아니다. 덮지 않고 버린다.
    @Test func pendingIsDroppedWhenTheNewSlotHoldsAnotherToken() async {
        let fresh = F.liveBlob(access: F.accessCanary(3), refresh: F.refreshCanary(3), expiresAt: Self.nowMs + 600_000)
        let live = Rig(blob: fresh)
        guard case .alreadyFresh(let bearer, let credential) = await live.writePending(Self.pending(from: .parked)) else {
            Issue.record("옮겨 간 슬롯의 새 토큰을 쓰지 않았다")
            return
        }
        #expect(credential == LoginRefreshCredential.fingerprint(of: fresh))
        #expect(bearer.isSameCredential(as: F.bearer(3)))

        let stale = F.liveBlob(access: F.accessCanary(3), refresh: F.refreshCanary(3), expiresAt: Self.nowMs - 1)
        let expired = Rig(blob: stale)
        guard case .failed(.tokenExpired, .other, nil) = await expired.writePending(Self.pending(from: .parked)) else {
            Issue.record("다른 토큰이 든 슬롯에 보류를 되썼거나 보류를 남겼다")
            return
        }
        #expect(await expired.stored == stale)
        for rig in [live, expired] { #expect(await rig.keychain.totalWriteAttempts == 0) }
    }

    /// 옮겨 간 슬롯을 읽지 못하거나 쓸 수 없으면 되쓰지도 버리지도 않는다.
    @Test func pendingIsKeptWhenTheNewSlotCannotBeReadOrWritten() async {
        func kept(_ outcome: OAuthRefreshOutcome, _ reason: UsageCollectionReason, _ cause: UsageFailureCause,
                  _ label: Comment) {
            guard case .failed(let actual, let actualCause, let pending?) = outcome else {
                Issue.record(label)
                return
            }
            #expect(actual == reason, label)
            #expect(actualCause == cause, label)
            #expect(pending.position == UsageSlotPosition(owner: .parked), label)
            #expect(pending.blob.isSameBytes(as: Self.refreshedBlob), label)
        }
        let pending = Self.pending(from: .parked)

        let dead = Rig(blob: F.deadBlob)
        kept(await dead.writePending(pending), .credentialUnreadable, .pendingCredential(.unrecognized), "죽은 표시")
        #expect(await dead.stored == F.deadBlob)

        var missing = Rig(blob: nil)
        missing.target = Self.target(missing: .credentialUnreadable)
        kept(await missing.writePending(pending), .credentialUnreadable, .pendingCredential(.entryMissing), "항목 없음")

        let unreadable = Rig(verdict: .wouldPrompt(.decryptUntrusted))
        kept(await unreadable.writePending(pending), .refreshWriteFailed, .pendingCredential(.untrustedAccess), "판독 실패")

        let failing = Rig()
        await failing.keychain.failReads(of: Self.slot, with: .securityCommandFailed(op: .read, exitCode: 51, stderr: ""))
        kept(await failing.writePending(pending), .refreshWriteFailed, .pendingCredential(.commandFailed, code: 51),
             "판독 명령 실패")

        let reader = LoginScriptedCredentials(reads: [F.service(Self.name): [.blob(Self.expiredBlob())]])
        let unwritable = Rig(verdict: .wouldPrompt(.decryptUntrusted), reader: reader)
        kept(await unwritable.writePending(pending), .refreshWriteFailed, .pendingCredential(.untrustedAccess), "쓰기 거부")
        for rig in [dead, missing, unreadable, failing, unwritable] {
            #expect(await rig.keychain.totalWriteAttempts == 0)
        }
    }

    // MARK: - 재결속과의 경합

    private static let rebindToB = MutationRequest(intent: .rebind(lane: .cc, targetSlug: "b"), precondition: .none,
                                                   actor: .cli, coalescingKey: .rebind(.cc))

    /// 재결속 픽스처의 레인 슬롯을 실제 잠금으로 갱신하는 갱신기와 그 대상. 잠금을 쥔 동안 협력 풀을
    /// 기다린 시간이 보유 시간 예산을 쓰지 않게 멈춘 시계로 잰다.
    private static func laneRefresh(_ fx: RebindFixture, transport: any OAuthHTTPTransport)
        -> (refresher: OAuthTokenRefresher, target: OAuthRefreshTarget) {
        let access = CollectFixedAccess(verdict: .readable)
        let monotonic = CollectMonotonic()
        let refresher = OAuthTokenRefresher(reader: LoginKeychainReader(store: fx.keychain, access: access),
                                            store: fx.keychain, access: access, transport: transport,
                                            lock: OAuthRefreshFileLock(vaultDirectory: fx.lockDirectory),
                                            now: { now },
                                            monotonic: { monotonic.now },
                                            deadlineArming: LoginTestDeadlineArming())
        let position = UsageSlotPosition(owner: .own)
        let target = OAuthRefreshTarget(
            slot: fx.liveSlot,
            locks: .vaultThenConfigDir(OAuthVaultHolder(accountID: "a", lane: "cc"), fx.laneDirectory(.cc).path),
            position: position, judgement: UsageSlotJudgement(position: position))
        return (refresher, target)
    }

    /// 갱신 요청이 나가 있는 동안 온 재결속은 잠금 경합으로 물러난다. 갱신이 끝난 뒤의 재결속은 새 토큰을 파킹한다.
    @Test func rebindYieldsToARunningLaneRefresh() async throws {
        let fx = try RebindFixture(trash: trash)
        try await fx.keychain.write(Self.expiredBlob(), to: fx.liveSlot)
        let coordinator = try fx.coordinator(fx.mechanism(), config: CoordinatorConfig(
            lockAcquireBudget: .milliseconds(50), debounceWindow: .zero))
        let during = OutcomeSink()
        let transport = CollectHookTransport(inner: ScriptedHTTPTransport(replies: [Self.grant()]), hook: {
            during.set(await coordinator.runBlocking(Self.rebindToB))
        })
        let (refresher, target) = Self.laneRefresh(fx, transport: transport)
        let outcome = await refresher.refresh(target, owner: { target.judgement }, requestAllowed: { true },
                                              presenceAllowed: { true })
        guard case .refreshed = outcome else {
            Issue.record("재결속이 끼어든 갱신이 끝나지 않았다: \(outcome)")
            return
        }
        guard case .fault(.lockHeldByOtherProcess(let contention))? = during.value else {
            Issue.record("갱신 중의 재결속이 물러나지 않았다: \(String(describing: during.value))")
            return
        }
        #expect(contention?.holderPid == getpid())
        #expect(try fx.binding()?.slug == "a")

        guard case .applied = await coordinator.runBlocking(Self.rebindToB) else {
            Issue.record("갱신이 끝난 뒤의 재결속이 적용되지 않았다")
            return
        }
        let parked = try await fx.credential(fx.parking("a"))
        #expect(RebindFixture.string(parked, "claudeAiOauth", "accessToken") == F.accessCanary(2))
    }

    /// 재결속이 슬롯을 쓰는 동안 온 갱신은 요청 없이 물러난다.
    @Test func laneRefreshYieldsToARunningRebind() async throws {
        let fx = try RebindFixture(trash: trash)
        try await fx.keychain.write(Self.expiredBlob(), to: fx.liveSlot)
        let transport = ScriptedHTTPTransport(replies: [Self.grant()])
        let (refresher, target) = Self.laneRefresh(fx, transport: transport)
        let yielded = CollectFlags()
        let live = fx.liveSlot
        let keychain = ObservedKeychain(fx.keychain) { moment in
            guard moment == .beforeWrite(live) else { return }
            let outcome = await refresher.refresh(target, owner: { target.judgement }, requestAllowed: { true },
                                                  presenceAllowed: { true })
            guard case .failed(.tokenExpired, .lockAlreadyHeld, nil) = outcome else { return yielded.append(false) }
            yielded.append(true)
        }
        let coordinator = try fx.coordinator(fx.mechanism(keychain: keychain))
        guard case .applied = await coordinator.runBlocking(Self.rebindToB) else {
            Issue.record("재결속이 적용되지 않았다")
            return
        }
        #expect(yielded.all == [true])
        #expect(await transport.requests.isEmpty)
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

/// 각본 전송에 요청을 남긴 뒤 응답하지 않고 취소될 때까지 붙든다. 요청을 남긴 직후 `onSend` 를 부른다. 취소되면
/// 전송 실패를 돌려준다.
final class CollectStalledTransport: OAuthHTTPTransport, @unchecked Sendable {
    private let inner: ScriptedHTTPTransport
    private let onSend: @Sendable () -> Void
    private let lock = NSLock()
    private var cancelled = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(inner: ScriptedHTTPTransport, onSend: @escaping @Sendable () -> Void = {}) {
        self.inner = inner
        self.onSend = onSend
    }

    func send(_ request: URLRequest) async -> OAuthHTTPReply {
        _ = await inner.send(request)
        onSend()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                let resumeNow = cancelled
                if !resumeNow { waiter = continuation }
                lock.unlock()
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            lock.lock()
            cancelled = true
            let pending = waiter
            waiter = nil
            lock.unlock()
            pending?.resume()
        }
        return .transportFailed
    }
}

/// 두 사건 중 나중에 도착한 쪽만 참을 받는다.
final class CollectRendezvous: @unchecked Sendable {
    private let lock = NSLock()
    private var arrived = 0

    /// 이번 도착이 두 번째면 참.
    func arrive() -> Bool {
        lock.lock(); defer { lock.unlock() }
        arrived += 1
        return arrived == 2
    }
}

/// 위치 판정의 각본. 차례마다 다음 답을 내고, 다 쓰면 마지막 답을 되풀이한다. 불린 횟수를 센다.
final class CollectOwnerScript: @unchecked Sendable {
    private let lock = NSLock()
    private let answers: [UsageSlotJudgement]
    private var count = 0

    init(judgements: [UsageSlotJudgement]) {
        answers = judgements.isEmpty ? [UsageSlotJudgement(position: UsageSlotPosition(owner: .own))] : judgements
    }

    convenience init(_ answers: [UsageSlotOwner]) {
        self.init(judgements: answers.map { UsageSlotJudgement(position: UsageSlotPosition(owner: $0)) })
    }

    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }

    func next() -> UsageSlotJudgement {
        lock.lock(); defer { lock.unlock() }
        let answer = answers[min(count, answers.count - 1)]
        count += 1
        return answer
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

/// 잠금 대역. `refusal` 이 있으면 본문을 돌리지 않고 그 까닭을 돌려준다. 들어간 잠금과 그 설정 디렉터리를 남긴다.
actor CollectTestLock: OAuthRefreshLocking {
    private let refusal: ConfigDirRefreshLock.Refusal?
    private(set) var taken: [OAuthRefreshLocks] = []
    var entries: [String] {
        taken.compactMap {
            switch $0 {
            case .configDir(let directory), .vaultThenConfigDir(_, let directory): return directory
            case .vault: return nil
            }
        }
    }
    nonisolated let holding = CollectHolding()

    init(refusal: ConfigDirRefreshLock.Refusal? = nil) {
        self.refusal = refusal
    }

    nonisolated func withLock(_ locks: OAuthRefreshLocks,
                              _ body: () async -> Void) async -> ConfigDirRefreshLock.Refusal? {
        if let refusal = await enter(locks) { return refusal }
        holding.set(true)
        await body()
        holding.set(false)
        return nil
    }

    private func enter(_ locks: OAuthRefreshLocks) -> ConfigDirRefreshLock.Refusal? {
        if let refusal { return refusal }
        taken.append(locks)
        return nil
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
