import Foundation
import os

// 수집 회차. 다음 시도 시각이 된 계정과 되쓰지 못한 갱신 블롭을 메모리에 둔 계정을 골라 자격을 읽고(필요하면
// 갱신하거나 보류 블롭을 되쓰고) 사용량을 받아 수집 상태 파일에 쓴다. 한 회차의 시간 상한은 감시견에서 발행
// 틱 하나를 뺀 값이고, 상한에 닿으면 아직 시작하지 않은 계정은 다음 회차로 넘긴다. 이미 받은 갱신 응답의
// 블롭은 버리지 않는다. 동시에 도는 계정은 넷까지다.
//
// 계정 작업은 구조적 자식 태스크라 호출자의 태스크 실행기 선호를 물려받는다. 회차를 여는 쪽은 협력 풀을
// 거치지 않도록 선호를 주고 부른다.

/// 계정과 레인의 대응. 자격 파일 신호·자격의 주인 판정·대여 단계 경합 처리가 모두 이 대응만 읽는다.
struct UsageLaneLink: Sendable, Equatable {
    /// 풀 바인딩과 재결속 백업을 찾을 레인. 계정의 설정 디렉터리가 레인 설정 디렉터리 표에 없으면 nil.
    let lane: LaneID?
    /// 계정의 설정 디렉터리가 대여 기록의 레인 디렉터리다.
    let borrowLane: Bool

    /// 인벤토리 계정의 설정 디렉터리를 레인 설정 디렉터리 표와 대여 기록의 레인 디렉터리에 맞춘다(축자).
    /// 어느 쪽에도 맞지 않으면 레인에 걸리지 않은 계정이라 nil 이다.
    static func link(configDir: String, borrowRecord: BorrowRecordRead,
                     laneConfigRoots: [String: URL]) -> UsageLaneLink? {
        let lane = laneConfigRoots.filter { $0.value.path == configDir }.keys.sorted().first
            .flatMap(LaneID.init(rawValue:))
        var borrowLane = false
        if case .valid(let record) = borrowRecord { borrowLane = record.laneConfigDir == configDir }
        guard lane != nil || borrowLane else { return nil }
        return UsageLaneLink(lane: lane, borrowLane: borrowLane)
    }
}

/// 계정의 키체인 슬롯에 든 자격의 주인.
enum UsageSlotOwner: Sendable, Equatable {
    /// 그 계정 것이다. 사용량 요청·갱신·되쓰기를 한다.
    case own
    /// 다른 계정 것이다.
    case other
    /// 레인 슬롯에는 다른 계정의 자격이 들고, 이 계정의 자격은 금고에 파킹돼 있다. 금고 슬롯 이름을 만들 수 있는
    /// id 일 때만 이 값이다.
    case parked
    /// 기록으로 정할 수 없다.
    case unknown
    /// 그 계정의 자격이 대여 기록의 레인 슬롯(`configDir`)에 든다 — 비공유 차용으로 기증자 자기 슬롯을 비운
    /// 동안이다. 사용량 요청만 하고 갱신·되쓰기는 하지 않는다. 레인 슬롯의 되쓰기는 대여 장치 몫이다.
    case donorLane(configDir: String)
}

/// 풀 파일 판독.
enum UsagePoolRead: Sendable {
    case absent
    case unreadable
    case file(PoolFile)
}

/// 자격의 주인 판정이 읽는 기록. 대여·재결속 기록을 읽기만 한다.
struct UsageSlotRecords: Sendable {
    var borrow: BorrowRecordRead
    var pool: UsagePoolRead
    var backups: [LaneID: RebindBackup.Read]

    /// 자격의 주인 판정 표. 위에서부터 먼저 맞는 줄을 쓴다.
    /// - 대여 기록을 읽지 못하면 어느 슬롯에 다른 계정의 자격이 드는지 가를 수 없어 모두 확인 불가다.
    /// - 대여 기록이 `borrowed` 단계(`shared` 제외)이고 공유 차용이 아니면, 기록의 기증자 계정은 자기 슬롯이
    ///   비어 있고 자격이 기록의 레인 슬롯에 든다. 기록의 기증자 디렉터리가 계정의 것과 다르거나 그 레인의
    ///   재결속 기록이 주인을 정하지 못하면 확인 불가다.
    /// - 레인에 걸리지 않은 계정은 그 계정 것이다.
    /// - 레인에 걸린 계정은 풀 파일을 읽지 못하거나, 그 레인의 재결속 백업을 읽지 못하거나 백업의 재결속이
    ///   끝나지 않았으면 확인 불가다.
    /// - 대여 기록의 홈 계정은 대여 단계로 가른다(``homeOwner(during:)``). 차용 중에는 바인딩이 기증자를
    ///   가리키므로 바인딩 비교보다 먼저 본다.
    /// - 바인딩의 slug 가 다른 계정이면 파킹이다. 바인딩이 이 계정이면, 기록에 다른 홈이 적혔거나 대여 레인이
    ///   아닐 때 그 계정 것이다.
    /// - 남은 대여 레인(기록에 홈이 없거나 바인딩이 없음)은 슬롯의 대여 단계로 가른다(``owner(during:)``).
    ///
    /// 파킹은 금고 슬롯 이름을 만들 수 있는 id 일 때만이고, 만들 수 없으면 확인 불가다.
    func owner(of account: InventoryAccount, laneConfigRoots: [String: URL]) -> UsageSlotOwner {
        if case .corrupt = borrow { return .unknown }
        if let donor = donorLaneOwner(of: account, laneConfigRoots: laneConfigRoots) { return donor }
        guard let link = UsageLaneLink.link(configDir: account.configDir, borrowRecord: borrow,
                                            laneConfigRoots: laneConfigRoots) else { return .own }
        var binding: PoolFile.Binding?
        if let lane = link.lane {
            switch rebindRead(lane) {
            case .unconfirmed: return .unknown
            case .settled(let settled): binding = settled
            }
        }
        let parked: UsageSlotOwner = AccountSlug(account.id) == nil ? .unknown : .parked
        var record: BorrowRecord?
        if case .valid(let valid) = borrow { record = valid }
        if let record, record.home == account.id, let home = Self.homeOwner(during: record.phase) {
            return home == .parked ? parked : home
        }
        if let binding {
            if binding.slug != account.id { return parked }
            if !link.borrowLane || record?.home != nil { return .own }
        }
        guard link.borrowLane, let record else { return .own }
        return Self.owner(during: record.phase)
    }

    /// 대여 기록의 홈 계정의 위치. 파킹하기 전 단계는 바인딩으로 정하므로 nil 이다.
    ///
    /// 레인 자격을 금고에 파킹한 뒤 기증자 자격을 넣고 기증자 슬롯을 비우는 동안과, 되돌려 넣는 동안은 확인
    /// 불가다. 기증자 자격이 레인에 든 동안과 기증자 자격을 되쓰는 동안은 공유 차용까지 파킹이고, 되돌려 넣은
    /// 뒤는 그 계정 것이다.
    private static func homeOwner(during phase: BorrowPhase) -> UsageSlotOwner? {
        switch phase {
        case .none, .intent(.admit), .intent(.park):
            return nil
        case .intent(.inject), .intent(.empty), .returning(.reinject):
            return .unknown
        case .borrowed, .returning(.writeback):
            return .parked
        case .returning(.settle), .returning(.publish):
            return .own
        }
    }

    /// 비공유 차용의 기증자 판정. 그 계정이 비공유 `borrowed` 기록의 기증자가 아니면 nil 이다.
    private func donorLaneOwner(of account: InventoryAccount, laneConfigRoots: [String: URL]) -> UsageSlotOwner? {
        guard case .valid(let record) = borrow, case .borrowed(let step) = record.phase, step != .shared,
              !record.share, let donor = record.donor, donor.id == account.id
        else { return nil }
        guard donor.configDir == account.configDir else { return .unknown }
        if let lane = UsageLaneLink.link(configDir: record.laneConfigDir, borrowRecord: borrow,
                                         laneConfigRoots: laneConfigRoots)?.lane,
           case .unconfirmed = rebindRead(lane) {
            return .unknown
        }
        return .donorLane(configDir: record.laneConfigDir)
    }

    private enum RebindRead {
        /// 풀 파일이나 재결속 백업을 읽지 못했거나 백업의 재결속이 끝나지 않았다.
        case unconfirmed
        /// 재결속이 끝난 레인의 바인딩. 바인딩이 없으면 nil.
        case settled(PoolFile.Binding?)
    }

    private func rebindRead(_ lane: LaneID) -> RebindRead {
        let binding: PoolFile.Binding?
        switch pool {
        case .absent: binding = nil
        case .unreadable: return .unconfirmed
        case .file(let file): binding = file.bindings.first { $0.lane == lane.rawValue }
        }
        switch backups[lane] ?? .absent {
        case .absent: break
        case .unreadable: return .unconfirmed
        case .valid(let backup):
            guard backup.isSettled(binding: binding) else { return .unconfirmed }
        }
        return .settled(binding)
    }

    /// 대여 레인 슬롯의 주인. 기증자 자격을 넣기 전과 레인 자격을 되돌린 뒤는 그 계정 것, 넣거나 되돌리는
    /// 중은 확인 불가, 기증자 자격이 든 동안은 다른 계정 것이다.
    static func owner(during phase: BorrowPhase) -> UsageSlotOwner {
        switch phase {
        case .none, .intent(.admit), .intent(.park), .returning(.settle), .returning(.publish):
            return .own
        case .intent(.inject), .returning(.writeback), .returning(.reinject):
            return .unknown
        case .intent(.empty), .borrowed:
            return .other
        }
    }
}

/// 프로덕션 판독. 판정할 때마다 기록을 다시 읽는다.
struct UsageSlotOwnerReader: Sendable {
    let borrowRecord: any BorrowRecordStoring
    let layout: VaultLayout
    let laneConfigRoots: [String: URL]

    func records() -> UsageSlotRecords {
        let poolFile = layout.poolFile
        let pool: UsagePoolRead
        if !FileManager.default.fileExists(atPath: poolFile.path) {
            pool = .absent
        } else if case .contents(let data) = BoundedFileRead.read(poolFile, limit: BorrowExclusion.poolReadLimit),
                  let file = try? PoolFile.decode(data) {
            pool = .file(file)
        } else {
            pool = .unreadable
        }
        var backups: [LaneID: RebindBackup.Read] = [:]
        for lane in LaneID.all { backups[lane] = RebindBackup.read(in: layout, lane: lane) }
        return UsageSlotRecords(borrow: borrowRecord.read(), pool: pool, backups: backups)
    }

    func owner(of account: InventoryAccount) -> UsageSlotOwner {
        records().owner(of: account, laneConfigRoots: laneConfigRoots)
    }

    /// 기록을 한 번 읽어 여러 계정에 답하는 값.
    func positions() -> UsageAccountPositions {
        let vault = BorrowVaultHomeOrg(layout: layout)
        return UsageAccountPositions(records: records(), laneConfigRoots: laneConfigRoots,
                                     vaultOrg: { vault.organization(homeSlug: $0) })
    }
}

/// 한 번 읽은 기록으로 계정마다 자격의 위치와 행의 조직을 답한다.
struct UsageAccountPositions: Sendable {
    let records: UsageSlotRecords
    let laneConfigRoots: [String: URL]
    /// 금고 스냅숏의 조직. 모르면 nil.
    let vaultOrg: @Sendable (_ slug: String) -> OrgHash?

    func owner(of account: InventoryAccount) -> UsageSlotOwner {
        records.owner(of: account, laneConfigRoots: laneConfigRoots)
    }

    /// 그 계정 행의 조직. 행의 사용률은 그 계정 것이므로 조직도 그 계정의 조직이어야 한다.
    ///
    /// 레인에 걸리지 않은 계정은 위치와 상관없이 자기 설정 디렉터리의 조직이다. 레인에 걸린 계정의 설정
    /// 디렉터리에는 지금 레인에 든 계정의 신원이 적히므로, 자기 자격이 레인에 들었을 때만 그 조직을 쓰고
    /// 파킹됐으면 금고 스냅숏의 조직, 위치를 정하지 못하면 nil 이다.
    func orgHash(of account: InventoryAccount, directoryOrg: OrgHash?) -> OrgHash? {
        guard UsageLaneLink.link(configDir: account.configDir, borrowRecord: records.borrow,
                                 laneConfigRoots: laneConfigRoots) != nil else { return directoryOrg }
        switch owner(of: account) {
        case .own, .donorLane: return directoryOrg
        case .parked: return vaultOrg(account.id)
        case .other, .unknown: return nil
        }
    }
}

/// 실패한 단계. 다음 시도 시각을 정한다 — 닫힌 사유 하나가 여러 원인을 덮는다.
enum UsageFailureCause: Sendable, Equatable {
    /// 키체인 판독 실패·판독 유예.
    case credentialRead
    /// 대여·재결속 때문에 자격의 주인을 확인하지 못함.
    case ownershipUnconfirmed
    /// 갱신 잠금이 이미 쥐어져 있음.
    case lockAlreadyHeld
    /// 그 밖의 실패.
    case other
}

/// 계정 시도 하나의 끝.
struct UsageAttemptReport: Sendable {
    enum Result: Sendable, Equatable {
        case success(OAuthUsageObservation)
        case failure(UsageCollectionReason, retryAfterSeconds: Int64?, cause: UsageFailureCause)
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

/// 다음 시도까지의 간격(초). 실패는 원인별 표를 따른다.
enum UsageCollectionSchedule {
    static let successSeconds: Int64 = 300
    static let credentialFailureSeconds: Int64 = 1800
    static let ownershipSeconds: Int64 = 300
    static let lockHeldSeconds: Int64 = 300
    static let rateLimitDefaultSeconds: Int64 = 600
    static let rateLimitCapSeconds: Int64 = 3600
    static let backoffBaseSeconds: Int64 = 300
    static let backoffCapSeconds: Int64 = 1800

    /// `failures` 는 이번 실패를 센 연속 실패 수다.
    static func delay(_ result: UsageAttemptReport.Result, failures: Int) -> Int64 {
        switch result {
        case .success:
            return successSeconds
        case .failure(_, _, .credentialRead):
            return credentialFailureSeconds
        case .failure(_, _, .ownershipUnconfirmed):
            return ownershipSeconds
        case .failure(_, _, .lockAlreadyHeld):
            return lockHeldSeconds
        case .failure(.rateLimited, let retryAfter, .other):
            return min(max(retryAfter ?? rateLimitDefaultSeconds, 1), rateLimitCapSeconds)
        case .failure(_, _, .other):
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
    /// 되쓰기를 마친 계정의 설정 디렉터리에 자격 파일 신호를 한 번 보낸다.
    let credentialsSignal: @Sendable (InventoryAccount) -> Void
    let log: @Sendable (String) -> Void
    let now: @Sendable () -> Date

    /// 회차가 정한 조건.
    struct Conditions: Sendable {
        /// 판독 유예가 끝나는 시각(ms). 지금보다 미래면 판독하지 않는다.
        var readSuspendedUntil: Int64?
        var refreshDisabled: Bool
        /// 새 갱신 요청을 시작해도 되는가. 에이전트 수명 마감까지 남은 시간이 회차 상한보다 짧으면 거짓이다.
        var requestAllowed: @Sendable () -> Bool
        /// 그 슬롯 자격의 주인. 부를 때마다 대여·재결속 기록을 다시 읽는다.
        var owner: @Sendable () -> UsageSlotOwner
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
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .credentialRead)
        }
        // 슬롯의 자격이 이 계정 것임을 확인하지 못하면 키체인을 읽지 않고 보류 블롭도 되쓰지 않으며 사용량도 묻지
        // 않는다 — 대여 중인 슬롯의 살아 있는 토큰은 기증자의 것이라, 그 사용량을 이 계정의 성공 관측으로 기록하게
        // 된다. 보류 블롭은 그대로 둔다. 비공유 차용의 기증자는 레인 슬롯에서 사용량만 받는다.
        switch conditions.owner() {
        case .own:
            break
        case .donorLane(let laneConfigDir):
            return await donorLaneAttempt(laneConfigDir: laneConfigDir, conditions: conditions)
        case .other, .parked, .unknown:
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .ownershipUnconfirmed)
        }
        guard let slot = BorrowAssembly.slot(configDir: account.configDir, account: keychainAccount) else {
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .credentialRead)
        }
        let mayRefresh = !conditions.refreshDisabled

        let bearer: LoginBearerToken
        if let pending {
            guard mayRefresh else { return .failure(.tokenExpired, retryAfterSeconds: nil, cause: .other) }
            let outcome = await refresher.writePending(pending, slot: slot, configDir: account.configDir,
                                                       owner: conditions.owner)
            switch settle(outcome, account: account, change: &change) {
            case .bearer(let token): bearer = token
            case .failure(let result): return result
            }
        } else {
            switch await reader.read(slot) {
            case .entryMissing:
                return .failure(.credentialMissing, retryAfterSeconds: nil, cause: .credentialRead)
            case .failed:
                return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .credentialRead)
            case .blob(let blob):
                switch LoginCredentialProjection.project(blob) {
                case .dead:
                    return .failure(.tokenExpired, retryAfterSeconds: nil, cause: .other)
                case .unrecognized:
                    return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .credentialRead)
                case .live(let live):
                    if !OAuthTokenRefresher.needsRefresh(expiresAt: live.expiresAt, at: now()) {
                        bearer = live.bearer
                    } else {
                        guard mayRefresh else {
                            return .failure(.tokenExpired, retryAfterSeconds: nil, cause: .other)
                        }
                        let outcome = await refresher.refresh(slot: slot, configDir: account.configDir,
                                                              owner: conditions.owner,
                                                              requestAllowed: conditions.requestAllowed)
                        switch settle(outcome, account: account, change: &change) {
                        case .bearer(let token): bearer = token
                        case .failure(let result): return result
                        }
                    }
                }
            }
        }

        // 회차 시작의 확인은 그 뒤에 시작된 대여를 잡지 못한다. 대여는 레인 슬롯에 기증자 자격을 넣기 전에 진행
        // 중 단계의 기록을 먼저 쓰므로, 자격을 읽은 뒤 이 판정이 서면 읽은 자격은 이 계정 것이다. 서지 않으면
        // 사용량을 묻지 않는다. 보류 블롭은 지금까지 정한 대로 둔다.
        guard conditions.owner() == .own else {
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .ownershipUnconfirmed)
        }
        switch await client.fetch(bearer) {
        case .success(let observation):
            return .success(observation)
        case .failure(let reason, let retryAfter):
            return .failure(reason, retryAfterSeconds: retryAfter, cause: .other)
        }
    }

    /// 비공유 차용의 기증자 시도. 대여 기록의 레인 슬롯에 든 기증자 자격으로 사용량만 받는다 — 갱신도 되쓰기도
    /// 자격 파일 신호도 없고 보류 블롭은 건드리지 않는다. 토큰이 만료됐거나 만료가 가까우면 요청하지 않는다.
    /// 요청 직전에 기록을 다시 읽어 같은 레인의 기증자 판정이 서지 않으면(단계가 바뀜·공유 차용·기증자가 바뀜·
    /// 기록 판독 불가) 요청하지 않는다.
    private func donorLaneAttempt(laneConfigDir: String, conditions: Conditions) async -> UsageAttemptReport.Result {
        guard let slot = BorrowAssembly.slot(configDir: laneConfigDir, account: keychainAccount) else {
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .credentialRead)
        }
        let bearer: LoginBearerToken
        switch await reader.read(slot) {
        case .entryMissing:
            return .failure(.credentialMissing, retryAfterSeconds: nil, cause: .credentialRead)
        case .failed:
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .credentialRead)
        case .blob(let blob):
            switch LoginCredentialProjection.project(blob) {
            case .dead:
                return .failure(.tokenExpired, retryAfterSeconds: nil, cause: .other)
            case .unrecognized:
                return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .credentialRead)
            case .live(let live):
                guard !OAuthTokenRefresher.needsRefresh(expiresAt: live.expiresAt, at: now()) else {
                    return .failure(.tokenExpired, retryAfterSeconds: nil, cause: .other)
                }
                bearer = live.bearer
            }
        }
        guard conditions.owner() == .donorLane(configDir: laneConfigDir) else {
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .ownershipUnconfirmed)
        }
        switch await client.fetch(bearer) {
        case .success(let observation):
            return .success(observation)
        case .failure(let reason, let retryAfter):
            return .failure(reason, retryAfterSeconds: retryAfter, cause: .other)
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
            credentialsSignal(account)
            return .bearer(token)
        case .alreadyFresh(let token):
            change = .clear
            return .bearer(token)
        case .failed(let reason, let cause, let pending):
            // 보류 블롭이 없는 실패는 들고 있던 보류도 버린다 — 되쓰기 직전 슬롯을 다른 쓰기 주체가 바꿔 그 블롭을
            // 더는 쓰면 안 되는 경우다. 잠금을 쥐지 못했거나 주인을 확인하지 못한 보류 되쓰기는 블롭을 그대로
            // 돌려준다.
            change = pending.map { .set($0) } ?? .clear
            return .failure(.failure(reason, retryAfterSeconds: nil, cause: cause))
        }
    }
}

/// 첫 설치의 갱신 중지. 설치 기록 파일이 없으면 회차를 열기 전에 갱신 중지 표지를 만들고 그다음 기록을 남긴다.
/// 기록이 있으면 표지를 건드리지 않는다 — 사람이 지운 표지는 재설치나 수집 상태 파일의 삭제·손상에도 다시 생기지
/// 않는다. 표지를 만들지 못하면 기록을 남기지 않아 다음 회차가 다시 시도한다.
struct UsageCollectionInstall: Sendable {
    static let schema = "cc-lane-usage-collection-install v1"

    let record: URL
    let marker: URL
    let now: @Sendable () -> Date

    /// 회차 전에 부른다. 표지가 있어야 하는데 만들지 못했으면 참이고, 그 회차는 갱신과 되쓰기 없이 사용량만 받는다.
    func prepare() -> Bool {
        let files = FileManager.default
        guard !files.fileExists(atPath: record.path) else { return false }
        if !files.fileExists(atPath: marker.path) {
            do {
                try StoreIO.ensureDirectory(at: marker.deletingLastPathComponent())
                try StoreIO.writeAtomic(Data(), to: marker)
            } catch {
                return true
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(Record(schema: Self.schema,
                                                 installedAtEpoch: OAuthUsageClient.epochSeconds(now()))) {
            try? StoreIO.writeAtomic(data, to: record)
        }
        return false
    }

    private struct Record: Codable {
        let schema: String
        let installedAtEpoch: Int64

        enum CodingKeys: String, CodingKey {
            case schema
            case installedAtEpoch = "installed_at_epoch"
        }
    }
}

/// 조립된 사용량 수집기. 실행 타깃은 수집 주기마다 회차를 열기만 한다.
package struct UsageCollection: Sendable {
    let collector: UsageCollector
    let install: UsageCollectionInstall

    /// 수집 회차 한 번. 첫 설치의 갱신 중지를 먼저 확인한다. 결과는 수집 상태 파일에 남는다.
    package func runRound(accounts: [InventoryAccount]) async {
        let markerMissing = install.prepare()
        _ = await collector.runRound(accounts: accounts, refreshForcedOff: markerMissing)
    }

    /// keychain 저장소와 ACL 점검기는 로그인 판정기 입구가 만들어 넘긴다. 전송·갱신기·사용량 클라이언트·자격의
    /// 주인 판독·갱신 중지 표지 확인을 여기서 묶는다. 대여 기록은 사용량 디렉터리의 것을, 풀 파일과 재결속
    /// 백업은 엔진 vault 의 것을 판정마다 다시 읽는다.
    static func assemble(store: any KeychainStore, access: any LoginCredentialAccessChecking, keychainAccount: String,
                         usage: UsageEnvironment, engine: EngineEnv, credentialsSignal: LaneCredentialsSignal,
                         lifetimeRemaining: @escaping @Sendable () -> Duration?) -> UsageCollection {
        let reader = LoginKeychainReader(store: store, access: access)
        let transport = OAuthURLSessionTransport()
        let attempt = UsageCollectionAttempt(
            keychainAccount: keychainAccount, reader: reader,
            refresher: OAuthTokenRefresher(reader: reader, store: store, access: access, transport: transport),
            client: OAuthUsageClient(transport: transport),
            credentialsSignal: { account in
                credentialsSignal.send(configDir: account.configDir, accountID: account.id)
            },
            log: UsageCollectionLog.system,
            now: { Date() })
        let owners = UsageSlotOwnerReader(
            borrowRecord: BorrowRecordFile(url: usage.usageDirectory.appendingPathComponent("borrow.json")),
            layout: engine.vault, laneConfigRoots: engine.laneConfigRoots)
        let marker = usage.usageRefreshDisabledFile
        let configuration = UsageCollector.Configuration(
            stateFile: usage.usageCollectionFile, loginLedgerFile: LoginFeedLedger.file(in: usage.usageDirectory))
        return UsageCollection(
            collector: UsageCollector(
                configuration: configuration, attempt: attempt,
                refreshDisabled: { FileManager.default.fileExists(atPath: marker.path) },
                owner: { owners.owner(of: $0) }, lifetimeRemaining: lifetimeRemaining),
            install: UsageCollectionInstall(record: usage.usageCollectionInstallFile, marker: marker,
                                            now: { Date() }))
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
        var roundLimit: Duration = LoginFeedSchedule.collectionRoundLimit
        var concurrency = 4
    }

    private let configuration: Configuration
    private let attempt: UsageCollectionAttempt
    private let refreshDisabled: @Sendable () -> Bool
    private let owner: @Sendable (InventoryAccount) -> UsageSlotOwner
    /// 에이전트 수명 마감까지 남은 시간. 수명이 없으면 nil.
    private let lifetimeRemaining: @Sendable () -> Duration?
    private let now: @Sendable () -> Date
    private var pending: [String: LoginRefreshBlob] = [:]

    init(configuration: Configuration, attempt: UsageCollectionAttempt, refreshDisabled: @escaping @Sendable () -> Bool,
         owner: @escaping @Sendable (InventoryAccount) -> UsageSlotOwner,
         lifetimeRemaining: @escaping @Sendable () -> Duration? = { nil }) {
        self.configuration = configuration
        self.attempt = attempt
        self.refreshDisabled = refreshDisabled
        self.owner = owner
        self.lifetimeRemaining = lifetimeRemaining
        self.now = attempt.now
    }

    /// 보류 중인 블롭이 있는 계정 id.
    var pendingAccounts: [String] { pending.keys.sorted() }

    /// 회차 한 번. 표지 파일과 대여·재결속 기록은 회차마다 다시 읽는다. `refreshForcedOff` 면 표지가 없어도
    /// 갱신과 되쓰기를 하지 않는다 — 첫 설치에서 표지를 만들지 못한 회차다.
    func runRound(accounts: [InventoryAccount], refreshForcedOff: Bool = false) async -> UsageCollectionRound {
        let started = now()
        let roundLimit = configuration.roundLimit
        let deadline = started.addingTimeInterval(TimeInterval(roundLimit.components.seconds))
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
        let disabled = refreshForcedOff || refreshDisabled()
        let owner = self.owner
        let lifetimeRemaining = self.lifetimeRemaining
        let requestAllowed: @Sendable () -> Bool = {
            guard let remaining = lifetimeRemaining() else { return true }
            return remaining >= roundLimit
        }

        let tasks = due.map { account in
            (account, pending[account.id], UsageCollectionAttempt.Conditions(
                readSuspendedUntil: Self.readSuspension(ledger, account), refreshDisabled: disabled,
                requestAllowed: requestAllowed, owner: { owner(account) }))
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
