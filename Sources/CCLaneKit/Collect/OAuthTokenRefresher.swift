import Foundation

// 쉬는 계정의 만료된 액세스 토큰을 갱신해 그 자격이 든 키체인 항목에 되써 넣는다. 이 수집 경로에서 되돌릴 수
// 없는 행위는 이것 하나라, 다음을 모두 지킨다.
// - 리프레시 토큰 원값은 갱신 전용 판독 형(`LoginRefreshCredential`)에서만 꺼내고 이 파일 밖으로 원값으로
//   건네지 않는다. 결과 값은 액세스 토큰(`LoginBearerToken`)과 가린 보류 응답만 싣는다.
// - 설정 디렉터리의 갱신 잠금 둘을 대여·재결속 메커니즘과 같은 헬퍼(`ConfigDirRefreshLock`)로 쥐고, 쥔 동안
//   잠금 디렉터리의 mtime 을 5초보다 짧은 주기로 갱신한다. 레인 슬롯과 파킹 슬롯은 그보다 먼저 볼트 잠금을
//   쥔다 — 재결속·차용의 키체인 쓰기가 모두 그 잠금 안에서 일어난다. 잠금을 쥐는 순간부터 되쓰기 확인까지가 한
//   임계 구간이다.
// - 잠금을 쥔 뒤 대여·재결속 기록으로 자격의 위치를 다시 판정하고(토큰 요청 직전), 시도를 시작할 때와 다르면
//   갱신도 되쓰기도 하지 않는다. 갱신 응답을 받은 뒤 되쓰기 직전에 한 번 더 판정하고, 자격이 그 슬롯을 떠났을 수
//   있으면 되쓰지 않고 받은 grant 를 보류로 돌려준다. 이미 소모한 리프레시 토큰을 슬롯에 남기면 그 뒤의 차용이
//   그것을 옮기므로, 쥔 잠금이 자격의 이동을 막는 동안 대여 기록의 단계만 나아간 것으로는 되쓰기를 멈추지 않는다.
// - 잠금 안에서 항목을 다시 읽는다. 그사이 Claude Code 가 갱신했으면 그 토큰을 쓰고 요청을 보내지 않는다.
// - 되쓰기가 가능한지(항목 존재·키체인 잠금 해제·허용 창 사전 점검)를 요청 전에 확인한다. 허용 창이 뜰
//   되쓰기면 요청을 보내지 않는다.
// - 보유 상한은 갱신 요청 하나와 되쓰기 복구 세 번이며, 전체가 레인 CLI 가 잠금을 오래됐다고 보는 60초보다
//   짧다. 되쓰기 단계 전체는 잠금을 쥔 때부터 상한에 울리는 마감과 경주한다.
// - 호출자가 새 요청을 막으면(에이전트 수명 마감이 가깝거나 기기가 쓰이지 않음) 요청을 보내지 않는다. 이미 받은 응답의 되쓰기는
//   막지 않는다.
// - 치환은 토큰 칸의 값 구간만 바꾼다. 응답에 새 리프레시 토큰이 없으면 저장된 리프레시 토큰과 그 만료
//   참고값은 바이트 그대로다.
// - 되쓰기가 실패하거나 결과가 모호하면 같은 블롭으로 재커밋하고 다시 읽어 견주기를 세 번까지 한다. 그래도
//   안 되면 새 블롭을 호출자 메모리에만 돌려주고, 다음 회차는 요청 없이 그 블롭의 되쓰기부터 한다. 그사이
//   자격이 다른 슬롯으로 옮겨 갔으면, 그 슬롯이 요청에 쓴 리프레시 토큰을 들고 있을 때만 토큰 칸을 옮겨 쓴다.

/// 볼트 잠금을 쥔 동안 홀더 사이드카에 적을 값.
struct OAuthVaultHolder: Sendable, Equatable {
    /// 사이드카의 행위자. 감사 행의 행위자가 아니라 사이드카에만 쓴다.
    static let actor = "usage-collector"

    let accountID: String
    /// 계정이 걸린 레인. 없으면 빈 문자열이다.
    let lane: String
}

/// 갱신 한 번이 쥐는 잠금. 슬롯을 쓰는 다른 주체가 정한다 — 레인 슬롯과 파킹 슬롯은 재결속·차용이 볼트 잠금을
/// 쥐고 쓰고, 설정 디렉터리의 슬롯은 그 디렉터리의 CLI 가 갱신 잠금을 쥐고 쓴다.
enum OAuthRefreshLocks: Sendable, Equatable {
    /// 레인이 아닌 설정 디렉터리의 갱신 잠금만.
    case configDir(String)
    /// 볼트 잠금만. 파킹 슬롯이다.
    case vault(OAuthVaultHolder)
    /// 볼트 잠금을 먼저 쥐고 레인 디렉터리의 갱신 잠금을 쥔다. 재결속·차용과 같은 순서다.
    case vaultThenConfigDir(OAuthVaultHolder, String)

    /// 재결속·차용과 다투는 잠금이 들었는가. 이런 갱신은 한 번에 하나만 한다.
    var needsVault: Bool {
        switch self {
        case .configDir: return false
        case .vault, .vaultThenConfigDir: return true
        }
    }
}

/// 갱신 잠금을 쥐는 이음매. 모두 쥐었으면 `body` 를 하고 `nil`, 하나라도 쥐지 못하면 쥔 것을 놓고 `body` 를 하지
/// 않은 채 그 까닭을 돌려준다.
protocol OAuthRefreshLocking: Sendable {
    func withLock(_ locks: OAuthRefreshLocks, _ body: () async -> Void) async -> ConfigDirRefreshLock.Refusal?
}

/// 프로덕션 잠금. 설정 디렉터리는 대여·재결속 메커니즘과 같은 헬퍼로 쥐고, 쥔 동안 mtime 을 갱신한다. 볼트 잠금은
/// 갱신마다 새로 열어 기다리지 않고 한 번만 시도한다 — 재결속·차용이 쥐고 있으면 물러난다.
struct OAuthRefreshFileLock: OAuthRefreshLocking {
    /// 볼트 잠금 파일이 든 디렉터리. 없으면 볼트 잠금이 드는 갱신을 하지 않는다.
    var vaultDirectory: URL?

    func withLock(_ locks: OAuthRefreshLocks, _ body: () async -> Void) async -> ConfigDirRefreshLock.Refusal? {
        switch locks {
        case .configDir(let configDir):
            return await holdingConfigDir(configDir, body)
        case .vault(let holder):
            return await holdingVault(holder) {
                await body()
                return nil
            }
        case .vaultThenConfigDir(let holder, let configDir):
            return await holdingVault(holder) { await holdingConfigDir(configDir, body) }
        }
    }

    private func holdingConfigDir(_ configDir: String,
                                  _ body: () async -> Void) async -> ConfigDirRefreshLock.Refusal? {
        let result = await ConfigDirRefreshLock.withLock(configDir: configDir) { holding in
            holding.keepAlive()
            await body()
        }
        guard case .failure(let refusal) = result else { return nil }
        return refusal
    }

    /// 다른 보유자가 있을 때만 「이미 쥐어짐」이다. 열기나 잠금 호출이 고장 난 것은 경합으로 접지 않는다.
    private func holdingVault(_ holder: OAuthVaultHolder, _ body: () async -> ConfigDirRefreshLock.Refusal?) async
        -> ConfigDirRefreshLock.Refusal? {
        guard let vaultDirectory else { return .cannotCreate }
        let lock: LaneLock
        do {
            lock = try LaneLock(vaultDirectory: vaultDirectory)
            guard try lock.acquireExclusive(within: .zero) == .acquired else { return .alreadyHeld }
        } catch {
            return .cannotCreate
        }
        let sidecar = LaneLockHolderSidecar(vaultDirectory: vaultDirectory)
        sidecar.write(LaneLockHolder(slug: holder.accountID, lane: holder.lane, actor: OAuthVaultHolder.actor,
                                     startedAt: Date(), pid: getpid()),
                      with: FileSystemAtomicWriter())
        let refusal = await body()
        sidecar.clear()
        try? lock.release()
        return refusal
    }
}

/// 볼트 잠금이 드는 갱신의 차례. 한 프로세스에서 따로 연 볼트 잠금끼리도 서로를 막으므로, 함께 도는 계정 작업을
/// 도착 순서로 하나씩 들여보내 잠금 경합이 재결속·차용과의 것만 남게 한다.
///
/// 기다리던 태스크가 취소돼도 차례는 그대로 받는다 — 받은 쪽이 취소를 보고 요청 없이 다음으로 넘긴다.
actor OAuthRefreshTurns {
    private var taken = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// 차례를 기다리는 갱신의 수.
    var waitingCount: Int { waiting.count }

    func take() async {
        guard taken else {
            taken = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// 차례를 다음으로 넘긴다. `take` 마다 한 번 부른다.
    func pass() {
        guard !waiting.isEmpty else {
            taken = false
            return
        }
        waiting.removeFirst().resume()
    }
}

/// 갱신할 슬롯과 그 슬롯을 고른 근거.
struct OAuthRefreshTarget: Sendable {
    let slot: KeychainSlot
    let locks: OAuthRefreshLocks
    /// 자격이 든 위치. 되쓰지 못한 응답이 이 값을 기억한다.
    let position: UsageSlotPosition
    /// 시도를 시작할 때의 기록 판정. 잠금 안에서 다시 읽은 판정이 이것과 같아야 갱신을 요청한다.
    let judgement: UsageSlotJudgement
    /// 슬롯에 항목이 없을 때의 사유.
    var missing: UsageCollectionReason = .credentialMissing

    /// 잠금을 쥔 채 다시 읽은 판정이 `now` 일 때 이 슬롯에 되써도 되는가.
    ///
    /// 레인이 아닌 설정 디렉터리의 갱신은 볼트 잠금을 쥐지 않으므로 그동안에도 이 계정을 기증자로 한 차용이 기록을
    /// 연다. 그 차용은 이 디렉터리의 갱신 잠금을 쥐어야 기증자 슬롯을 읽고 비우므로, 대여 표식만 달라졌으면 자격은
    /// 아직 이 슬롯에 있다. 볼트 잠금을 쥔 갱신 중에는 대여 표식이 움직이지 않아야 하므로 판정이 모두 같아야 한다.
    func allowsWriteBack(_ now: UsageSlotJudgement) -> Bool {
        guard case .configDir = locks else { return now == judgement }
        var sameBorrow = now
        sameBorrow.position.marks.borrow = judgement.position.marks.borrow
        return sameBorrow == judgement
    }
}

/// 갱신 응답을 받았으나 되쓰지 못한 새 블롭. 자격이 다른 슬롯으로 옮겨 가면 따라가도록 받은 위치와 요청에 쓴
/// 리프레시 토큰을 함께 든다. 문자열 변환·반사·dump 로 값을 내지 않는다.
struct OAuthPendingRefresh: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let position: UsageSlotPosition
    let blob: LoginRefreshBlob
    let used: LoginRefreshSecret

    var description: String { "OAuthPendingRefresh(<redacted>)" }
    var debugDescription: String { "OAuthPendingRefresh(<redacted>)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// 갱신 한 번의 결과. `credential` 은 결과가 가리키는 자격 블롭의 지문이고, 갱신기는 늘 채운다.
enum OAuthRefreshOutcome: Sendable {
    /// 갱신하고(또는 보류 블롭을) 되써 넣었다. 지문은 되쓴 블롭의 것이다.
    case refreshed(LoginBearerToken, credential: String? = nil)
    /// 잠금 안에서 다시 읽으니 이미 새 토큰이었다. 요청도 되쓰기도 하지 않았다. 지문은 다시 읽은 블롭의 것이다.
    case alreadyFresh(LoginBearerToken, credential: String? = nil)
    /// 토큰 주소가 200 이 아닌 상태로 답했다. 지문은 요청에 쓴 블롭의 것이다. `rejected` 는 서버가 그 자격을
    /// 거부한 답인가다.
    case httpFailed(status: Int, credential: String?, rejected: Bool)
    /// 갱신하지 못했다. `pending` 은 갱신 응답을 받았으나 되쓰지 못한 새 블롭이다.
    case failed(UsageCollectionReason, cause: UsageFailureCause, pending: OAuthPendingRefresh?)
}

struct OAuthTokenRefresher: Sendable {
    static let endpoint = URL(string: "https://platform.claude.com/v1/oauth/token")!
    /// Claude Code 의 공개 client id.
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    /// 이만큼 안에 만료되는 토큰도 갱신한다(ms).
    static let expiryMarginMilliseconds: Int64 = 60_000
    /// 한 시도 안의 되쓰기 상한. 첫 쓰기와 복구를 함께 센다.
    static let writeAttempts = 3
    /// 갱신 요청의 시간 상한. 사용량 요청과 같은 전송 세션의 상한이다.
    static let requestTimeout: Duration = OAuthURLSessionTransport.timeout
    /// 요청 마감의 여유. 전송 세션이 상한에서 스스로 끝내는 응답을 받을 틈이고, 마감은 그 뒤의 안전망이다.
    static let requestGrace: Duration = .seconds(2)
    /// 되쓰기 한 번(재커밋과 재판독 검증)에 두는 몫.
    static let writeAttemptAllowance: Duration = .seconds(10)
    /// 레인 CLI 가 mtime 이 이만큼 지난 잠금을 오래됐다고 보고 인계한다. 보유 상한은 이보다 짧아야 한다.
    static let cliStaleLimit: Duration = .seconds(60)
    /// 요청을 보내기 전 단계(재판독·되쓰기 선확인)에 두는 몫. 이만큼 지났으면 요청을 시작하지 않는다.
    static let preRequestAllowance: Duration = .seconds(5)
    /// 잠금 보유의 상한. 요청을 시작한 보유는 이 안에 되쓰기까지 끝나고, 되쓰기 단계는 잠금을 쥔 때부터 이
    /// 시각에 울리는 마감과 경주해 키체인 호출이 멈춰도 그때 블롭을 보류로 돌려주고 잠금을 놓는다.
    static let holdLimit: Duration = preRequestAllowance + requestTimeout + requestGrace
        + writeAttemptAllowance * writeAttempts

    let reader: any LoginCredentialReading
    let store: any KeychainStore
    let access: any LoginCredentialAccessChecking
    let transport: any OAuthHTTPTransport
    let lock: any OAuthRefreshLocking
    let now: @Sendable () -> Date
    /// 잠금 보유 시간을 재는 단조 시계. 벽시계가 움직여도 예산이 늘지 않는다.
    let monotonic: @Sendable () -> ContinuousClock.Instant
    /// 요청과 되쓰기의 마감을 무장한다. 프로덕션은 협력 스레드풀과 무관한 DispatchSource 타이머다.
    let deadlineArming: any LoginDeadlineArming
    /// 볼트 잠금이 드는 갱신의 차례. 이 값의 사본들이 하나를 나눠 쓴다.
    let turns = OAuthRefreshTurns()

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

    /// 잠금 안에서 다시 읽고, 여전히 만료면 갱신해 되써 넣는다.
    /// - Parameters:
    ///   - owner: 대여·재결속 기록으로 그 계정 자격의 위치를 다시 판정한다. 잠금을 쥔 뒤(토큰 요청 직전)와 되쓰기
    ///     직전에 부른다.
    ///   - requestAllowed: 새 갱신 요청을 시작해도 되는가. 거짓이면 요청을 보내지 않는다.
    ///   - presenceAllowed: 지금 기기 상태에서 요청을 보내도 되는가. 요청 직전에 부르고, 거짓이면 요청을 보내지 않는다.
    ///   - turnAllowed: 차례를 얻은 뒤 갱신을 시작해도 되는가. 앞선 갱신을 기다리는 동안 회차 상한을 넘겼으면
    ///     거짓이고, 잠금도 요청도 하지 않는다.
    func refresh(_ target: OAuthRefreshTarget, owner: @Sendable () -> UsageSlotJudgement,
                 requestAllowed: @Sendable () -> Bool, presenceAllowed: @Sendable () -> Bool,
                 turnAllowed: @Sendable () -> Bool = { true }) async -> OAuthRefreshOutcome {
        let notStarted = OAuthRefreshOutcome.failed(.tokenExpired, cause: .other, pending: nil)
        return await inTurn(target.locks, allowed: turnAllowed, refused: notStarted) {
            var outcome = OAuthRefreshOutcome.failed(.refreshFailed, cause: .other, pending: nil)
            let refusal = await lock.withLock(target.locks) {
                outcome = await refreshHoldingLock(target, enteredAt: monotonic(), owner: owner,
                                                   requestAllowed: requestAllowed, presenceAllowed: presenceAllowed)
            }
            return refusal.map(Self.refused) ?? outcome
        }
    }

    /// 지난 회차에 되쓰지 못한 블롭을 갱신 요청 없이 다시 되써 넣는다. `owner` 는 `refresh` 와 같다.
    func writePending(_ pending: OAuthPendingRefresh, to target: OAuthRefreshTarget,
                      owner: @Sendable () -> UsageSlotJudgement) async -> OAuthRefreshOutcome {
        let notWritten = OAuthRefreshOutcome.failed(.refreshWriteFailed, cause: .other, pending: pending)
        return await inTurn(target.locks, allowed: { true }, refused: notWritten) {
            var outcome = notWritten
            let refusal = await lock.withLock(target.locks) {
                outcome = await writePendingHoldingLock(pending, target: target, enteredAt: monotonic(), owner: owner)
            }
            guard let refusal else { return outcome }
            // 잠금을 쥐지 못해도 보류 블롭은 버리지 않는다.
            guard case .failed(let reason, let cause, _) = Self.refused(refusal) else { return outcome }
            return .failed(reason, cause: cause, pending: pending)
        }
    }

    /// 볼트 잠금이 드는 갱신이면 차례를 얻은 뒤 `body` 를 하고 차례를 넘긴다. 기다리는 동안 취소됐거나 더 시작하면
    /// 안 되면 `body` 를 하지 않고 `refused` 를 돌려준다.
    private func inTurn(_ locks: OAuthRefreshLocks, allowed: () -> Bool, refused: OAuthRefreshOutcome,
                        _ body: () async -> OAuthRefreshOutcome) async -> OAuthRefreshOutcome {
        guard locks.needsVault else { return await body() }
        await turns.take()
        let outcome = Task.isCancelled || !allowed() ? refused : await body()
        await turns.pass()
        return outcome
    }

    /// 잠금을 쥐지 못한 시도. 「이미 쥐어짐」은 `token-expired`·300초 고정, 「만들 수 없음」은 `refresh-failed`·
    /// 두 배 규칙이다.
    private static func refused(_ refusal: ConfigDirRefreshLock.Refusal) -> OAuthRefreshOutcome {
        switch refusal {
        case .alreadyHeld: return .failed(.tokenExpired, cause: .lockAlreadyHeld, pending: nil)
        case .cannotCreate: return .failed(.refreshFailed, cause: .other, pending: nil)
        }
    }

    // MARK: - 잠금 안

    private func refreshHoldingLock(_ target: OAuthRefreshTarget, enteredAt: ContinuousClock.Instant,
                                    owner: @Sendable () -> UsageSlotJudgement,
                                    requestAllowed: @Sendable () -> Bool,
                                    presenceAllowed: @Sendable () -> Bool) async -> OAuthRefreshOutcome {
        // 잠금을 쥔 뒤의 판정 — 슬롯의 새 토큰이 대여가 넣은 기증자 자격일 수 있으므로 재판독보다 먼저 묻는다.
        guard owner() == target.judgement else {
            return .failed(.tokenExpired, cause: .ownershipUnconfirmed, pending: nil)
        }
        let credential: LoginRefreshCredential
        switch await rereadForRefresh(target) {
        case .done(let outcome):
            return outcome
        case .expired(let read):
            credential = read
        }
        if let refusal = await writeRefusal(target.slot) {
            return .failed(refusal.reason == .credentialMissing ? target.missing : refusal.reason,
                           cause: .credentialRead(refusal.kind, code: refusal.code), pending: nil)
        }
        guard presenceAllowed() else { return .failed(.tokenExpired, cause: .deviceInactive, pending: nil) }
        guard requestAllowed() else { return .failed(.tokenExpired, cause: .other, pending: nil) }
        // 요청부터 되쓰기 복구까지가 보유 상한 안에 들어갈 때만 보낸다 — 보낸 요청은 저장된 리프레시 토큰을
        // 소모한다.
        guard monotonic() - enteredAt <= Self.preRequestAllowance else {
            return .failed(.refreshFailed, cause: .other, pending: nil)
        }

        guard let reply = await send(Self.makeRequest(credential.refresh)) else {
            return .failed(.refreshFailed, cause: .other, pending: nil)
        }
        if let failed = Self.httpFailure(reply, credential: credential.blob) { return failed }
        guard let grant = Self.parseGrant(reply) else { return .failed(.refreshFailed, cause: .other, pending: nil) }
        let expiresAt = Self.milliseconds(now()) + grant.expiresInSeconds * 1000
        guard let next = LoginRefreshCredential.replacingTokens(in: credential.blob, accessToken: grant.accessToken,
                                                                expiresAt: expiresAt,
                                                                refreshToken: grant.refreshToken) else {
            return .failed(.refreshWriteFailed, cause: .other, pending: nil)
        }
        // 되쓰기 직전의 판정. 서지 않으면 되쓰지 않고 받은 grant 를 보류로 둔다. 서면 요청에 쓴 블롭이 슬롯에 그대로
        // 있을 때만 `commit` 이 쓴다.
        let held = OAuthPendingRefresh(position: target.position, blob: next, used: credential.refresh)
        guard target.allowsWriteBack(owner()) else {
            return .failed(.tokenExpired, cause: .ownershipUnconfirmed, pending: held)
        }
        return await commit(held, expected: credential.blob, slot: target.slot, enteredAt: enteredAt)
    }

    private func writePendingHoldingLock(_ pending: OAuthPendingRefresh, target: OAuthRefreshTarget,
                                         enteredAt: ContinuousClock.Instant,
                                         owner: @Sendable () -> UsageSlotJudgement) async -> OAuthRefreshOutcome {
        // 소유를 새 토큰 판정보다 먼저 묻는다 — 슬롯의 새 토큰이 대여가 넣은 기증자 자격이면, 그것을 이 계정이
        // 새로워진 것으로 읽어 유일한 유효 리프레시 토큰을 든 보류 블롭을 버리게 된다.
        let judged = owner()
        guard target.allowsWriteBack(judged) else {
            return .failed(.tokenExpired, cause: .ownershipUnconfirmed, pending: pending)
        }
        let current: Data
        switch await reader.read(target.slot) {
        case .entryMissing:
            return .failed(target.missing, cause: .pendingCredential(.entryMissing), pending: pending)
        case .failed(let failure):
            return .failed(.refreshWriteFailed, cause: .pendingReadFailed(failure), pending: pending)
        case .blob(let data):
            current = data
        }
        let fresh = freshBearer(in: current).map {
            OAuthRefreshOutcome.alreadyFresh($0, credential: LoginRefreshCredential.fingerprint(of: current))
        }
        let next: OAuthPendingRefresh
        if judged == target.judgement, pending.position == target.position {
            // 그사이 항목이 새 토큰을 갖게 됐으면(사람이 다시 로그인한 경우 등) 그것을 쓰고 보류를 버린다.
            if let fresh { return fresh }
            next = pending
        } else {
            // 자격이 다른 위치로 옮겨 갔거나 대여 표식이 달라졌다. 그 슬롯이 요청에 쓴 리프레시 토큰을 아직 들고 있을
            // 때만 응답이 그 자격의 것이다. 읽을 수 있는 다른 토큰이면 버리고, 읽지 못하면 쓰지도 버리지도 않는다.
            switch LoginRefreshCredential.transplanting(pending.blob, into: current, used: pending.used) {
            case .unreadable:
                return .failed(.credentialUnreadable, cause: .pendingCredential(.unrecognized), pending: pending)
            case .differentToken:
                return fresh ?? .failed(.tokenExpired, cause: .other, pending: nil)
            case .moved(let blob):
                next = OAuthPendingRefresh(position: target.position, blob: blob, used: pending.used)
            }
        }
        if let refusal = await writeRefusal(target.slot) {
            return .failed(refusal.reason == .credentialMissing ? target.missing : .refreshWriteFailed,
                           cause: .pendingCredential(refusal.kind, code: refusal.code), pending: pending)
        }
        return await commit(next, expected: LoginRefreshBlob(current), slot: target.slot, enteredAt: enteredAt)
    }

    /// 블롭에 든 아직 새 액세스 토큰. 만료됐거나 만료가 가깝거나 읽지 못하면 nil 이다.
    private func freshBearer(in blob: Data) -> LoginBearerToken? {
        guard case .live(let live) = LoginCredentialProjection.project(blob),
              !Self.needsRefresh(expiresAt: live.expiresAt, at: now()) else { return nil }
        return live.bearer
    }

    private enum Reread {
        case done(OAuthRefreshOutcome)
        case expired(LoginRefreshCredential)
    }

    private func rereadForRefresh(_ target: OAuthRefreshTarget) async -> Reread {
        let blob: Data
        switch await reader.read(target.slot) {
        case .entryMissing:
            return .done(.failed(target.missing, cause: .credentialRead(.entryMissing), pending: nil))
        case .failed(let failure):
            return .done(.failed(.credentialUnreadable, cause: .readFailed(failure), pending: nil))
        case .blob(let data):
            blob = data
        }
        switch LoginRefreshCredential.read(blob) {
        case .dead:
            return .done(.failed(.tokenExpired, cause: .other, pending: nil))
        case .unrecognized:
            // 바꿀 칸(액세스 토큰·리프레시 토큰·만료)을 저마다 하나로 찾지 못한 모양도 여기다.
            return .done(.failed(.credentialUnreadable, cause: .credentialRead(.unrecognized), pending: nil))
        case .credential(let credential):
            guard Self.needsRefresh(expiresAt: credential.expiresAt, at: now()) else {
                guard case .live(let live) = LoginCredentialProjection.project(blob) else {
                    return .done(.failed(.credentialUnreadable, cause: .credentialRead(.unrecognized), pending: nil))
                }
                return .done(.alreadyFresh(live.bearer, credential: LoginRefreshCredential.fingerprint(of: blob)))
            }
            return .expired(credential)
        }
    }

    /// 되쓰기를 막는 사유와 실패 종류.
    private struct WriteRefusal {
        let reason: UsageCollectionReason
        let kind: CredentialReadFailureKind
        let code: Int32?

        static let missing = WriteRefusal(reason: .credentialMissing, kind: .entryMissing, code: nil)

        static func unreadable(_ failure: ReadFailure) -> WriteRefusal {
            WriteRefusal(reason: .credentialUnreadable, kind: CredentialReadFailureKind(failure), code: failure.code)
        }
    }

    /// 되쓰기를 막는 것. 쓸 수 있으면 `nil`.
    private func writeRefusal(_ slot: KeychainSlot) async -> WriteRefusal? {
        do {
            guard try await store.entryExists(slot) else { return .missing }
            guard try await store.probeLockStatus(slot) == .unlocked else { return .unreadable(.locked) }
        } catch {
            switch LoginKeychainReader.outcome(of: error) {
            case .failed(let failure):
                return .unreadable(failure)
            case .entryMissing, .blob:
                return WriteRefusal(reason: .credentialUnreadable, kind: .entryMissing, code: nil)
            }
        }
        switch access.check(slot) {
        case .readable:
            return nil
        case .entryMissing:
            return .missing
        case .wouldPrompt:
            return .unreadable(.untrustedAccess)
        case .unknown(let status):
            return .unreadable(.nativeFailure(status))
        }
    }

    /// 되쓰기마다 직전에 슬롯을 다시 읽는다. 이미 새 블롭이면 커밋된 것이고(앞 쓰기가 실패를 돌려줬어도 반영된
    /// 경우), 잠금 아래에서 읽은 바이트(`expected`)와 다르면 다른 쓰기 주체가 그사이 쓴 것이라 덮지 않고 보류도
    /// 남기지 않는다. 같을 때만 쓴다. 세 번 안에 확인되지 않거나, 보유 상한의 마감이 울렸거나, 슬롯을 읽지
    /// 못하면 블롭을 보류로 돌려준다.
    ///
    /// 키체인 호출은 취소를 따르지 않으므로, 마감이 이기면 그 호출을 기다리지 않고 블롭을 보류로 돌려준다.
    /// 버린 반복은 진행 중인 호출만 마치고 읽기도 쓰기도 새로 시작하지 않는다. 진행 중이던 쓰기가 나중에
    /// 반영되면, 다음 회차의 보류 되쓰기가 슬롯을 다시 읽어 새 토큰으로 보고 보류를 버린다.
    private func commit(_ next: OAuthPendingRefresh, expected: LoginRefreshBlob, slot: KeychainSlot,
                        enteredAt: ContinuousClock.Instant) async -> OAuthRefreshOutcome {
        guard case .live(let live) = LoginCredentialProjection.project(next.blob.revealedBytes) else {
            return .failed(.refreshWriteFailed, cause: .other, pending: nil)
        }
        // 요청이 보유 상한을 다 쓰고 돌아왔으면(레인 CLI 가 잠금을 인계했을 수 있다) 되쓰지 않고 보류로 둔다.
        let remaining = Self.holdLimit - (monotonic() - enteredAt)
        guard remaining > .zero else { return .failed(.refreshWriteFailed, cause: .other, pending: next) }
        let deadline = LoginBatchDeadline()
        let armed = deadlineArming.arm(after: remaining) { deadline.fire() }
        let bearer = live.bearer
        let raced = await deadline.race { _ in
            await self.writeBack(next, bearer: bearer, expected: expected, slot: slot, deadline: deadline)
        }
        armed.disarm()
        return raced.value ?? .failed(.refreshWriteFailed, cause: .other, pending: next)
    }

    private func writeBack(_ next: OAuthPendingRefresh, bearer: LoginBearerToken, expected: LoginRefreshBlob,
                           slot: KeychainSlot, deadline: LoginBatchDeadline) async -> OAuthRefreshOutcome {
        let written = OAuthRefreshOutcome.refreshed(
            bearer, credential: LoginRefreshCredential.fingerprint(of: next.blob.revealedBytes))
        var attempts = 0
        while true {
            guard !deadline.hasFired else { return .failed(.refreshWriteFailed, cause: .other, pending: next) }
            guard case .blob(let current) = await reader.read(slot) else {
                return .failed(.refreshWriteFailed, cause: .other, pending: next)
            }
            if next.blob.isSameBytes(as: current) { return written }
            guard expected.isSameBytes(as: current) else {
                return .failed(.refreshWriteFailed, cause: .other, pending: nil)
            }
            guard attempts < Self.writeAttempts, !deadline.hasFired else {
                return .failed(.refreshWriteFailed, cause: .other, pending: next)
            }
            attempts += 1
            do {
                try await store.write(next.blob.revealedBytes, to: slot)
                return written
            } catch {
                // 「구분 불가」·「확정 커밋됨·미검증」 모두 다음 반복의 재판독이 가른다.
                continue
            }
        }
    }

    // MARK: - 요청과 응답

    /// 토큰 요청을 보내고 응답을 요청 상한과 여유를 더한 마감과 경주시킨다. 마감이 이기면 nil 이다.
    private func send(_ request: URLRequest) async -> OAuthHTTPReply? {
        let transport = self.transport
        let deadline = LoginBatchDeadline()
        let armed = deadlineArming.arm(after: Self.requestTimeout + Self.requestGrace) { deadline.fire() }
        let raced = await deadline.race { _ in await transport.send(request) }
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

    /// 서버가 자격을 거부했다고 보는 상태 코드.
    static let rejectionStatuses: Set<Int> = [400, 401, 403, 404]

    /// 200 이 아닌 응답이면 그 결과, 200 이거나 응답을 받지 못했으면 nil. 상한을 넘은 본문은 읽을 수 없는 응답이라
    /// 거부로 보지 않는다.
    private static func httpFailure(_ reply: OAuthHTTPReply, credential: LoginRefreshBlob) -> OAuthRefreshOutcome? {
        let status: Int, readable: Bool
        switch reply {
        case .response(let code, _, _): (status, readable) = (code, true)
        case .oversizedBody(let code): (status, readable) = (code, false)
        case .transportFailed: return nil
        }
        guard status != 200 else { return nil }
        return .httpFailed(status: status, credential: LoginRefreshCredential.fingerprint(of: credential.revealedBytes),
                           rejected: readable && rejectionStatuses.contains(status))
    }

    /// 200 이고, 빈 문자열이 아닌 `access_token` 과 양의 정수 `expires_in` 이 있을 때만 읽는다.
    /// `refresh_token` 은 선택이며, 있으면 빈 문자열이 아닌 문자열이어야 한다. 상한을 넘은 본문은 읽지 않는다.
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
