import Foundation
import os

// 수집 회차. 다음 시도 시각이 된 계정과 되쓰지 못한 갱신 블롭을 메모리에 둔 계정을 골라 자격을 읽고(필요하면
// 갱신하거나 보류 블롭을 되쓰고) 사용량을 받아 수집 상태 파일에 쓴다. 한 회차의 시간 상한은 감시견에서 발행
// 틱 하나를 뺀 값이고, 상한에 닿으면 아직 시작하지 않은 계정은 다음 회차로 넘긴다. 이미 받은 갱신 응답의
// 블롭은 버리지 않는다. 동시에 도는 계정은 넷까지다.
//
// 기기가 잠들었거나 아무것도 돌지 않는 채 잠겼으면 네트워크 요청을 보내지 않는다. 그런 회차는 되쓰지 못한 갱신
// 블롭만 되쓰고 계정의 상태는 그대로 둔다. 다시 쓰이기 시작하면 많이 밀린 계정의 시도를 몇 분에 걸쳐 흩는다. 서버가
// 자격을 거듭 거부한 계정은 저장된 자격이 바뀔 때까지 요청을 멈춘다.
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

/// 계정의 키체인 슬롯에 든 자격의 주인, 곧 그 계정의 자격이 지금 든 자리.
enum UsageSlotOwner: Sendable, Equatable {
    /// 그 계정 것이다. 사용량 요청·갱신·되쓰기를 한다.
    case own
    /// 다른 계정 것이다.
    case other
    /// 이 계정의 자격은 금고에 파킹돼 있다. 금고 슬롯 이름을 만들 수 있는 id 일 때만 이 값이다. 금고 슬롯에서
    /// 사용량 요청·갱신·되쓰기를 한다.
    case parked
    /// 재결속으로 다른 레인에 결속된 풀 계정이다. 자격은 그 레인 슬롯(`configDir`)에 들고, 거기서 사용량 요청·
    /// 갱신·되쓰기를 한다. `generation` 은 그 바인딩의 것이다.
    case boundLane(configDir: String, generation: Int64)
    /// 기록으로 정할 수 없다.
    case unknown
    /// 그 계정의 자격이 대여 기록의 레인 슬롯(`configDir`)에 든다 — 비공유 차용으로 기증자 자기 슬롯을 비운
    /// 동안이다. 사용량 요청만 하고 갱신·되쓰기는 하지 않는다. 레인 슬롯의 되쓰기는 대여 장치 몫이다.
    case donorLane(configDir: String)
}

/// 계정 하나의 자격이 있는 위치. 같은 위치인지는 값 비교로 정한다 — 다른 계정이 들어갔다 나와 슬롯이 겉보기에 같아도
/// 표식이 달라 다른 위치로 비교된다.
struct UsageSlotPosition: Sendable, Equatable {
    /// 이 계정에 닿는 기록의 표식. 닿지 않는 레인의 재결속이나 남의 차용은 들지 않는다.
    struct Marks: Sendable, Equatable {
        /// 관련 레인마다 풀 바인딩의 generation.
        var generations: [String: Int64] = [:]
        /// 이 계정에 닿는 대여 기록의 nonce 와 단계.
        var borrow: String?
    }

    /// 레인 슬롯의 자리.
    struct Seat: Sendable, Equatable {
        let configDir: String
        /// 레인 이름. 레인 설정 디렉터리 표에 없는 대여 레인이면 빈 문자열이다.
        let lane: String
    }

    var owner: UsageSlotOwner
    /// 이 계정의 자격이 든 레인 슬롯. 자기 디렉터리나 금고에 들었으면 nil.
    var seat: Seat?
    /// 계정의 설정 디렉터리가 걸린 레인 이름. 없으면 빈 문자열.
    var linkedLane = ""
    var marks = Marks()

    func moved(to owner: UsageSlotOwner) -> UsageSlotPosition {
        UsageSlotPosition(owner: owner, seat: nil, linkedLane: linkedLane, marks: marks)
    }
}

/// 기록만으로 정한 판정. 키체인은 보지 않는다.
struct UsageSlotJudgement: Sendable, Equatable {
    var position: UsageSlotPosition
    /// 어느 레인에도 결속되지 않은 풀 계정이다. 자격이 금고에 있는지는 파킹 슬롯을 봐야 정해진다.
    var checksParking = false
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
    /// - 관련 레인의 풀 파일이나 재결속 백업을 읽지 못하거나 백업의 재결속이 끝나지 않았으면 확인 불가다. 관련
    ///   레인은 계정의 설정 디렉터리가 걸린 레인, 풀 바인딩이 이 계정인 레인, 백업의 이전·대상이 이 계정인 레인이다.
    /// - 대여 기록의 홈 계정은 대여 단계로 가른다(``homeOwner(during:)``). 차용 중에는 바인딩이 기증자를
    ///   가리키므로 바인딩 비교보다 먼저 본다.
    /// - 자기 레인의 바인딩이 이 계정이면 그 계정 것이다. 홈이 없는 대여 기록의 대여 레인이면 슬롯의 대여 단계로
    ///   가른다(``owner(during:)``).
    /// - 다른 레인 하나에 결속된 풀 계정은 그 레인 슬롯에 자격이 든다. 둘 이상에 결속됐으면 한 사본의 갱신이 다른
    ///   사본을 무효로 만들므로 확인 불가다.
    /// - 자기 레인의 바인딩이 다른 계정이면 파킹이다.
    /// - 남은 대여 레인(바인딩이 없음)은 슬롯의 대여 단계로 가르고, 그 밖은 그 계정 것이다. 어느 레인에도 결속되지
    ///   않은 풀 계정이면 파킹 슬롯을 봐야 한다고 함께 답한다.
    ///
    /// 파킹은 금고 슬롯 이름을 만들 수 있는 id 일 때만이고, 만들 수 없으면 확인 불가다.
    func judgement(of account: InventoryAccount, laneConfigRoots: [String: URL]) -> UsageSlotJudgement {
        guard borrow != .corrupt else { return UsageSlotJudgement(position: UsageSlotPosition(owner: .unknown)) }
        let link = UsageLaneLink.link(configDir: account.configDir, borrowRecord: borrow,
                                      laneConfigRoots: laneConfigRoots)
        let linkedLane = link?.lane?.rawValue ?? ""
        var record: BorrowRecord?
        if case .valid(let valid) = borrow { record = valid }
        let bound = poolBindings.filter { $0.slug == account.id }
        let related = relatedLanes(of: account, link: link, bound: bound)

        func answer(_ owner: UsageSlotOwner, seat: UsageSlotPosition.Seat? = nil,
                    checksParking: Bool = false) -> UsageSlotJudgement {
            var marks = UsageSlotPosition.Marks()
            for binding in poolBindings where related.contains(where: { $0.rawValue == binding.lane }) {
                marks.generations[binding.lane] = binding.generation
            }
            if let record, record.home == account.id || record.donor?.id == account.id || link?.borrowLane == true
                || bound.contains(where: { laneConfigRoots[$0.lane]?.path == record.laneConfigDir }) {
                marks.borrow = "\(record.nonce) \(record.phase.stageName)"
            }
            return UsageSlotJudgement(position: UsageSlotPosition(owner: owner, seat: seat, linkedLane: linkedLane,
                                                                  marks: marks),
                                      checksParking: checksParking)
        }
        let parked: UsageSlotOwner = AccountSlug(account.id) == nil ? .unknown : .parked
        let ownSeat = link.map { _ in UsageSlotPosition.Seat(configDir: account.configDir, lane: linkedLane) }

        if let donor = donorLaneOwner(of: account, laneConfigRoots: laneConfigRoots) { return answer(donor) }
        for lane in related {
            guard isRebindSettled(lane) else { return answer(.unknown) }
        }
        if let record, record.home == account.id, let home = Self.homeOwner(during: record.phase) {
            guard home == .own else { return answer(home == .parked ? parked : home) }
            // 홈 자격은 대여 레인 슬롯으로 돌아왔다. 홈 계정의 설정 디렉터리가 그 레인이 아닐 수 있다.
            return answer(.own, seat: Self.seat(record.laneConfigDir, laneConfigRoots: laneConfigRoots))
        }
        let ownBinding = link?.lane.flatMap { lane in poolBindings.first { $0.lane == lane.rawValue } }
        if ownBinding?.slug == account.id {
            guard link?.borrowLane == true, let record, record.home == nil else { return answer(.own, seat: ownSeat) }
            return answer(Self.owner(during: record.phase), seat: ownSeat)
        }
        let pooled = isPoolAccount(account.id)
        if pooled, let binding = bound.first {
            guard bound.count == 1, let root = laneConfigRoots[binding.lane]?.path else { return answer(.unknown) }
            if let record, record.home == nil, record.laneConfigDir == root {
                let during = Self.owner(during: record.phase)
                guard during == .own else { return answer(during) }
            }
            return answer(.boundLane(configDir: root, generation: binding.generation),
                          seat: UsageSlotPosition.Seat(configDir: root, lane: binding.lane))
        }
        if ownBinding != nil { return answer(parked) }
        var current = UsageSlotOwner.own
        if link?.borrowLane == true, let record { current = Self.owner(during: record.phase) }
        return answer(current, seat: ownSeat,
                      checksParking: pooled && bound.isEmpty && AccountSlug(account.id) != nil)
    }

    /// 판정의 자리만 낸다.
    func owner(of account: InventoryAccount, laneConfigRoots: [String: URL]) -> UsageSlotOwner {
        judgement(of: account, laneConfigRoots: laneConfigRoots).position.owner
    }

    private var poolBindings: [PoolFile.Binding] {
        guard case .file(let file) = pool else { return [] }
        return file.bindings
    }

    private func isPoolAccount(_ id: String) -> Bool {
        guard case .file(let file) = pool else { return false }
        return file.accounts.contains { $0.slug == id }
    }

    /// 이 계정의 자격이 오갔을 수 있는 레인.
    private func relatedLanes(of account: InventoryAccount, link: UsageLaneLink?,
                              bound: [PoolFile.Binding]) -> Set<LaneID> {
        var lanes = Set(bound.compactMap { LaneID(rawValue: $0.lane) })
        if let lane = link?.lane { lanes.insert(lane) }
        for (lane, read) in backups {
            guard case .valid(let backup) = read, backup.previousSlug.rawValue == account.id
                || backup.targetSlug.rawValue == account.id else { continue }
            lanes.insert(lane)
        }
        return lanes
    }

    private static func seat(_ configDir: String, laneConfigRoots: [String: URL]) -> UsageSlotPosition.Seat {
        let lane = laneConfigRoots.filter { $0.value.path == configDir }.keys.sorted().first ?? ""
        return UsageSlotPosition.Seat(configDir: configDir, lane: lane)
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
           !isRebindSettled(lane) {
            return .unknown
        }
        return .donorLane(configDir: record.laneConfigDir)
    }

    /// 그 레인의 재결속이 끝났는가. 풀 파일이나 재결속 백업을 읽지 못했거나 백업의 재결속이 끝나지 않았으면 거짓이다.
    private func isRebindSettled(_ lane: LaneID) -> Bool {
        if case .unreadable = pool { return false }
        switch backups[lane] ?? .absent {
        case .absent: return true
        case .unreadable: return false
        case .valid(let backup):
            return backup.isSettled(binding: poolBindings.first { $0.lane == lane.rawValue })
        }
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
    /// 풀 판독 상한. 풀은 계정 수십 개를 담아도 수 KiB 다.
    static let poolReadLimit = 256 * 1024

    let borrowRecord: any BorrowRecordStoring
    let layout: VaultLayout
    let laneConfigRoots: [String: URL]

    func records() -> UsageSlotRecords {
        let poolFile = layout.poolFile
        let pool: UsagePoolRead
        if !FileManager.default.fileExists(atPath: poolFile.path) {
            pool = .absent
        } else if case .contents(let data) = BoundedFileRead.read(poolFile, limit: Self.poolReadLimit),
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
        judgement(of: account).position.owner
    }

    func judgement(of account: InventoryAccount) -> UsageSlotJudgement {
        records().judgement(of: account, laneConfigRoots: laneConfigRoots)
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

    /// 발행이 읽는 위치. 레인에 걸린 계정이 다른 레인에 결속됐으면 자기 레인 디렉터리의 신원은 이 계정 것이 아니므로
    /// 파킹과 같게 답한다.
    func owner(of account: InventoryAccount) -> UsageSlotOwner {
        let owner = records.owner(of: account, laneConfigRoots: laneConfigRoots)
        guard case .boundLane = owner, isLinked(account) else { return owner }
        return .parked
    }

    private func isLinked(_ account: InventoryAccount) -> Bool {
        UsageLaneLink.link(configDir: account.configDir, borrowRecord: records.borrow,
                           laneConfigRoots: laneConfigRoots) != nil
    }

    /// 그 계정 행의 조직. 행의 사용률은 그 계정 것이므로 조직도 그 계정의 조직이어야 한다.
    ///
    /// 레인에 걸리지 않은 계정은 위치와 상관없이 자기 설정 디렉터리의 조직이다. 레인에 걸린 계정의 설정
    /// 디렉터리에는 지금 레인에 든 계정의 신원이 적히므로, 자기 자격이 그 레인에 들었을 때만 그 조직을 쓰고
    /// 파킹됐거나 다른 레인에 들었으면 금고 스냅숏의 조직, 위치를 정하지 못하면 nil 이다.
    func orgHash(of account: InventoryAccount, directoryOrg: OrgHash?) -> OrgHash? {
        guard isLinked(account) else { return directoryOrg }
        switch owner(of: account) {
        case .own, .donorLane: return directoryOrg
        case .parked, .boundLane: return vaultOrg(account.id)
        case .other, .unknown: return nil
        }
    }
}

/// 실패한 단계. 다음 시도 시각을 정한다 — 닫힌 사유 하나가 여러 원인을 덮는다.
enum UsageFailureCause: Sendable, Equatable {
    /// 자격을 읽지 못했다. `code` 는 명령이나 API 가 돌려준 숫자로, 로그에만 싣는다.
    case credentialRead(CredentialReadFailureKind, code: Int32? = nil)
    /// 로그인 판정이 접근 거부로 세운 판독 유예가 끝나지 않아 읽지 않았다.
    case readSuspended(CredentialReadSuspension)
    /// 받아 둔 갱신 응답을 되쓰려다 슬롯을 읽거나 쓸 수 없었다. 응답은 그대로 들고 있다.
    case pendingCredential(CredentialReadFailureKind, code: Int32? = nil)
    /// 대여·재결속 때문에 자격의 주인을 확인하지 못함.
    case ownershipUnconfirmed
    /// 갱신 잠금이 이미 쥐어져 있음.
    case lockAlreadyHeld
    /// 서버가 자격을 거부함. 사용량 요청의 401·403 과 토큰 갱신의 거부 응답이다.
    case credentialRejected
    /// 요청을 보내기 직전에 보니 기기가 쓰이지 않고 있어 보내지 않음. 계정의 상태를 바꾸지 않는다.
    case deviceInactive
    /// 그 밖의 실패.
    case other

    static func readFailed(_ failure: ReadFailure) -> UsageFailureCause {
        .credentialRead(CredentialReadFailureKind(failure), code: failure.code)
    }

    static func pendingReadFailed(_ failure: ReadFailure) -> UsageFailureCause {
        .pendingCredential(CredentialReadFailureKind(failure), code: failure.code)
    }

    /// 자격 때문에 끝난 시도의 실패 종류. 그 밖의 원인이면 `nil`.
    var credentialKind: CredentialReadFailureKind? {
        switch self {
        case .credentialRead(let kind, _), .pendingCredential(let kind, _): return kind
        case .readSuspended(let suspension): return suspension.kind
        case .ownershipUnconfirmed, .lockAlreadyHeld, .credentialRejected, .deviceInactive, .other: return nil
        }
    }

    var code: Int32? {
        switch self {
        case .credentialRead(_, let code), .pendingCredential(_, let code): return code
        case .readSuspended, .ownershipUnconfirmed, .lockAlreadyHeld, .credentialRejected, .deviceInactive, .other:
            return nil
        }
    }
}

/// 계정 시도 하나의 끝.
struct UsageAttemptReport: Sendable {
    enum Result: Sendable, Equatable {
        case success(OAuthUsageObservation)
        case failure(UsageCollectionReason, retryAfterSeconds: Int64?, cause: UsageFailureCause)
        /// 요청을 멈춘 계정의 자격만 보고 끝냈다. 성공도 실패도 아니며 다음에 볼 때만 정한다.
        case checked(nextAfterSeconds: Int64)
    }

    enum PendingChange: Sendable {
        case keep
        case clear
        case set(OAuthPendingRefresh)
    }

    let accountID: String
    let attemptedAtEpoch: Int64
    let result: Result
    let pending: PendingChange
    /// 이 시도가 마지막으로 쓴 자격의 지문.
    var credential: String?
    /// 요청을 멈춘 계정의 자격이 바뀌어 다시 요청했다.
    var resumed = false
}

/// 다음 시도까지의 간격(초). 성공은 범위 안의 무작위 값, 실패는 원인별 표를 따른다.
enum UsageCollectionSchedule {
    static let successRange: ClosedRange<Int64> = 600...1200
    /// 다음 시각이 이보다 오래 지난 계정은 바로 시도하지 않고 흩는다. 회차 간격 60초에 회차의 시간 상한 120초를 더한
    /// 값이라, 쉬지 않고 도는 동안의 밀림은 이 안에 든다.
    static let overdueSeconds: Int64 = 180
    /// 많이 밀린 계정의 다음 시도를 흩는 범위.
    static let spreadRange: ClosedRange<Int64> = 0...300
    /// 요청을 멈춘 계정의 자격을 다시 보는 간격.
    static let stoppedCheckSeconds: Int64 = 300
    /// 자격 거부가 이만큼 이어지면 요청을 멈춘다.
    static let rejectionLimit = 3
    /// 접근 거부. 로그인 판정의 읽기 억제와 같은 길이다.
    static let credentialDeniedSeconds = LoginJudgePolicy.deniedReadSuspension.components.seconds
    /// 곧 풀릴 수 있는 읽기 실패.
    static let credentialTransientSeconds: Int64 = 300
    /// 항목이 없거나 슬롯을 정하지 못했거나 모양을 알아보지 못함.
    static let credentialFailureSeconds: Int64 = 1800
    /// 되쓰지 못한 갱신 응답을 들고 있을 때. 키체인에는 이미 회전한 토큰이 남아 있어 종류와 상관없이 빨리 다시 한다.
    static let pendingCredentialSeconds: Int64 = 300
    static let ownershipSeconds: Int64 = 300
    static let lockHeldSeconds: Int64 = 300
    static let rateLimitDefaultSeconds: Int64 = 600
    static let rateLimitCapSeconds: Int64 = 3600
    static let backoffBaseSeconds: Int64 = 300
    static let backoffCapSeconds: Int64 = 1800

    /// `failures` 는 이번 실패를 센 연속 실패 수, `now` 는 간격을 더할 시각(초), `random` 은 범위 안의 값을 고르는
    /// 난수다.
    static func delay(_ result: UsageAttemptReport.Result, failures: Int, now: Int64,
                      random: (ClosedRange<Int64>) -> Int64) -> Int64 {
        switch result {
        case .success:
            return random(successRange)
        case .checked(let seconds):
            return seconds
        case .failure(_, _, .credentialRead(let kind, _)):
            return credentialDelay(kind)
        case .failure(_, _, .readSuspended(let suspension)):
            return suspendedDelay(suspension, now: now)
        case .failure(_, _, .pendingCredential):
            return pendingCredentialSeconds
        case .failure(_, _, .ownershipUnconfirmed):
            return ownershipSeconds
        case .failure(_, _, .lockAlreadyHeld):
            return lockHeldSeconds
        case .failure(.rateLimited, let retryAfter, .other):
            return min(max(retryAfter ?? rateLimitDefaultSeconds, 1), rateLimitCapSeconds)
        case .failure(_, _, .other), .failure(_, _, .credentialRejected), .failure(_, _, .deviceInactive):
            let doublings = min(max(failures - 1, 0), 3)
            return min(backoffBaseSeconds << Int64(doublings), backoffCapSeconds)
        }
    }

    /// 유예가 끝나는 시각까지. 초로 올림해 끝나기 전에 고르지 않는다.
    static func suspendedDelay(_ suspension: CredentialReadSuspension, now: Int64) -> Int64 {
        let end = Int64(suspension.until.timeIntervalSince1970.rounded(.up))
        return min(max(end - now, 1), credentialDeniedSeconds)
    }

    static func credentialDelay(_ kind: CredentialReadFailureKind) -> Int64 {
        switch kind {
        case .untrustedAccess, .interactionNotAllowed:
            return credentialDeniedSeconds
        case .timedOut, .keychainLocked, .commandFailed, .nativeFailure, .emptyResult:
            return credentialTransientSeconds
        case .entryMissing, .slotUnresolved, .unrecognized:
            return credentialFailureSeconds
        }
    }
}

/// 로그 줄. 고정 문구와 계정 id·사유·실패 종류·명령이나 API 가 돌려준 숫자·응답 상태 코드만 싣는다.
enum UsageCollectionLog {
    static let subsystem = "cc-lane.usage-collect"
    private static let logger = Logger(subsystem: subsystem, category: "collector")

    static func attempt(_ id: String) -> String { "attempt \(id)" }
    static func refreshed(_ id: String) -> String { "refresh ok \(id)" }
    static func failed(_ reason: UsageCollectionReason, _ id: String, cause: UsageFailureCause) -> String {
        var line = "failed \(reason.rawValue) \(id)"
        if let kind = cause.credentialKind { line += " kind=\(kind.rawValue)" }
        if let code = cause.code { line += " code=\(code)" }
        return line
    }
    /// 기기가 쓰이지 않아 요청하지 않고 끝낸 시도.
    static func paused(_ id: String) -> String { "paused \(id)" }
    /// 200 이 아닌 토큰 갱신 응답.
    static func refreshHTTP(_ status: Int, rejected: Bool, _ id: String) -> String {
        "refresh \(rejected ? "rejected" : "http") \(status) \(id)"
    }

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
    /// 되쓰기를 마친 자격이 든 설정 디렉터리에 자격 파일 신호를 한 번 보낸다. 그 디렉터리는 계정 자기 것이거나
    /// 자격이 든 레인의 것이다. 파킹 슬롯을 읽는 CLI 는 없으므로 파킹된 계정에는 부르지 않는다.
    let credentialsSignal: @Sendable (_ account: InventoryAccount, _ configDir: String) -> Void
    let log: @Sendable (String) -> Void
    let now: @Sendable () -> Date

    /// 회차가 정한 조건.
    struct Conditions: Sendable {
        /// 로그인 판정이 세운 판독 유예. 끝이 지금보다 미래면 판독하지 않는다.
        var readSuspension: CredentialReadSuspension?
        var refreshDisabled: Bool
        /// 새 갱신 요청을 시작해도 되는가. 에이전트 수명 마감까지 남은 시간이 회차 상한보다 짧으면 거짓이다.
        var requestAllowed: @Sendable () -> Bool
        /// 지금 기기 상태에서 네트워크 요청을 보내도 되는가. 토큰 갱신과 사용량 요청의 직전마다 부른다. 빠뜨린 호출이
        /// 요청을 보내지 않도록 기본값을 두지 않는다.
        var presenceAllowed: @Sendable () -> Bool
        /// 요청을 멈춘 계정이면 멈출 때 거부된 자격의 지문. 슬롯의 자격이 이것과 같으면 요청하지 않는다.
        var stoppedCredential: String?
        /// 앞선 갱신을 기다린 갱신을 이제 시작해도 되는가. 회차 상한을 넘겼으면 거짓이다.
        var turnAllowed: @Sendable () -> Bool = { true }
        /// 그 계정 자격의 위치 판정. 부를 때마다 대여·재결속 기록을 다시 읽는다.
        var owner: @Sendable () -> UsageSlotJudgement
    }

    func run(_ account: InventoryAccount, pending: OAuthPendingRefresh?, conditions: Conditions) async
        -> UsageAttemptReport {
        let attemptedAt = OAuthUsageClient.epochSeconds(now())
        log(UsageCollectionLog.attempt(account.id))
        var progress = Progress()
        let ended = await attempt(account, pending: pending, conditions: conditions, progress: &progress)
        let result = Self.keepingStop(ended, stopped: conditions.stoppedCredential != nil, attemptedAt: attemptedAt,
                                      progress: &progress)
        switch result {
        case .failure(_, _, .deviceInactive): log(UsageCollectionLog.paused(account.id))
        case .failure(let reason, _, let cause): log(UsageCollectionLog.failed(reason, account.id, cause: cause))
        case .success, .checked: break
        }
        return UsageAttemptReport(accountID: account.id, attemptedAtEpoch: attemptedAt, result: result,
                                  pending: progress.change, credential: progress.credential,
                                  resumed: progress.resumed)
    }

    /// 시도가 도는 동안 따라가는 값.
    private struct Progress {
        var change = UsageAttemptReport.PendingChange.keep
        /// 마지막으로 쓴 자격의 지문.
        var credential: String?
        /// 멈춘 계정의 자격이 바뀐 것을 보았다.
        var resumed = false
        /// 토큰 요청을 보내 응답을 받았다.
        var requested = false

        /// 자격을 쓰기 전에 멈춤의 지문과 견준다. 멈춘 자격 그대로여서 쓰지 말아야 하면 참이다. 이번 시도가 이미 요청을
        /// 보냈으면 견주지 않는다.
        mutating func isStopped(_ credential: String?, by stopped: String?) -> Bool {
            self.credential = credential
            guard let stopped, !requested else { return false }
            resumed = credential != stopped
            return !resumed
        }
    }

    /// 멈춘 계정이 재개하지 못하고 끝난 시도는 실패로 세지 않고 다음에 볼 때만 정한다. 자격이 바뀐 것을 보았어도 요청을
    /// 보내기 전에 주인을 잃었으면 그 자격이 이 계정 것인지 알 수 없으므로 재개하지 않은 것으로 본다. 자격을 읽지 못했으면
    /// 멈추지 않은 계정과 같은 간격을 기다린다. 항목이 없으면 다시 로그인하기를 기다리는 것이라 멈춤의 간격으로 본다.
    private static func keepingStop(_ result: UsageAttemptReport.Result, stopped: Bool, attemptedAt: Int64,
                                    progress: inout Progress) -> UsageAttemptReport.Result {
        guard stopped, case .failure(_, _, let cause) = result, cause != .deviceInactive else { return result }
        if cause == .ownershipUnconfirmed, !progress.requested { progress.resumed = false }
        guard !progress.resumed else { return result }
        switch cause {
        case .credentialRead(let kind, _) where kind != .entryMissing:
            return .checked(nextAfterSeconds: UsageCollectionSchedule.credentialDelay(kind))
        case .readSuspended(let suspension):
            return .checked(nextAfterSeconds: UsageCollectionSchedule.suspendedDelay(suspension, now: attemptedAt))
        default:
            return .checked(nextAfterSeconds: UsageCollectionSchedule.stoppedCheckSeconds)
        }
    }

    /// 위치 하나에서 할 일. 자격은 이 슬롯에서만 읽는다.
    private struct Place {
        let slot: KeychainSlot
        /// 갱신과 되쓰기가 쥐는 잠금. nil 이면 사용량만 받는다.
        let locks: OAuthRefreshLocks?
        /// 되쓴 뒤 신호를 보낼 설정 디렉터리.
        let signal: String?
        /// 슬롯에 항목이 없을 때의 사유. 파킹 슬롯은 기록이 자격이 거기 있다고 한 것이라 없는 자격이 아니라 읽지 못한
        /// 자격이다.
        var missing: UsageCollectionReason = .credentialMissing
    }

    /// 자격이 든 위치의 슬롯과 잠금. 위치를 정하지 못했으면 슬롯도 정하지 않는다.
    ///
    /// 레인 슬롯은 재결속·차용이 레인 디렉터리 잠금 없이 읽고 파킹하는 구간이 있어 볼트 잠금까지 쥔다. 대여
    /// 기록의 레인 슬롯에 든 기증자 자격은 되쓰기가 대여 장치 몫이라 사용량만 받는다.
    private func place(_ position: UsageSlotPosition, _ account: InventoryAccount) -> Place? {
        let holder = OAuthVaultHolder(accountID: account.id, lane: position.linkedLane)
        switch position.owner {
        case .own, .boundLane:
            let configDir = position.seat?.configDir ?? account.configDir
            guard let slot = BorrowAssembly.slot(configDir: configDir, account: keychainAccount) else { return nil }
            guard let seat = position.seat else {
                return Place(slot: slot, locks: .configDir(configDir), signal: configDir)
            }
            return Place(slot: slot,
                         locks: .vaultThenConfigDir(OAuthVaultHolder(accountID: account.id, lane: seat.lane), configDir),
                         signal: configDir)
        case .parked:
            guard let slug = AccountSlug(account.id) else { return nil }
            return Place(slot: VaultSlotNaming.accountSlot(slug: slug, account: keychainAccount),
                         locks: .vault(holder), signal: nil, missing: .credentialUnreadable)
        case .donorLane(let laneConfigDir):
            return BorrowAssembly.slot(configDir: laneConfigDir, account: keychainAccount)
                .map { Place(slot: $0, locks: nil, signal: nil) }
        case .other, .unknown:
            return nil
        }
    }

    private enum Located {
        case position(UsageSlotPosition)
        /// 파킹 슬롯을 읽지 못해 자격이 거기 있는지 모른다.
        case readFailed(ReadFailure)
    }

    /// 기록 판정에 파킹 슬롯 확인을 더한 위치. 어느 레인에도 결속되지 않은 풀 계정일 때만 키체인을 읽으며, 자격이
    /// 있는지만 보고 누구의 토큰인지는 추정하지 않는다.
    private func locate(_ judgement: UsageSlotJudgement, _ account: InventoryAccount) async -> Located {
        guard judgement.checksParking, let slug = AccountSlug(account.id) else { return .position(judgement.position) }
        switch await reader.read(VaultSlotNaming.accountSlot(slug: slug, account: keychainAccount)) {
        case .entryMissing:
            return .position(judgement.position)
        case .failed(let failure):
            return .readFailed(failure)
        case .blob(let blob):
            return .position(BorrowRecovery.isEmptyEnvelope(blob)
                ? judgement.position : judgement.position.moved(to: .parked))
        }
    }

    private func attempt(_ account: InventoryAccount, pending: OAuthPendingRefresh?, conditions: Conditions,
                         progress: inout Progress) async -> UsageAttemptReport.Result {
        let stoppedCheck = UsageAttemptReport.Result.checked(
            nextAfterSeconds: UsageCollectionSchedule.stoppedCheckSeconds)
        if let suspension = conditions.readSuspension, suspension.until > now() {
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .readSuspended(suspension))
        }
        // 자격의 위치를 확인하지 못하면 키체인을 읽지 않고 보류 응답도 되쓰지 않으며 사용량도 묻지 않는다 — 대여
        // 중인 슬롯의 살아 있는 토큰은 기증자의 것이라, 그 사용량을 이 계정의 성공 관측으로 기록하게 된다. 보류
        // 응답은 그대로 둔다.
        let judgement = conditions.owner()
        let position: UsageSlotPosition
        switch await locate(judgement, account) {
        case .position(let located):
            position = located
        case .readFailed(let failure):
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .readFailed(failure))
        }
        guard position.owner != .other, position.owner != .unknown else {
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .ownershipUnconfirmed)
        }
        guard let place = self.place(position, account) else {
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .credentialRead(.slotUnresolved))
        }
        let slot = place.slot
        let target = place.locks.map {
            OAuthRefreshTarget(slot: slot, locks: $0, position: position, judgement: judgement, missing: place.missing)
        }

        let bearer: LoginBearerToken
        // 갱신하지 않는 위치(비공유 차용의 기증자)에서는 보류 응답을 건드리지 않고 슬롯의 토큰으로 사용량만 받는다.
        if let pending, let target {
            guard !conditions.refreshDisabled else {
                return .failure(.tokenExpired, retryAfterSeconds: nil, cause: .other)
            }
            let outcome = await refresher.writePending(pending, to: target, owner: conditions.owner)
            switch settle(outcome, account: account, signal: place.signal, progress: &progress) {
            case .bearer(let token, let credential):
                guard !progress.isStopped(credential, by: conditions.stoppedCredential) else { return stoppedCheck }
                bearer = token
            case .failure(let result): return result
            }
        } else {
            switch await reader.read(slot) {
            case .entryMissing:
                return .failure(place.missing, retryAfterSeconds: nil, cause: .credentialRead(.entryMissing))
            case .failed(let failure):
                return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .readFailed(failure))
            case .blob(let blob):
                switch LoginCredentialProjection.project(blob) {
                case .dead:
                    return .failure(.tokenExpired, retryAfterSeconds: nil, cause: .other)
                case .unrecognized:
                    return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .credentialRead(.unrecognized))
                case .live(let live):
                    // 멈춘 자격 그대로면 만료됐어도 갱신하지 않으므로 갱신할지보다 먼저 견준다.
                    guard !progress.isStopped(LoginRefreshCredential.fingerprint(of: blob),
                                              by: conditions.stoppedCredential) else { return stoppedCheck }
                    if !OAuthTokenRefresher.needsRefresh(expiresAt: live.expiresAt, at: now()) {
                        bearer = live.bearer
                    } else {
                        guard let target, !conditions.refreshDisabled else {
                            return .failure(.tokenExpired, retryAfterSeconds: nil, cause: .other)
                        }
                        let outcome = await refresher.refresh(target, owner: conditions.owner,
                                                              requestAllowed: conditions.requestAllowed,
                                                              presenceAllowed: conditions.presenceAllowed,
                                                              turnAllowed: conditions.turnAllowed)
                        progress.requested = Self.receivedReply(outcome)
                        switch settle(outcome, account: account, signal: place.signal, progress: &progress) {
                        case .bearer(let token, let credential):
                            guard !progress.isStopped(credential, by: conditions.stoppedCredential) else {
                                return stoppedCheck
                            }
                            bearer = token
                        case .failure(let result): return result
                        }
                    }
                }
            }
        }

        // 시도를 시작할 때의 확인은 그 뒤에 시작된 대여나 재결속을 잡지 못한다. 대여는 레인 슬롯에 기증자 자격을
        // 넣기 전에 진행 중 단계의 기록을, 재결속은 자격을 옮기기 전에 백업을 먼저 쓰므로, 자격을 읽은 뒤에도 같은
        // 판정이면 읽은 자격은 이 계정 것이다. 다르면 사용량을 묻지 않는다. 파킹 슬롯의 내용은 다시 보지 않는다 —
        // 그 슬롯에는 그 계정의 자격만 들어간다. 보류 응답은 지금까지 정한 대로 둔다.
        guard conditions.owner() == judgement else {
            return .failure(.credentialUnreadable, retryAfterSeconds: nil, cause: .ownershipUnconfirmed)
        }
        guard conditions.presenceAllowed() else {
            return .failure(.networkError, retryAfterSeconds: nil, cause: .deviceInactive)
        }
        switch await client.fetch(bearer) {
        case .success(let observation):
            return .success(observation)
        case .failure(let reason, let retryAfter):
            return .failure(reason, retryAfterSeconds: retryAfter,
                            cause: reason == .unauthorized ? .credentialRejected : .other)
        }
    }

    /// 갱신이 토큰 요청을 보내 응답을 받고 끝났는가. 받은 응답을 되쓰지 못한 갱신은 그 응답을 보류로 돌려준다.
    private static func receivedReply(_ outcome: OAuthRefreshOutcome) -> Bool {
        switch outcome {
        case .refreshed, .httpFailed: return true
        case .alreadyFresh: return false
        case .failed(_, _, let pending): return pending != nil
        }
    }

    private enum Settled {
        case bearer(LoginBearerToken, credential: String?)
        case failure(UsageAttemptReport.Result)
    }

    private func settle(_ outcome: OAuthRefreshOutcome, account: InventoryAccount, signal: String?,
                        progress: inout Progress) -> Settled {
        switch outcome {
        case .refreshed(let token, let credential):
            progress.change = .clear
            log(UsageCollectionLog.refreshed(account.id))
            if let signal { credentialsSignal(account, signal) }
            return .bearer(token, credential: credential)
        case .alreadyFresh(let token, let credential):
            progress.change = .clear
            return .bearer(token, credential: credential)
        case .httpFailed(let status, let credential, let rejected):
            progress.change = .clear
            progress.credential = credential
            log(UsageCollectionLog.refreshHTTP(status, rejected: rejected, account.id))
            return .failure(.failure(.refreshFailed, retryAfterSeconds: nil,
                                     cause: rejected ? .credentialRejected : .other))
        case .failed(let reason, let cause, let pending):
            // 보류 블롭이 없는 실패는 들고 있던 보류도 버린다 — 되쓰기 직전 슬롯을 다른 쓰기 주체가 바꿨거나 옮겨 간
            // 슬롯에 다른 리프레시 토큰이 들어 그 블롭을 더는 쓰면 안 되는 경우다. 잠금을 쥐지 못했거나 주인을
            // 확인하지 못한 보류 되쓰기는 블롭을 그대로 돌려준다.
            progress.change = pending.map { .set($0) } ?? .clear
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

    /// keychain 저장소와 ACL 점검기는 로그인 판정기 입구가 만들어 넘긴다. 회차의 읽기는 `readingStore` 로, 갱신
    /// 잠금 안의 읽기와 쓰기는 `refreshStore` 로 한다 — 잠금의 보유 상한은 짧은 읽기 제한을 전제로 잡혀 있다.
    /// 전송·갱신기·사용량 클라이언트·자격의 주인 판독·갱신 중지 표지 확인·기기 상태 판정을 여기서 묶는다. 대여 기록은
    /// 사용량 디렉터리의 것을, 풀 파일과 재결속 백업은 엔진 vault 의 것을 판정마다 다시 읽는다. 레인·파킹 슬롯의
    /// 갱신은 같은 엔진 vault 의 볼트 잠금을 쥔다. 회차 상한과 만료를 재는 시계, 갱신기의 단조 시계와 마감은 기본값이
    /// 프로덕션의 것이고, `presence` 를 주지 않으면 이 기기의 상태를 읽는다.
    static func assemble(readingStore: any KeychainStore, refreshStore: any KeychainStore,
                         access: any LoginCredentialAccessChecking, keychainAccount: String,
                         usage: UsageEnvironment, engine: EngineEnv, credentialsSignal: LaneCredentialsSignal,
                         transport: any OAuthHTTPTransport = OAuthURLSessionTransport(),
                         now: @escaping @Sendable () -> Date = { Date() },
                         monotonic: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
                         deadlineArming: any LoginDeadlineArming = LoginDispatchDeadlineArming(),
                         presence: CollectionPresence? = nil,
                         lifetimeRemaining: @escaping @Sendable () -> Duration?) -> UsageCollection {
        let reader = LoginKeychainReader(store: readingStore, access: access)
        let refreshReader = LoginKeychainReader(store: refreshStore, access: access)
        let attempt = UsageCollectionAttempt(
            keychainAccount: keychainAccount, reader: reader,
            refresher: OAuthTokenRefresher(reader: refreshReader, store: refreshStore, access: access,
                                           transport: transport,
                                           lock: OAuthRefreshFileLock(vaultDirectory: engine.vaultRoot),
                                           now: now, monotonic: monotonic, deadlineArming: deadlineArming),
            client: OAuthUsageClient(transport: transport, now: now),
            credentialsSignal: { account, configDir in
                credentialsSignal.send(configDir: configDir, accountID: account.id)
            },
            log: UsageCollectionLog.system,
            now: now)
        let owners = UsageSlotOwnerReader(
            borrowRecord: BorrowRecordFile(url: usage.usageDirectory.appendingPathComponent("borrow.json")),
            layout: engine.vault, laneConfigRoots: engine.laneConfigRoots)
        let marker = usage.usageRefreshDisabledFile
        let presence = presence ?? CollectionPresence.production(inventory: usage.inventory)
        let configuration = UsageCollector.Configuration(
            stateFile: usage.usageCollectionFile, loginLedgerFile: LoginFeedLedger.file(in: usage.usageDirectory))
        return UsageCollection(
            collector: UsageCollector(
                configuration: configuration, attempt: attempt,
                refreshDisabled: { FileManager.default.fileExists(atPath: marker.path) },
                owner: { owners.judgement(of: $0) }, presence: { presence.allowsRequests() },
                readRetries: { ReadRetryRequest.live(directory: usage.usageDirectory, now: $0) },
                lifetimeRemaining: lifetimeRemaining),
            install: UsageCollectionInstall(record: usage.usageCollectionInstallFile, marker: marker, now: now))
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
    private let owner: @Sendable (InventoryAccount) -> UsageSlotJudgement
    /// 지금 기기 상태에서 네트워크 요청을 보내도 되는가.
    private let presence: @Sendable () -> Bool
    /// 주어진 시각에 살아 있는 다시 읽기 요청. 계정 id 마다 누른 시각(ms)이다.
    private let readRetries: @Sendable (Date) -> [String: Int64]
    /// 범위 안의 값을 고르는 난수.
    private let random: @Sendable (ClosedRange<Int64>) -> Int64
    /// 에이전트 수명 마감까지 남은 시간. 수명이 없으면 nil.
    private let lifetimeRemaining: @Sendable () -> Duration?
    private let now: @Sendable () -> Date
    private var pending: [String: OAuthPendingRefresh] = [:]
    /// 요청이 허용된 마지막 회차가 시간 상한에 닿아 넘긴 계정과 그 회차가 끝난 시각.
    private var handedOver: (ids: Set<String>, endedAtEpoch: Int64) = ([], 0)
    /// 흩은 계정의 다음 시도와 그때의 마지막 시도 시각. 실패 종류를 모르는 읽기 실패는 상태 파일에서 읽을 때 다음 시도가
    /// 앞당겨지므로, 파일의 값만 믿으면 그런 계정이 회차마다 다시 흩어져 시도되지 않는다.
    private var spreadAttempts: [String: (last: Int64, next: Int64)] = [:]
    /// 이미 시도로 답한 다시 읽기 요청의 누른 시각(ms). 시도 시각은 초까지만 남으므로, 누른 초에 바로 시도하면 시각만으로는
    /// 답한 요청인지 알 수 없다.
    private var answeredRetries: [String: Int64] = [:]

    init(configuration: Configuration, attempt: UsageCollectionAttempt, refreshDisabled: @escaping @Sendable () -> Bool,
         owner: @escaping @Sendable (InventoryAccount) -> UsageSlotJudgement, presence: @escaping @Sendable () -> Bool,
         readRetries: @escaping @Sendable (Date) -> [String: Int64] = { _ in [:] },
         lifetimeRemaining: @escaping @Sendable () -> Duration? = { nil },
         random: @escaping @Sendable (ClosedRange<Int64>) -> Int64 = { Int64.random(in: $0) }) {
        self.configuration = configuration
        self.attempt = attempt
        self.refreshDisabled = refreshDisabled
        self.owner = owner
        self.presence = presence
        self.readRetries = readRetries
        self.random = random
        self.lifetimeRemaining = lifetimeRemaining
        self.now = attempt.now
    }

    /// 보류 중인 블롭이 있는 계정 id.
    var pendingAccounts: [String] { pending.keys.sorted() }

    /// 회차 한 번. 표지 파일과 대여·재결속 기록은 회차마다 다시 읽는다. `refreshForcedOff` 면 표지가 없어도
    /// 갱신과 되쓰기를 하지 않는다 — 첫 설치에서 표지를 만들지 못한 회차다.
    ///
    /// 시작할 때 기기 상태가 요청을 막으면 보류 블롭이 있는 계정만 돌아 되쓰기까지 하고, 그사이 기기가 깨어나도 이
    /// 회차는 요청하지 않는다. 상태 항목은 다음 시도 시각까지 그대로 둔다.
    ///
    /// 아직 답하지 않은 다시 읽기 요청이 있는 계정은 다음 시도 시각과 상관없이 한 번 시도하고, 그 요청이 푸는 판독 유예는
    /// 무시한다.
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
        var due = accounts.filter { pending[$0.id] != nil }
        let retries = readRetries(started)
        let permitted = presence()
        if permitted {
            let requested = unansweredRetries(retries, in: state)
            let spread = spreadOverdue(in: &state, startedEpoch: startedEpoch, requested: requested)
            due += accounts.filter {
                pending[$0.id] == nil && !spread.contains($0.id)
                    && (requested.contains($0.id)
                        || (state.accounts[$0.id]?.nextAttemptAtEpoch ?? 0) <= startedEpoch)
            }
        }
        let presence = self.presence
        let presenceAllowed: @Sendable () -> Bool = { permitted && presence() }
        let ledger = LoginFeedLedger.load(from: configuration.loginLedgerFile, loadedAt: started).contents
        let disabled = refreshForcedOff || refreshDisabled()
        let owner = self.owner
        let lifetimeRemaining = self.lifetimeRemaining
        let requestAllowed: @Sendable () -> Bool = {
            guard let remaining = lifetimeRemaining() else { return true }
            return remaining >= roundLimit
        }

        let now = self.now
        // 갱신은 하나씩 도므로 뒤에 선 갱신은 앞선 보유의 합만큼 기다린다. 그 사이 회차 상한이 지났으면 요청을
        // 보내지 않고 다음 회차로 넘긴다 — 보낸 뒤에는 되쓰기까지 마쳐야 해서 회차가 상한을 더 넘긴다.
        let tasks = due.map { account in
            (account, pending[account.id], UsageCollectionAttempt.Conditions(
                readSuspension: Self.readSuspension(ledger, account, now: started, requestedAt: retries[account.id]),
                refreshDisabled: disabled,
                requestAllowed: requestAllowed, presenceAllowed: presenceAllowed,
                stoppedCredential: state.accounts[account.id].flatMap { $0.isStopped ? $0.stoppedCredential : nil },
                turnAllowed: { now() < deadline }, owner: { owner(account) }))
        }
        let attempt = self.attempt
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
            applyPending(report)
            guard permitted else { continue }
            apply(report, to: &state)
            // 기기 상태 때문에 요청하지 못한 시도는 답한 것이 아니다. 다음 회차가 다시 시도한다.
            if case .failure(_, _, .deviceInactive) = report.result { continue }
            if let requestedAt = retries[report.accountID] { answeredRetries[report.accountID] = requestedAt }
        }
        if permitted { handedOver = (Set(deferred), OAuthUsageClient.epochSeconds(now())) }
        var writeFailed = false
        do {
            try UsageCollectionStore.write(state, to: configuration.stateFile)
        } catch {
            writeFailed = true
        }
        return UsageCollectionRound(state: state, attempted: reports.map(\.accountID).sorted(), deferred: deferred,
                                    writeFailed: writeFailed)
    }

    /// 다음 시각이 많이 밀린 계정을 이번 회차에서 빼고 다음 시도를 몇 분에 걸쳐 흩는다. 기기가 잠들거나 잠긴 동안 밀린
    /// 요청이 돌아온 순간에 몰리지 않게 한다. 시도한 적 없는 계정, 요청 없이 자격만 보는 멈춘 계정, 보류 블롭이 있는
    /// 계정, 사람이 다시 읽으라고 요청한 계정은 그대로 둔다. 앞 회차가 시간 상한에 닿아 넘긴 계정도 이어서 도는 회차에서는
    /// 그대로 둔다. 돌려주는 값은 다음 시도를 다시 잡은 계정이고, 0초로 뽑혔어도 이번 회차에는 시도하지 않는다.
    private func spreadOverdue(in state: inout UsageCollectionState, startedEpoch: Int64,
                               requested: Set<String>) -> Set<String> {
        let continues = startedEpoch - handedOver.endedAtEpoch <= UsageCollectionSchedule.overdueSeconds
        spreadAttempts = spreadAttempts.filter { state.accounts[$0.key]?.lastAttemptAtEpoch == $0.value.last }
        for (id, attempt) in spreadAttempts { state.accounts[id]?.nextAttemptAtEpoch = attempt.next }
        var spread: Set<String> = []
        for (id, entry) in state.accounts {
            guard startedEpoch - entry.nextAttemptAtEpoch > UsageCollectionSchedule.overdueSeconds,
                  let last = entry.lastAttemptAtEpoch, !entry.isStopped, pending[id] == nil,
                  !requested.contains(id), !(continues && handedOver.ids.contains(id)) else { continue }
            let next = startedEpoch + random(UsageCollectionSchedule.spreadRange)
            state.accounts[id]?.nextAttemptAtEpoch = next
            spreadAttempts[id] = (last, next)
            spread.insert(id)
        }
        return spread
    }

    /// 아직 답하지 않은 다시 읽기 요청이 있는 계정. 마지막 시도와 같은 초이거나 그 뒤에 누른 요청만 남는다. 요청을 멈춘
    /// 계정은 다시 읽어도 달라질 것이 없으므로 뺀다.
    private func unansweredRetries(_ retries: [String: Int64], in state: UsageCollectionState) -> Set<String> {
        Set(retries.compactMap { id, requestedAt in
            guard let entry = state.accounts[id], !entry.isStopped, answeredRetries[id] != requestedAt else { return nil }
            guard let last = entry.lastAttemptAtEpoch else { return id }
            return OAuthUsageClient.epochSeconds(loginDate(milliseconds: requestedAt)) >= last ? id : nil
        })
    }

    private func applyPending(_ report: UsageAttemptReport) {
        switch report.pending {
        case .keep: break
        case .clear: pending[report.accountID] = nil
        case .set(let held): pending[report.accountID] = held
        }
    }

    private func apply(_ report: UsageAttemptReport, to state: inout UsageCollectionState) {
        guard var entry = state.accounts[report.accountID] else { return }
        if report.resumed {
            entry.stoppedAtEpoch = nil
            entry.stoppedCredential = nil
            entry.authRejections = 0
            entry.consecutiveFailures = 0
        }
        var stopped = false
        switch report.result {
        case .failure(_, _, .deviceInactive):
            // 요청하지 않은 시도라 재개도 하지 않은 것으로 두고 항목을 바꾸지 않는다.
            return
        case .checked:
            break
        case .success(let observation):
            entry.lastAttemptAtEpoch = report.attemptedAtEpoch
            entry.lastSuccess = UsageCollectionSuccess(observation)
            entry.lastReason = nil
            entry.lastFailureKind = nil
            entry.consecutiveFailures = 0
            entry.authRejections = 0
            entry.stoppedAtEpoch = nil
            entry.stoppedCredential = nil
        case .failure(let reason, _, let cause):
            entry.lastAttemptAtEpoch = report.attemptedAtEpoch
            entry.lastReason = reason
            entry.lastFailureKind = cause.credentialKind
            entry.consecutiveFailures += 1
            guard cause == .credentialRejected else { break }
            entry.authRejections += 1
            if entry.authRejections >= UsageCollectionSchedule.rejectionLimit, let credential = report.credential {
                entry.stoppedAtEpoch = report.attemptedAtEpoch
                entry.stoppedCredential = credential
                stopped = true
            }
        }
        entry.nextAttemptAtEpoch = report.attemptedAtEpoch + (stopped
            ? UsageCollectionSchedule.stoppedCheckSeconds
            : UsageCollectionSchedule.delay(report.result, failures: entry.consecutiveFailures,
                                            now: report.attemptedAtEpoch, random: random))
        state.accounts[report.accountID] = entry
    }

    /// 그 계정의 유효한 판독 유예. 원장 항목의 `config_dir` 이 인벤토리와 같을 때만 믿는다.
    private static func readSuspension(_ ledger: LoginFeedLedgerContents, _ account: InventoryAccount,
                                       now: Date, requestedAt: Int64?) -> CredentialReadSuspension? {
        guard let entry = ledger.entries[account.id], entry.configDir == account.configDir else { return nil }
        return entry.record.validSuspension(now: now, requestedAt: requestedAt)
    }
}
