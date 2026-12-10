import Foundation

// 쉬는 계정의 만료된 액세스 토큰을 갱신해 그 계정의 키체인 항목에 되써 넣는다. 이 수집 경로에서 되돌릴 수
// 없는 행위는 이것 하나라, 다음을 모두 지킨다.
// - 리프레시 토큰 원값은 갱신 전용 판독 형(`LoginRefreshCredential`)에서만 꺼내고 이 파일 밖으로 건네지
//   않는다. 결과 값은 액세스 토큰(`LoginBearerToken`)과 가린 블롭만 싣는다.
// - 갱신 잠금 둘을 대여 기전과 같은 함수로 쥐고, 잠금 안에서 항목을 다시 읽는다. 그사이 Claude Code 가
//   갱신했으면 그 토큰을 쓰고 요청을 보내지 않는다. 다시 읽은 자격을 쓰기 전에(이미 새 토큰이어도) 그 슬롯이
//   아직 이 계정의 것인지(대여·재결속) 잠금 안에서 다시 묻고, 아니면 그 토큰을 돌려주지도, 요청도 되쓰기도
//   하지 않는다. 보류 블롭은 그대로 돌려준다.
// - 잠금 보유를 레인 CLI 의 인계 기준(7.5초)보다 짧게 묶는다. 토큰 요청은 갱신기가 직접 무장한 5초 마감과
//   경주시키고, 되쓰기 단계 전체는 잠금을 쥔 때부터 7초에 울리는 마감과 경주시킨다. 어느 마감이든 울리면
//   잠금 아래 기다림을 거기서 끝낸다. 6초 예산을 넘긴 뒤에는 요청도 되쓰기 반복도 새로 시작하지 않는다.
//   되쓰기마다 직전에 슬롯을 다시 읽어, 잠금 아래에서 읽은 바이트 그대로일 때만 쓴다 — 다르면 다른 쓰기
//   주체가 그사이 썼으므로 덮지 않는다.
// - 요청 마감이 울려도 이미 보낸 요청은 취소하지 않는다. 서버가 처리했으면 리프레시 토큰이 회전돼 응답의
//   grant 만이 유효한 자격이므로, 잠금을 놓은 뒤 응답을 끝까지(최대 10초 더) 받고, grant 가 오면 같은 시도
//   안에서 잠금을 다시 쥐어 소유 재확인과 되쓰기 직전 비교를 거쳐 되쓴다. 비교 기준은 그 grant 가 나온 원래
//   바이트다. 다시 쥘 잠금이 쥐어져 있거나 되쓰기가 실패할 때만 블롭을 보류로 돌려준다. 늦은 응답을 기다리는
//   동안(최대 10초)은 레인 CLI 의 인계 기준을 지키려고 잠금을 놓아 두므로, 그 창 동안 슬롯에는 서버가 폐기했을
//   수 있는 리프레시 토큰이 남고 잠금은 Claude Code 의 갱신과 대여 변경을 막지 않는다.
// - 되쓰기가 가능한지(항목 존재·키체인 잠금 해제·허용 창 사전 점검)를 요청 전에 확인한다. 허용 창이 뜰
//   되쓰기면 요청을 보내지 않는다.
// - 치환은 토큰 칸의 값 구간만 바꾼다. 응답에 새 리프레시 토큰이 없으면 저장된 리프레시 토큰과 그 만료
//   참고값은 바이트 그대로다.
// - 되쓰기가 실패하거나 결과가 모호하면 같은 블롭으로 재커밋하고 다시 읽어 견주기를 보유 상한 안에서 세
//   번까지 한다. 그래도 안 되면 새 블롭을 호출자 메모리에만 돌려주고, 다음 회차는 요청 없이 그 블롭의
//   되쓰기부터 한다.

/// 갱신 잠금을 쥐는 이음매. 잠금을 얻지 못하면 `body` 를 하지 않고 `false` 를 돌려준다.
protocol OAuthRefreshLocking: Sendable {
    func withLock(configDir: String, _ body: () async -> Void) async -> Bool
}

/// 프로덕션 잠금. 대여 기전의 잠금 함수를 그대로 쓴다 — 사본을 만들지 않는다.
struct OAuthRefreshFileLock: OAuthRefreshLocking {
    func withLock(configDir: String, _ body: () async -> Void) async -> Bool {
        var entered = false
        do {
            try await KeychainBorrowMechanism.withRefreshLock(configDir: configDir, whenHeld: {}) {
                entered = true
                await body()
            }
        } catch {
            return entered
        }
        return true
    }
}

/// 갱신 한 번의 결과.
enum OAuthRefreshOutcome: Sendable {
    /// 갱신하고 되써 넣었다.
    case refreshed(LoginBearerToken)
    /// 잠금 안에서 다시 읽으니 이미 새 토큰이었다. 요청을 보내지 않았다.
    case alreadyFresh(LoginBearerToken)
    /// 갱신하지 못했다. `pending` 은 갱신 응답을 받았으나 되쓰지 못한 새 블롭이다.
    case failed(UsageCollectionReason, pending: LoginRefreshBlob?)
    /// 잠금이 쥐어져 있었다. 갱신하지 않았다.
    case lockHeld
}

struct OAuthTokenRefresher: Sendable {
    static let endpoint = URL(string: "https://platform.claude.com/v1/oauth/token")!
    /// Claude Code 의 공개 client id.
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    /// 이만큼 안에 만료되는 토큰도 갱신한다(ms).
    static let expiryMarginMilliseconds: Int64 = 60_000
    /// 한 시도 안의 되쓰기 상한.
    static let writeAttempts = 3
    /// 토큰 요청을 잠금 아래에서 기다리는 시간 상한. 요청의 유휴 시간 제한으로도 싣지만, 잠금 아래 기다림은
    /// 갱신기가 이 값으로 무장한 마감이 묶는다 — 전송 세션의 리소스 시간 제한(사용량 전송은 10초)에 기대지 않는다.
    static let requestTimeout: Duration = .seconds(5)
    /// 요청 마감 뒤, 잠금을 놓고 나서 그 요청의 응답을 더 기다리는 상한. 사용량 전송의 리소스 시간 제한과 같다.
    static let lateReplyTimeout: Duration = .seconds(10)
    /// 잠금을 쥔 뒤 이만큼이 지나면 토큰 요청도 되쓰기 반복도 새로 시작하지 않는다.
    static let holdBudget: Duration = .seconds(6)
    /// 잠금 보유의 상한. 되쓰기 단계는 잠금을 쥔 때부터 이 시각에 울리는 마감과 경주해, 키체인 호출이 멈춰도
    /// 그때 블롭을 보류로 돌려주고 잠금을 놓는다. 레인 CLI 는 7.5초 넘게 멈춘 cc-lane 잠금을 인계하므로 그보다
    /// 짧게 둔다.
    static let holdLimit: Duration = .seconds(7)

    let reader: any LoginCredentialReading
    let store: any KeychainStore
    let access: any LoginCredentialAccessChecking
    let transport: any OAuthHTTPTransport
    let lock: any OAuthRefreshLocking
    let now: @Sendable () -> Date
    /// 잠금 보유 시간을 재는 단조 시계. 벽시계가 움직여도 예산이 늘지 않는다.
    let monotonic: @Sendable () -> ContinuousClock.Instant
    /// 토큰 요청의 마감을 무장한다. 프로덕션은 협력 스레드풀과 무관한 DispatchSource 타이머다.
    let deadlineArming: any LoginDeadlineArming

    init(reader: any LoginCredentialReading, store: any KeychainStore, access: any LoginCredentialAccessChecking,
         transport: any OAuthHTTPTransport, lock: any OAuthRefreshLocking = OAuthRefreshFileLock(),
         now: @escaping @Sendable () -> Date = { Date() },
         monotonic: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
         deadlineArming: any LoginDeadlineArming = LoginDispatchDeadlineArming()) {
        self.reader = reader
        self.store = store
        self.access = access
        self.transport = transport
        self.lock = lock
        self.now = now
        self.monotonic = monotonic
        self.deadlineArming = deadlineArming
    }

    /// 만료됐거나 여유 안에 만료되는가.
    static func needsRefresh(expiresAt: Int64, at now: Date) -> Bool {
        expiresAt <= milliseconds(now) + expiryMarginMilliseconds
    }

    /// 잠금 안에서 다시 읽고, 여전히 만료면 갱신해 되써 넣는다. `ownsSlot` 은 잠금 안에서 다시 읽은 자격을
    /// 쓰기 전(이미 새 토큰을 돌려주기 전 포함)에 다시 묻는 소유 판독이다 — 회차 시작 뒤에 대여·재결속이 그
    /// 슬롯에 다른 계정의 자격을 넣었으면 거짓이다.
    func refresh(slot: KeychainSlot, configDir: String, ownsSlot: @Sendable () -> Bool) async
        -> OAuthRefreshOutcome {
        var held = HeldRefresh.settled(.lockHeld)
        let entered = await lock.withLock(configDir: configDir) {
            held = await refreshHoldingLock(slot, enteredAt: monotonic(), ownsSlot: ownsSlot)
        }
        guard entered else { return .lockHeld }
        switch held {
        case .settled(let outcome):
            return outcome
        case .late(let sending, let credential):
            switch await settleLateReply(sending, credential: credential) {
            case .failed(let failed):
                return failed
            case .blob(let next):
                return await writeLateGrant(next, expected: credential.blob, slot: slot, configDir: configDir,
                                            ownsSlot: ownsSlot)
            }
        }
    }

    /// 지난 회차에 되쓰지 못한 블롭을 갱신 요청 없이 다시 되써 넣는다. `ownsSlot` 은 `refresh` 와 같다.
    func writePending(_ pending: LoginRefreshBlob, slot: KeychainSlot, configDir: String,
                      ownsSlot: @Sendable () -> Bool) async -> OAuthRefreshOutcome {
        var outcome = OAuthRefreshOutcome.lockHeld
        let entered = await lock.withLock(configDir: configDir) {
            outcome = await writePendingHoldingLock(pending, slot: slot, enteredAt: monotonic(), ownsSlot: ownsSlot)
        }
        return entered ? outcome : .lockHeld
    }

    // MARK: - 잠금 안

    /// 잠금 안에서 끝난 결과, 또는 요청 마감이 울려 잠금을 놓은 뒤 응답을 마저 받아야 하는 보낸 요청.
    private enum HeldRefresh {
        case settled(OAuthRefreshOutcome)
        case late(Task<OAuthHTTPReply, Never>, credential: LoginRefreshCredential)
    }

    private func refreshHoldingLock(_ slot: KeychainSlot, enteredAt: ContinuousClock.Instant,
                                    ownsSlot: @Sendable () -> Bool) async -> HeldRefresh {
        let credential: LoginRefreshCredential
        switch await rereadForRefresh(slot) {
        case .done(.alreadyFresh(let token)):
            // 슬롯의 새 토큰이 대여가 넣은 기증자 자격일 수 있다 — 소유가 서야 돌려준다.
            guard ownsSlot() else { return .settled(.failed(.tokenExpired, pending: nil)) }
            return .settled(.alreadyFresh(token))
        case .done(let outcome):
            return .settled(outcome)
        case .expired(let read):
            credential = read
        }
        guard ownsSlot() else { return .settled(.failed(.tokenExpired, pending: nil)) }
        if let refused = await writeRefusal(slot) { return .settled(.failed(refused, pending: nil)) }
        // 요청이 상한까지 걸려도 예산 안에 끝나야 보낸다 — 보낸 요청은 저장된 리프레시 토큰을 소모한다.
        guard monotonic() - enteredAt + Self.requestTimeout <= Self.holdBudget else {
            return .settled(.failed(.refreshFailed, pending: nil))
        }

        let transport = self.transport
        let request = Self.makeRequest(credential.refresh)
        let sending = Task.detached { await transport.send(request) }
        guard let reply = await reply(of: sending, within: Self.requestTimeout) else {
            return .late(sending, credential: credential)
        }
        switch Self.nextBlob(from: reply, receivedAt: now(), replacingTokensIn: credential) {
        case .failed(let failed):
            return .settled(failed)
        case .blob(let next):
            return .settled(await commit(next, expected: credential.blob, slot: slot, enteredAt: enteredAt))
        }
    }

    /// 요청 마감 뒤에 잠금 밖에서 응답을 마저 받아, grant 로 토큰 칸만 바꾼 블롭을 만든다. 이 상한 안에도 응답이
    /// 없으면 요청을 취소하고 버린다.
    private func settleLateReply(_ sending: Task<OAuthHTTPReply, Never>,
                                 credential: LoginRefreshCredential) async -> NextBlob {
        guard let reply = await reply(of: sending, within: Self.lateReplyTimeout) else {
            sending.cancel()
            return .failed(.failed(.refreshFailed, pending: nil))
        }
        return Self.nextBlob(from: reply, receivedAt: now(), replacingTokensIn: credential)
    }

    /// 마감 뒤에 받은 grant 의 블롭을 같은 시도 안에서 잠금을 다시 쥐고 되쓴다. `expected` 는 그 grant 가 나온
    /// 원래 바이트(첫 잠금 아래에서 읽은 블롭)라, 늦은 창 동안 다른 쓰기 주체가 슬롯을 바꿨으면 덮지 않는다.
    /// 잠금이 쥐어져 있으면 되쓰지 않고 블롭을 보류로 돌려준다.
    private func writeLateGrant(_ next: LoginRefreshBlob, expected: LoginRefreshBlob, slot: KeychainSlot,
                                configDir: String, ownsSlot: @Sendable () -> Bool) async -> OAuthRefreshOutcome {
        var outcome = OAuthRefreshOutcome.failed(.refreshWriteFailed, pending: next)
        let entered = await lock.withLock(configDir: configDir) {
            outcome = await writeLateGrantHoldingLock(next, expected: expected, slot: slot, enteredAt: monotonic(),
                                                      ownsSlot: ownsSlot)
        }
        return entered ? outcome : .failed(.refreshWriteFailed, pending: next)
    }

    private func writeLateGrantHoldingLock(_ next: LoginRefreshBlob, expected: LoginRefreshBlob, slot: KeychainSlot,
                                           enteredAt: ContinuousClock.Instant,
                                           ownsSlot: @Sendable () -> Bool) async -> OAuthRefreshOutcome {
        guard ownsSlot() else { return .failed(.tokenExpired, pending: next) }
        if let refused = await writeRefusal(slot) {
            return .failed(refused == .credentialMissing ? refused : .refreshWriteFailed, pending: next)
        }
        return await commit(next, expected: expected, slot: slot, enteredAt: enteredAt)
    }

    private enum NextBlob {
        case blob(LoginRefreshBlob)
        case failed(OAuthRefreshOutcome)
    }

    /// 응답의 grant 로 토큰 칸만 바꾼 블롭. grant 가 아니면 `refresh-failed`, 치환하지 못하면 보류 없는
    /// `refresh-write-failed` 다.
    private static func nextBlob(from reply: OAuthHTTPReply, receivedAt: Date,
                                 replacingTokensIn credential: LoginRefreshCredential) -> NextBlob {
        guard let grant = parseGrant(reply) else { return .failed(.failed(.refreshFailed, pending: nil)) }
        let expiresAt = milliseconds(receivedAt) + grant.expiresInSeconds * 1000
        guard let next = LoginRefreshCredential.replacingTokens(in: credential.blob, accessToken: grant.accessToken,
                                                                expiresAt: expiresAt,
                                                                refreshToken: grant.refreshToken) else {
            return .failed(.failed(.refreshWriteFailed, pending: nil))
        }
        return .blob(next)
    }

    private func writePendingHoldingLock(_ pending: LoginRefreshBlob, slot: KeychainSlot,
                                         enteredAt: ContinuousClock.Instant,
                                         ownsSlot: @Sendable () -> Bool) async -> OAuthRefreshOutcome {
        let current: Data
        switch await reader.read(slot) {
        case .entryMissing:
            return .failed(.credentialMissing, pending: pending)
        case .failed:
            return .failed(.refreshWriteFailed, pending: pending)
        case .blob(let data):
            current = data
        }
        // 소유를 새 토큰 판정보다 먼저 묻는다 — 슬롯의 새 토큰이 대여가 넣은 기증자 자격이면, 그것을 이 계정이
        // 새로워진 것으로 읽어 유일한 유효 리프레시 토큰을 든 보류 블롭을 버리게 된다.
        guard ownsSlot() else { return .failed(.tokenExpired, pending: pending) }
        // 그사이 항목이 새 토큰을 갖게 됐으면(사람이 다시 로그인한 경우 등) 그것을 쓰고 보류를 버린다.
        if case .live(let live) = LoginCredentialProjection.project(current),
           !Self.needsRefresh(expiresAt: live.expiresAt, at: now()) {
            return .alreadyFresh(live.bearer)
        }
        if let refused = await writeRefusal(slot) {
            return .failed(refused == .credentialMissing ? refused : .refreshWriteFailed, pending: pending)
        }
        return await commit(pending, expected: LoginRefreshBlob(current), slot: slot, enteredAt: enteredAt)
    }

    private enum Reread {
        case done(OAuthRefreshOutcome)
        case expired(LoginRefreshCredential)
    }

    private func rereadForRefresh(_ slot: KeychainSlot) async -> Reread {
        let blob: Data
        switch await reader.read(slot) {
        case .entryMissing:
            return .done(.failed(.credentialMissing, pending: nil))
        case .failed:
            return .done(.failed(.credentialUnreadable, pending: nil))
        case .blob(let data):
            blob = data
        }
        switch LoginRefreshCredential.read(blob) {
        case .dead:
            return .done(.failed(.tokenExpired, pending: nil))
        case .unrecognized:
            return .done(.failed(.credentialUnreadable, pending: nil))
        case .credential(let credential):
            guard Self.needsRefresh(expiresAt: credential.expiresAt, at: now()) else {
                guard case .live(let live) = LoginCredentialProjection.project(blob) else {
                    return .done(.failed(.credentialUnreadable, pending: nil))
                }
                return .done(.alreadyFresh(live.bearer))
            }
            return .expired(credential)
        }
    }

    /// 되쓰기를 막는 사유. 쓸 수 있으면 `nil`.
    private func writeRefusal(_ slot: KeychainSlot) async -> UsageCollectionReason? {
        do {
            guard try await store.entryExists(slot) else { return .credentialMissing }
            guard try await store.probeLockStatus(slot) == .unlocked else { return .credentialUnreadable }
        } catch {
            return .credentialUnreadable
        }
        switch access.check(slot) {
        case .readable:
            return nil
        case .entryMissing:
            return .credentialMissing
        case .wouldPrompt, .unknown:
            return .credentialUnreadable
        }
    }

    /// 되쓰기마다 직전에 슬롯을 다시 읽는다. 이미 새 블롭이면 커밋된 것이고(앞 쓰기가 실패를 돌려줬어도 반영된
    /// 경우), 잠금 아래에서 읽은 바이트(`expected`)와 다르면 다른 쓰기 주체가 그사이 쓴 것이라 덮지 않고 보류도
    /// 남기지 않는다. 같을 때만 쓴다. 세 번 안에 확인되지 않거나, 보유 예산을 넘겼거나, 슬롯을 읽지 못하면
    /// 블롭을 보류로 돌려준다.
    ///
    /// 되쓰기 단계 전체는 잠금을 쥔 때부터 `holdLimit` 에 울리는 마감과 경주한다. 키체인 호출은 취소를 따르지
    /// 않으므로, 마감이 이기면 그 호출을 기다리지 않고 블롭을 보류로 돌려준다. 버린 반복은 진행 중인 호출만
    /// 마치고 읽기도 쓰기도 새로 시작하지 않는다. 진행 중이던 쓰기가 나중에 반영되면, 다음 회차의 보류
    /// 되쓰기가 슬롯을 다시 읽어 새 토큰으로 보고 보류를 버린다.
    private func commit(_ next: LoginRefreshBlob, expected: LoginRefreshBlob, slot: KeychainSlot,
                        enteredAt: ContinuousClock.Instant) async -> OAuthRefreshOutcome {
        guard case .live(let live) = LoginCredentialProjection.project(next.revealedBytes) else {
            return .failed(.refreshWriteFailed, pending: nil)
        }
        let deadline = LoginBatchDeadline()
        let armed = deadlineArming.arm(after: Self.holdLimit - (monotonic() - enteredAt)) { deadline.fire() }
        let bearer = live.bearer
        let raced = await deadline.race { _ in
            await self.writeBack(next, bearer: bearer, expected: expected, slot: slot, enteredAt: enteredAt,
                                 deadline: deadline)
        }
        armed.disarm()
        return raced.value ?? .failed(.refreshWriteFailed, pending: next)
    }

    private func writeBack(_ next: LoginRefreshBlob, bearer: LoginBearerToken, expected: LoginRefreshBlob,
                           slot: KeychainSlot, enteredAt: ContinuousClock.Instant,
                           deadline: LoginBatchDeadline) async -> OAuthRefreshOutcome {
        var attempts = 0
        while true {
            guard !deadline.hasFired, monotonic() - enteredAt <= Self.holdBudget else {
                return .failed(.refreshWriteFailed, pending: next)
            }
            guard case .blob(let current) = await reader.read(slot) else {
                return .failed(.refreshWriteFailed, pending: next)
            }
            if next.isSameBytes(as: current) { return .refreshed(bearer) }
            guard expected.isSameBytes(as: current) else { return .failed(.refreshWriteFailed, pending: nil) }
            guard attempts < Self.writeAttempts, !deadline.hasFired else {
                return .failed(.refreshWriteFailed, pending: next)
            }
            attempts += 1
            do {
                try await store.write(next.revealedBytes, to: slot)
                return .refreshed(bearer)
            } catch {
                continue
            }
        }
    }

    // MARK: - 요청과 응답

    /// 보낸 토큰 요청의 응답을 `limit` 마감과 경주시킨다. 마감이 이기면 응답을 기다리지 않고 nil 을 돌려준다.
    /// 요청 작업은 취소하지 않는다 — 경주가 취소하는 것은 그 응답을 기다리는 작업뿐이라, 요청은 계속 돌고 그
    /// 응답은 `sending` 에 남는다.
    private func reply(of sending: Task<OAuthHTTPReply, Never>, within limit: Duration) async -> OAuthHTTPReply? {
        let deadline = LoginBatchDeadline()
        let armed = deadlineArming.arm(after: limit) { deadline.fire() }
        let raced = await deadline.race { _ in await sending.value }
        armed.disarm()
        return raced.value
    }

    /// JSON 본문의 갱신 요청. 리프레시 토큰 원값을 읽는 자리는 여기 하나다.
    static func makeRequest(_ refresh: LoginRefreshSecret) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = TimeInterval(requestTimeout.components.seconds)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = [
            "grant_type": "refresh_token",
            "client_id": clientID,
            "refresh_token": refresh.revealedRefreshToken,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    /// 응답이 준 새 토큰. 문자열 변환·반사·dump 로 값을 내지 않는다.
    struct Grant: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let accessToken: String
        let refreshToken: String?
        let expiresInSeconds: Int64

        var description: String { "OAuthTokenRefresher.Grant(<redacted>)" }
        var debugDescription: String { "OAuthTokenRefresher.Grant(<redacted>)" }
        var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    /// 200 이고, 빈 문자열이 아닌 `access_token` 과 양의 정수 `expires_in` 이 있을 때만 읽는다.
    /// `refresh_token` 은 선택이며, 있으면 빈 문자열이 아닌 문자열이어야 한다.
    static func parseGrant(_ reply: OAuthHTTPReply) -> Grant? {
        guard case .response(let status, _, let body) = reply, status == 200,
              let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let access = object["access_token"] as? String, !access.isEmpty,
              let expiresNumber = object["expires_in"] as? NSNumber,
              CFGetTypeID(expiresNumber) != CFBooleanGetTypeID() else { return nil }
        let expires = expiresNumber.doubleValue
        guard expires.isFinite, expires > 0, expires < 1e9 else { return nil }
        var refresh: String?
        if let raw = object["refresh_token"], !(raw is NSNull) {
            guard let text = raw as? String, !text.isEmpty else { return nil }
            refresh = text
        }
        return Grant(accessToken: access, refreshToken: refresh, expiresInSeconds: Int64(expires.rounded(.down)))
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
    }
}
