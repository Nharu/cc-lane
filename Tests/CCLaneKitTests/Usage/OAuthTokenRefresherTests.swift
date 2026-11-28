import Foundation
import Testing
@testable import CCLaneKit

/// 토큰 갱신기. 키체인은 인메모리 대역, 전송 계층은 각본 대역, 잠금은 대역과 임시 디렉터리의 실제 잠금이다.
@Suite(.offPool) struct OAuthTokenRefresherTests {
    private typealias F = LoginFixtures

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
        let refresher: OAuthTokenRefresher

        init(blob: Data? = OAuthTokenRefresherTests.expiredBlob(), replies: [OAuthHTTPReply] = [grant()],
             verdict: LoginAccessVerdict = .readable, reader: (any LoginCredentialReading)? = nil,
             lockHeld: Bool = false) {
            keychain = ScriptedBorrowKeychain(seed: blob.map { [OAuthTokenRefresherTests.slot: $0] } ?? [:])
            transport = ScriptedHTTPTransport(replies: replies)
            lock = CollectTestLock(held: lockHeld)
            let access = CollectFixedAccess(verdict: verdict)
            refresher = OAuthTokenRefresher(reader: reader ?? LoginKeychainReader(store: keychain, access: access),
                                            store: keychain, access: access, transport: transport, lock: lock,
                                            now: { OAuthTokenRefresherTests.now })
        }

        func refresh() async -> OAuthRefreshOutcome {
            await refresher.refresh(slot: OAuthTokenRefresherTests.slot, configDir: OAuthTokenRefresherTests.configDir)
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
        let next = await rig.refresher.writePending(pending, slot: Self.slot, configDir: Self.configDir)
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
        guard case .alreadyFresh(let bearer) = await rig.refresher.writePending(pending, slot: Self.slot,
                                                                                 configDir: Self.configDir) else {
            Issue.record("항목이 이미 새 토큰인데 보류 블롭을 덮어썼다")
            return
        }
        #expect(bearer.isSameCredential(as: F.bearer(4)))
        #expect(await rig.keychain.totalWriteAttempts == 0)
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
}

/// 정해진 답만 내는 허용 창 사전 점검 대역.
struct CollectFixedAccess: LoginCredentialAccessChecking {
    let verdict: LoginAccessVerdict

    func check(_ slot: KeychainSlot) -> LoginAccessVerdict { verdict }
}

/// 잠금 대역. 쥐어져 있으면 본문을 돌리지 않는다. 들어간 설정 디렉터리를 남긴다.
actor CollectTestLock: OAuthRefreshLocking {
    private let held: Bool
    private(set) var entries: [String] = []

    init(held: Bool) {
        self.held = held
    }

    nonisolated func withLock(configDir: String, _ body: () async -> Void) async -> Bool {
        guard await enter(configDir) else { return false }
        await body()
        return true
    }

    private func enter(_ configDir: String) -> Bool {
        guard !held else { return false }
        entries.append(configDir)
        return true
    }
}

/// 시험마다 새 임시 디렉터리.
enum CollectScratch {
    static func make() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-collect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
