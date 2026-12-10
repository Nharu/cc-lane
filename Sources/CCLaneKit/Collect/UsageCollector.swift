import Foundation
import os

// 수집 회차. 다음 시도 시각이 된 계정과 되쓰지 못한 갱신 블롭을 메모리에 둔 계정을 골라 자격을 읽고(필요하면
// 갱신하거나 보류 블롭을 되쓰고) 사용량을 받아 수집 상태 파일에 쓴다. 한 회차의 시간 상한은 120초이고, 상한에
// 닿으면 아직 시작하지 않은 계정은 다음 회차로 넘긴다. 이미 받은 갱신 응답의 블롭은 버리지 않는다. 동시에 도는
// 계정은 넷까지다.
//
// 계정 작업은 구조적 자식 태스크라 호출자의 태스크 실행기 선호를 물려받는다. 회차를 여는 쪽은 협력 풀을
// 거치지 않도록 선호를 주고 부른다.

/// 다른 계정의 자격이 든 슬롯을 가리는 판독. 회차 시작 때 한 번 읽어 확인하지 못한 슬롯은 사용량 요청·갱신·
/// 되쓰기를 모두 하지 않는다. 갱신하는 계정은 갱신 잠금 안에서 다시 읽은 자격을 쓰기 전에(이미 새 토큰이어도)
/// 다시 읽고, 모든 계정은 키체인에서 읽은 자격으로 사용량을 묻기 직전에 한 번 더 읽는다. 대여·재결속 기록은
/// 읽기만 한다.
struct UsageSlotOwnership: Sendable, Equatable {
    /// 기록을 읽을 수 없어 어느 슬롯이 남의 것인지 가를 수 없다. 모든 슬롯의 사용량 요청·갱신·되쓰기를 막는다.
    var refusesAll = false
    /// 다른 계정의 자격이 들었을 수 있는 설정 디렉터리(축자).
    var foreignConfigDirs: Set<String> = []

    static let none = UsageSlotOwnership()

    func allowsRefresh(configDir: String) -> Bool {
        !refusesAll && !foreignConfigDirs.contains(configDir)
    }

    /// 대여 기록과 풀 바인딩에서 읽는다.
    /// - 대여: 기록이 손상됐으면 모두 막는다. 차용 중(`none` 이 아닌 단계)이면 레인 디렉터리와 기증자 디렉터리를
    ///   막는다 — 반환 도중의 기증자 슬롯은 레인이 쓰던 사본을 받을 수 있다.
    /// - 재결속: 인벤토리 계정의 디렉터리가 레인 디렉터리이고 풀이 그 레인을 다른 계정에 묶어 두었으면 막는다.
    ///   풀 파일이 있는데 읽을 수 없으면 레인 디렉터리를 모두 막는다.
    static func read(borrowRecord: BorrowRecordRead, pool: BoundedRead, poolExists: Bool,
                     laneConfigRoots: [String: URL], accounts: [InventoryAccount]) -> UsageSlotOwnership {
        var ownership = UsageSlotOwnership()
        switch borrowRecord {
        case .absent:
            break
        case .corrupt:
            ownership.refusesAll = true
        case .valid(let record):
            if record.phase != .none {
                ownership.foreignConfigDirs.insert(record.laneConfigDir)
                if let donor = record.donor { ownership.foreignConfigDirs.insert(donor.configDir) }
            }
        }

        let laneAccounts = accounts.compactMap { account -> (lane: String, account: InventoryAccount)? in
            guard let lane = laneConfigRoots.first(where: { $0.value.path == account.configDir })?.key else {
                return nil
            }
            return (lane, account)
        }
        guard !laneAccounts.isEmpty, poolExists else { return ownership }
        guard case .contents(let data) = pool, let file = try? PoolFile.decode(data) else {
            laneAccounts.forEach { ownership.foreignConfigDirs.insert($0.account.configDir) }
            return ownership
        }
        for (lane, account) in laneAccounts {
            if let binding = file.bindings.first(where: { $0.lane == lane }), binding.slug != account.id {
                ownership.foreignConfigDirs.insert(account.configDir)
            }
        }
        return ownership
    }

    /// 프로덕션 판독. 두 파일을 크기 상한을 둔 판독으로 읽기만 한다.
    static func read(borrowRecordFile: URL, poolFile: URL, laneConfigRoots: [String: URL],
                     accounts: [InventoryAccount]) -> UsageSlotOwnership {
        read(borrowRecord: BorrowRecordFile(url: borrowRecordFile).read(),
             pool: BoundedFileRead.read(poolFile, limit: BorrowExclusion.poolReadLimit),
             poolExists: FileManager.default.fileExists(atPath: poolFile.path),
             laneConfigRoots: laneConfigRoots, accounts: accounts)
    }
}

/// 계정 시도 하나의 끝.
struct UsageAttemptReport: Sendable {
    enum Result: Sendable, Equatable {
        case success(OAuthUsageObservation)
        case failure(UsageCollectionReason, retryAfterSeconds: Int64?, lockHeld: Bool)
    }

    enum PendingChange: Sendable {
        case keep
        case clear
        case set(LoginRefreshBlob)
    }

    let accountID: String
    let attemptedAtEpoch: Int64
    let result: Result
    let pending: PendingChange
}

/// 다음 시도까지의 간격(초).
enum UsageCollectionSchedule {
    static let successSeconds: Int64 = 300
    static let rateLimitDefaultSeconds: Int64 = 600
    static let rateLimitCapSeconds: Int64 = 3600
    static let credentialFailureSeconds: Int64 = 1800
    static let lockHeldSeconds: Int64 = 300
    static let backoffBaseSeconds: Int64 = 300
    static let backoffCapSeconds: Int64 = 1800

    /// `failures` 는 이번 실패를 센 연속 실패 수다.
    static func delay(_ result: UsageAttemptReport.Result, failures: Int) -> Int64 {
        switch result {
        case .success:
            return successSeconds
        case .failure(_, _, true):
            return lockHeldSeconds
        case .failure(.rateLimited, let retryAfter, false):
            return min(max(retryAfter ?? rateLimitDefaultSeconds, 1), rateLimitCapSeconds)
        case .failure(.credentialMissing, _, false), .failure(.credentialUnreadable, _, false):
            return credentialFailureSeconds
        case .failure(.tokenExpired, _, false), .failure(.refreshFailed, _, false),
             .failure(.refreshWriteFailed, _, false), .failure(.unauthorized, _, false),
             .failure(.httpError, _, false), .failure(.networkError, _, false), .failure(.parseError, _, false):
            let doublings = min(max(failures - 1, 0), 3)
            return min(backoffBaseSeconds << Int64(doublings), backoffCapSeconds)
        }
    }
}

/// 로그 줄. 고정 문구와 계정 id·사유만 싣는다.
enum UsageCollectionLog {
    static let subsystem = "cc-lane.usage-collect"
    private static let logger = Logger(subsystem: subsystem, category: "collector")

    static func attempt(_ id: String) -> String { "attempt \(id)" }
    static func refreshed(_ id: String) -> String { "refresh ok \(id)" }
    static func failed(_ reason: UsageCollectionReason, _ id: String) -> String { "failed \(reason.rawValue) \(id)" }

    /// 프로덕션 기록. `log show` 에서 가려지지 않게 공개로 남긴다 — 줄에는 토큰이 없다. 수준은 `notice` 다 —
    /// `log show` 는 기본으로 info·debug 줄을 보이지 않고 unified logging 은 info 줄을 기본으로 디스크에 남기지
    /// 않아, 그보다 낮은 수준이면 갱신 위험을 재는 로그 집계가 늘 0 을 센다.
    static let system: @Sendable (String) -> Void = { line in
        logger.notice("\(line, privacy: .public)")
    }
}

/// 계정 시도 하나. 상태를 들지 않으므로 여러 계정에서 함께 돈다.
struct UsageCollectionAttempt: Sendable {
    let keychainAccount: String
    let reader: any LoginCredentialReading
    let refresher: OAuthTokenRefresher
    let client: OAuthUsageClient
    let log: @Sendable (String) -> Void
    let now: @Sendable () -> Date

    /// 회차가 정한 조건.
    struct Conditions: Sendable {
        /// 판독 유예가 끝나는 시각(ms). 지금보다 미래면 판독하지 않는다.
        var readSuspendedUntil: Int64?
        var refreshDisabled: Bool
        /// 회차 시작의 소유 판독. 거짓이면 키체인 판독·되쓰기·사용량 요청 모두 하지 않는다.
        var ownsSlot: Bool
        /// 갱신 잠금 안에서 다시 읽은 자격을 쓰기 전과, 키체인에서 읽은 자격으로 사용량을 묻기 직전에 다시 묻는
        /// 소유 판독. 회차 시작 뒤에 시작된 대여·재결속을 잡는다.
        var ownsSlotNow: @Sendable () -> Bool
    }

    func run(_ account: InventoryAccount, pending: LoginRefreshBlob?, conditions: Conditions) async
        -> UsageAttemptReport {
        let attemptedAt = OAuthUsageClient.epochSeconds(now())
        log(UsageCollectionLog.attempt(account.id))
        var change = UsageAttemptReport.PendingChange.keep
        let result = await attempt(account, pending: pending, conditions: conditions, change: &change)
        if case .failure(let reason, _, _) = result { log(UsageCollectionLog.failed(reason, account.id)) }
        return UsageAttemptReport(accountID: account.id, attemptedAtEpoch: attemptedAt, result: result,
                                  pending: change)
    }

    private func attempt(_ account: InventoryAccount, pending: LoginRefreshBlob?, conditions: Conditions,
                         change: inout UsageAttemptReport.PendingChange) async -> UsageAttemptReport.Result {
        if let until = conditions.readSuspendedUntil, until > OAuthTokenRefresher.milliseconds(now()) {
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, lockHeld: false)
        }
        // 슬롯의 자격이 이 계정 것임을 확인하지 못하면 키체인을 읽지 않고 보류 블롭도 되쓰지 않으며 사용량도 묻지
        // 않는다 — 대여 중인 슬롯의 살아 있는 토큰은 기증자의 것이라, 그 사용량을 이 계정의 성공 관측으로 기록하게
        // 된다. 보류 블롭은 그대로 둔다.
        guard conditions.ownsSlot else {
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, lockHeld: false)
        }
        guard let slot = BorrowAssembly.slot(configDir: account.configDir, account: keychainAccount) else {
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, lockHeld: false)
        }
        let mayRefresh = !conditions.refreshDisabled

        let bearer: LoginBearerToken
        if let pending {
            guard mayRefresh else { return .failure(.tokenExpired, retryAfterSeconds: nil, lockHeld: false) }
            let outcome = await refresher.writePending(pending, slot: slot, configDir: account.configDir,
                                                       ownsSlot: conditions.ownsSlotNow)
            switch settle(outcome, account: account, change: &change) {
            case .bearer(let token): bearer = token
            case .failure(let result): return result
            }
        } else {
            switch await reader.read(slot) {
            case .entryMissing:
                return .failure(.credentialMissing, retryAfterSeconds: nil, lockHeld: false)
            case .failed:
                return .failure(.credentialUnreadable, retryAfterSeconds: nil, lockHeld: false)
            case .blob(let blob):
                switch LoginCredentialProjection.project(blob) {
                case .dead:
                    return .failure(.tokenExpired, retryAfterSeconds: nil, lockHeld: false)
                case .unrecognized:
                    return .failure(.credentialUnreadable, retryAfterSeconds: nil, lockHeld: false)
                case .live(let live):
                    if !OAuthTokenRefresher.needsRefresh(expiresAt: live.expiresAt, at: now()) {
                        bearer = live.bearer
                    } else {
                        guard mayRefresh else {
                            return .failure(.tokenExpired, retryAfterSeconds: nil, lockHeld: false)
                        }
                        let outcome = await refresher.refresh(slot: slot, configDir: account.configDir,
                                                              ownsSlot: conditions.ownsSlotNow)
                        switch settle(outcome, account: account, change: &change) {
                        case .bearer(let token): bearer = token
                        case .failure(let result): return result
                        }
                    }
                }
            }
        }

        // 회차 시작의 확인은 그 뒤에 시작된 대여를 잡지 못한다. 대여는 레인 슬롯에 기증자 자격을 넣기 전에 진행
        // 중 단계의 기록을 먼저 쓰므로, 자격을 읽은 뒤 이 판독이 서면 읽은 자격은 이 계정 것이다. 서지 않으면
        // 사용량을 묻지 않는다. 보류 블롭은 지금까지 정한 대로 둔다 — 갱신기가 돌려준 토큰은 잠금 안에서 소유를
        // 확인한 뒤의 것이다.
        guard conditions.ownsSlotNow() else {
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, lockHeld: false)
        }
        switch await client.fetch(bearer) {
        case .success(let observation):
            return .success(observation)
        case .failure(let reason, let retryAfter):
            return .failure(reason, retryAfterSeconds: retryAfter, lockHeld: false)
        }
    }

    private enum Settled {
        case bearer(LoginBearerToken)
        case failure(UsageAttemptReport.Result)
    }

    private func settle(_ outcome: OAuthRefreshOutcome, account: InventoryAccount,
                        change: inout UsageAttemptReport.PendingChange) -> Settled {
        switch outcome {
        case .refreshed(let token):
            change = .clear
            log(UsageCollectionLog.refreshed(account.id))
            return .bearer(token)
        case .alreadyFresh(let token):
            change = .clear
            return .bearer(token)
        case .failed(let reason, let pending):
            // 보류 블롭이 없는 실패는 들고 있던 보류도 버린다 — 되쓰기 직전 슬롯을 다른 쓰기 주체가 바꿔 그 블롭을
            // 더는 쓰면 안 되는 경우다.
            change = pending.map { .set($0) } ?? .clear
            return .failure(.failure(reason, retryAfterSeconds: nil, lockHeld: false))
        case .lockHeld:
            return .failure(.failure(.tokenExpired, retryAfterSeconds: nil, lockHeld: true))
        }
    }
}

/// 회차 한 번의 결과.
struct UsageCollectionRound: Sendable {
    let state: UsageCollectionState
    /// 이번 회차에 시도한 계정 id.
    let attempted: [String]
    /// 시도할 때가 됐으나 회차 상한에 닿아 다음 회차로 넘긴 계정 id.
    let deferred: [String]
    /// 수집 상태 파일을 쓰지 못했다.
    let writeFailed: Bool
}

/// 수집기. 되쓰지 못한 갱신 블롭을 프로세스 메모리에만 든다.
actor UsageCollector {
    struct Configuration: Sendable {
        let stateFile: URL
        /// 로그인 판정 원장(`login-carry.json`). 판독 유예를 읽기만 한다.
        let loginLedgerFile: URL
        var roundLimit: Duration = .seconds(120)
        var concurrency = 4
    }

    private let configuration: Configuration
    private let attempt: UsageCollectionAttempt
    private let refreshDisabled: @Sendable () -> Bool
    private let ownership: @Sendable ([InventoryAccount]) -> UsageSlotOwnership
    private let now: @Sendable () -> Date
    private var pending: [String: LoginRefreshBlob] = [:]

    init(configuration: Configuration, attempt: UsageCollectionAttempt, refreshDisabled: @escaping @Sendable () -> Bool,
         ownership: @escaping @Sendable ([InventoryAccount]) -> UsageSlotOwnership) {
        self.configuration = configuration
        self.attempt = attempt
        self.refreshDisabled = refreshDisabled
        self.ownership = ownership
        self.now = attempt.now
    }

    /// 보류 중인 블롭이 있는 계정 id.
    var pendingAccounts: [String] { pending.keys.sorted() }

    /// 회차 한 번. 표지 파일과 대여·재결속 기록은 회차마다 다시 읽는다.
    func runRound(accounts: [InventoryAccount]) async -> UsageCollectionRound {
        let started = now()
        let deadline = started.addingTimeInterval(TimeInterval(configuration.roundLimit.components.seconds))
        let startedEpoch = OAuthUsageClient.epochSeconds(started)

        var state = UsageCollectionStore.load(from: configuration.stateFile).reconciled(with: accounts)
        for account in accounts where state.accounts[account.id] == nil {
            state.accounts[account.id] = UsageCollectionEntry(configDir: account.configDir)
        }
        // 메모리에 되쓰지 못한 블롭을 둔 계정은 다음 시도 시각과 상관없이 고르고, 회차 상한이 뒤로 미루지 않게
        // 큐 앞에 둔다 — 그동안 키체인에는 서버가 이미 회전시킨 리프레시 토큰이 남아 있다.
        let held = accounts.filter { pending[$0.id] != nil }
        let due = held + accounts.filter {
            pending[$0.id] == nil && (state.accounts[$0.id]?.nextAttemptAtEpoch ?? 0) <= startedEpoch
        }
        let ledger = LoginFeedLedger.load(from: configuration.loginLedgerFile, loadedAt: started).contents
        let disabled = refreshDisabled()
        let ownership = self.ownership
        let slots = ownership(accounts)

        let tasks = due.map { account in
            (account, pending[account.id], UsageCollectionAttempt.Conditions(
                readSuspendedUntil: Self.readSuspension(ledger, account),
                refreshDisabled: disabled, ownsSlot: slots.allowsRefresh(configDir: account.configDir),
                ownsSlotNow: { ownership(accounts).allowsRefresh(configDir: account.configDir) }))
        }
        let attempt = self.attempt
        let now = self.now
        let limit = max(configuration.concurrency, 1)
        let (reports, deferred) = await withTaskGroup(of: UsageAttemptReport.self,
                                                      returning: ([UsageAttemptReport], [String]).self) { group in
            var queue = tasks[...]
            var running = 0
            var reports: [UsageAttemptReport] = []
            while running < limit, now() < deadline, let next = queue.popFirst() {
                group.addTask { await attempt.run(next.0, pending: next.1, conditions: next.2) }
                running += 1
            }
            while let report = await group.next() {
                reports.append(report)
                if now() < deadline, let next = queue.popFirst() {
                    group.addTask { await attempt.run(next.0, pending: next.1, conditions: next.2) }
                }
            }
            return (reports, queue.map(\.0.id))
        }

        for report in reports {
            apply(report, to: &state)
        }
        var writeFailed = false
        do {
            try UsageCollectionStore.write(state, to: configuration.stateFile)
        } catch {
            writeFailed = true
        }
        return UsageCollectionRound(state: state, attempted: reports.map(\.accountID).sorted(), deferred: deferred,
                                    writeFailed: writeFailed)
    }

    private func apply(_ report: UsageAttemptReport, to state: inout UsageCollectionState) {
        switch report.pending {
        case .keep: break
        case .clear: pending[report.accountID] = nil
        case .set(let blob): pending[report.accountID] = blob
        }
        guard var entry = state.accounts[report.accountID] else { return }
        entry.lastAttemptAtEpoch = report.attemptedAtEpoch
        switch report.result {
        case .success(let observation):
            entry.lastSuccess = UsageCollectionSuccess(observation)
            entry.lastReason = nil
            entry.consecutiveFailures = 0
        case .failure(let reason, _, _):
            entry.lastReason = reason
            entry.consecutiveFailures += 1
        }
        entry.nextAttemptAtEpoch = report.attemptedAtEpoch
            + UsageCollectionSchedule.delay(report.result, failures: entry.consecutiveFailures)
        state.accounts[report.accountID] = entry
    }

    /// 그 계정의 판독 유예 시각. 원장 항목의 `config_dir` 이 인벤토리와 같을 때만 믿는다.
    private static func readSuspension(_ ledger: LoginFeedLedgerContents, _ account: InventoryAccount) -> Int64? {
        guard let entry = ledger.entries[account.id], entry.configDir == account.configDir else { return nil }
        return entry.record.readSuspensionUntil
    }
}
