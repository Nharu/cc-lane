import Foundation

/// 차용 복구의 순수 판정. 새로 읽은 값만 받고 아무것도 읽거나 쓰지 않는다.
///
/// 같은 행이 같은 변형 안의 자동 롤백과 크래시 뒤 진행 양쪽에 쓰인다 — 판정을 실행부와 떼어 두면
/// 두 경로가 서로 다른 표를 갖게 되는 자리가 없다. 실행은 차용 메커니즘이 한다.
enum BorrowRecovery {
    /// 창 단계의 기록을 쓴 뒤 슬롯을 읽기 전까지 기다리는 초. 앞선 프로세스가 죽으며 남긴 고아 자식이
    /// 스스로 끝나기를 기다리는 경험적 여유이며, 부모가 살아 있을 때의 spawn 상한 2.2초와 여유 1초보다
    /// 크다.
    static let quietSeconds: Int64 = 5
    /// 정착 기한. 차용·반환 뒤 이만큼 지나서야 슬롯이 자리 잡았는지 다시 본다.
    static let settleSeconds: Int64 = 60
    /// 반환 되돌이 한도. 여기에 이르면 기록을 둔 채 분쟁으로 멈춘다.
    static let attemptLimit: Int64 = 3
    /// 나가는(홈) 토큰에 남아 있어야 하는 만료까지의 초.
    static let outgoingMarginSeconds: Int64 = 600

    // MARK: - 정숙

    /// 크래시가 자식을 남겼을 수 있는 단계. `intent/admit` 은 키체인을 건드리지 않으므로 들지 않는다.
    static func isWindowPhase(_ phase: BorrowPhase) -> Bool {
        switch phase {
        case .intent(let stage):
            switch stage {
            case .admit: return false
            case .park, .inject, .empty: return true
            }
        case .returning(let stage):
            switch stage {
            case .writeback, .reinject: return true
            case .settle, .publish: return false
            }
        case .borrowed(let stage):
            switch stage {
            case .convert: return true
            case .settle, .steady, .shared: return false
            }
        case .none:
            return false
        }
    }

    /// 창 단계이고 기록을 쓴 지 정숙 초가 지나지 않았으면 슬롯을 읽지 않고 기다린다.
    static func mustWait(_ record: BorrowRecord, now: Int64) -> Bool {
        isWindowPhase(record.phase) && now < record.writtenAtEpoch + quietSeconds
    }

    /// 정착 기한이 지났는지. 기한이 없는 정착 기록은 지난 것으로 본다 — 기다릴 근거가 없다.
    static func settleDue(_ record: BorrowRecord, now: Int64) -> Bool {
        guard let notBefore = record.notBeforeEpoch else { return true }
        return now >= notBefore
    }

    // MARK: - 블롭 비교

    /// 두 블롭의 `claudeAiOauth` 값이 CanonJSON 바이트로 같은지. 어느 쪽이든 값이 없으면 같지 않다.
    static func sameOAuth(_ a: Data, _ b: Data) -> Bool {
        guard let left = oauthBytes(a), let right = oauthBytes(b) else { return false }
        return left == right
    }

    /// `≡` 또는 같은 grant.
    static func sameOrMatch(_ a: Data, _ b: Data) -> Bool {
        sameOAuth(a, b) || GrantMatch.matches(blob: a, blob: b)
    }

    /// 빈 봉투 — `claudeAiOauth` 키가 없는 객체.
    static func isEmptyEnvelope(_ blob: Data) -> Bool {
        guard case .object(let object)? = try? CanonJSON.parse(blob) else { return false }
        switch object.get(KeychainRebindMechanism.oauthKey) {
        case .absent: return true
        case .present: return false
        }
    }

    private static func oauthBytes(_ blob: Data) -> Data? {
        guard case .object(let object)? = try? CanonJSON.parse(blob),
              case .present(let value) = object.get(KeychainRebindMechanism.oauthKey)
        else { return nil }
        return CanonJSON.encodeToData(value, .compact)
    }

    // MARK: - 중단 표

    /// 중단 판정의 재료. 모두 이번 판정을 위해 새로 읽은 값이다.
    struct AbortReading {
        let stage: BorrowPhase.Intent
        /// 레인 cc 슬롯.
        let c: Data
        /// 기증자 슬롯.
        let s: Data
        /// 홈 파킹 슬롯.
        let p: Data
        /// `c` 를 읽기 전에 읽은 레인 문서의 계정 uuid. `intent/empty` 에서만 읽는다.
        let laneDoc1Uuid: String?
        /// `s` 를 읽은 뒤에 읽은 레인 문서의 계정 uuid.
        let laneDoc2Uuid: String?
        /// 볼트 기증자 사본의 계정 uuid. `intent/empty` 이고 `s` 가 빈 봉투일 때만 읽는다.
        let donorSnapshotUuid: String?
    }

    enum AbortRow: Equatable {
        /// 쓰기 없이 기록만 `none` 으로.
        case revertToNone
        /// 홈 사본을 cc 에 다시 넣고 홈 문서·바인딩으로 되돌린 뒤 `returning/settle`.
        case reinjectHome
        /// cc 의 사본을 기증자 슬롯에 되쓴 뒤 홈을 다시 넣는다.
        case writeBackThenReinject
        /// 쓰기 없이 단계를 유지한다.
        case dispute(BorrowSlotRole)
    }

    /// 기증자 문서가 아직 레인에 있다 — 세 uuid 가 모두 같고 비어 있지 않다.
    static func donorHeld(_ reading: AbortReading) -> Bool {
        guard let first = reading.laneDoc1Uuid, let second = reading.laneDoc2Uuid,
              let snapshot = reading.donorSnapshotUuid
        else { return false }
        return !first.isEmpty && first == second && second == snapshot
    }

    /// `intent/admit`·`park` 는 판독 없이 정해지므로 이 함수가 아니라 ``abortNeedsReads(_:)`` 가 거른다.
    static func abortRow(_ reading: AbortReading) -> AbortRow {
        switch reading.stage {
        case .admit, .park:
            return .revertToNone
        case .inject, .empty:
            break
        }
        if reading.stage == .inject, sameOrMatch(reading.c, reading.p) { return .revertToNone }
        if !isEmptyEnvelope(reading.s), sameOrMatch(reading.c, reading.s) { return .reinjectHome }
        if reading.stage == .empty, isEmptyEnvelope(reading.s), !isEmptyEnvelope(reading.c),
           !sameOrMatch(reading.c, reading.p), donorHeld(reading) {
            return .writeBackThenReinject
        }
        return .dispute(.lane)
    }

    /// 슬롯을 읽어야 판정할 수 있는 단계인지.
    static func abortNeedsReads(_ stage: BorrowPhase.Intent) -> Bool {
        switch stage {
        case .admit, .park: return false
        case .inject, .empty: return true
        }
    }

    // MARK: - 계보 판정

    /// 계보 판정의 재료. 모두 이번 판정을 위해 새로 읽은 값이다.
    struct LaneReading: Sendable {
        /// 레인 cc 슬롯.
        let c: Data
        /// 홈 파킹 슬롯.
        let p: Data
        /// 기증자 슬롯.
        let s: Data
        /// `c` 를 읽기 전과 마지막 슬롯을 읽은 뒤의 레인 문서 계정 uuid. 읽지 못하면 "".
        let laneUuidBefore: String
        let laneUuidAfter: String
        /// 볼트의 홈·기증자 문서 사본 계정 uuid. 읽지 못하면 "".
        let homeUuid: String
        let donorUuid: String
        /// 자리마다 정한 기준 시각(epoch 초). 기증자 정숙의 기준이다.
        let anchorEpoch: Int64
    }

    /// 홈으로 인정한 근거.
    enum HomeProof: Equatable, Sendable {
        /// 홈 사본과 같은 grant.
        case grant
        /// 회전된 홈 — 계보 조건을 모두 통과했다.
        case rotation
    }

    /// 홈 문서 뒤의 grant 를 홈으로 인정하지 못한 이유.
    enum RotationGap: Equatable, Sendable {
        /// 두 문서 읽기 사이에 레인 문서의 계정이 바뀌었다.
        case documentMoved
        /// 홈과 기증자가 같은 계정이다.
        case aliasedAccounts
        /// cc 가 살아 있지 않다.
        case laneNotLive
        /// 홈 사본이 살아 있지 않다.
        case parkedNotLive
        /// cc 가 홈 사본보다 늦게 만료되지 않는다.
        case notNewer
        /// 기증자 슬롯이 살아 있지 않거나 기준 시각 뒤 여유 안에 만료된다.
        case donorNotQuiet
    }

    enum Lineage: Equatable, Sendable {
        case home(HomeProof)
        case donor
        /// 레인 문서가 홈 계정이 아니다.
        case notHome
        case homeUnproven(RotationGap)
    }

    /// cc 의 grant 가 어느 계정의 계보인지. 처음 맞는 단계가 이긴다 — 기존 grant 일치 두 갈래가 먼저 돌고,
    /// 둘 다 아닐 때만 계보 조건을 본다. 만료 시각은 가린 투영으로만 읽는다.
    /// 기증자 정숙 단계는 기준 시각 전에 레인 CLI 가 기증자 grant 의 만기 갱신을 시작했을 수 없음을 묻는다.
    static func lineage(_ r: LaneReading) -> Lineage {
        if sameOrMatch(r.c, r.p) { return .home(.grant) }
        if !isEmptyEnvelope(r.s), sameOrMatch(r.c, r.s) { return .donor }
        if r.laneUuidBefore != r.laneUuidAfter { return .homeUnproven(.documentMoved) }
        if r.laneUuidAfter.isEmpty || r.laneUuidAfter != r.homeUuid { return .notHome }
        if r.homeUuid == r.donorUuid { return .homeUnproven(.aliasedAccounts) }
        guard let lane = liveExpiry(r.c) else { return .homeUnproven(.laneNotLive) }
        guard let parked = liveExpiry(r.p) else { return .homeUnproven(.parkedNotLive) }
        if lane <= parked { return .homeUnproven(.notNewer) }
        guard let donor = liveExpiry(r.s), donor > (r.anchorEpoch + outgoingMarginSeconds) * 1000 else {
            return .homeUnproven(.donorNotQuiet)
        }
        return .home(.rotation)
    }

    /// 되쓰기의 기증자 증명. (가) 레인 문서가 두 번 읽어 모두 기증자이고 cc 가 홈 사본과 같은 grant 가
    /// 아니거나, (나) 레인 문서가 홈이고 기증자 슬롯이 빈 봉투가 아니며 cc 가 그것과 같은 grant 일 때만
    /// 참이다. 두 갈래 모두 홈과 기증자 uuid 가 비어 있지 않고 서로 달라야 한다. 기준 시각은 쓰지 않는다.
    static func writeBackAllowed(_ r: LaneReading) -> Bool {
        guard !r.homeUuid.isEmpty, !r.donorUuid.isEmpty, r.homeUuid != r.donorUuid else { return false }
        if r.laneUuidBefore == r.donorUuid, r.laneUuidAfter == r.donorUuid, !sameOrMatch(r.c, r.p) {
            return true
        }
        return r.laneUuidAfter == r.homeUuid && !isEmptyEnvelope(r.s) && sameOrMatch(r.c, r.s)
    }

    private static func liveExpiry(_ blob: Data) -> Int64? {
        guard case .live(let credential) = LoginCredentialProjection.project(blob) else { return nil }
        return credential.expiresAt
    }

    // MARK: - 공유

    /// 공유 차용을 시작해도 되는가 — 기증자 슬롯에 살아 있는 grant 가 있고 만료까지 공유 시작 여유가 남았다.
    static func shareStartAllowed(donor s: Data, now: Int64) -> Bool {
        guard let expiry = liveExpiry(s) else { return false }
        return expiry >= (now + BorrowPolicyConfig.shareStartMarginSeconds) * 1000
    }

    /// 공유를 반환으로 끝낼 때인가 — cc 사본이 살아 있지 않거나 만료까지 공유 종료 여유가 남지 않았다.
    static func shareEnding(lane c: Data, now: Int64) -> Bool {
        guard let expiry = liveExpiry(c) else { return true }
        return expiry < (now + BorrowPolicyConfig.shareEndMarginSeconds) * 1000
    }

    /// 공유 중 두 사본을 맞추는 쓰기의 방향. 더 새것은 두 사본이 모두 살아 있고, 레인 문서가 두 번 읽어
    /// 모두 기증자 계정이며, `expiresAt` 이 엄격히 늦은 쪽이다. 같거나 판정할 수 없으면 쓰지 않는다(`nil`).
    static func shareSync(lane c: Data, donor s: Data, laneUuidBefore: String, laneUuidAfter: String,
                          donorUuid: String) -> BorrowShareSync? {
        guard laneIsDonor(laneUuidBefore, laneUuidAfter, donorUuid: donorUuid),
              let lane = liveExpiry(c), let donor = liveExpiry(s)
        else { return nil }
        if lane > donor { return .laneToDonor }
        if donor > lane { return .donorToLane }
        return nil
    }

    /// 레인 문서가 두 번 읽어 모두 기증자 계정인가. 어느 읽기든 실패해 ""이거나 기증자 uuid 를 읽지 못했으면
    /// 거짓이다.
    private static func laneIsDonor(_ before: String, _ after: String, donorUuid: String) -> Bool {
        !donorUuid.isEmpty && before == donorUuid && after == donorUuid
    }

    /// 전환이 비우기 전에 기증자 사본을 cc 에 넣어야 하는가 — 레인 문서가 두 번 읽어 모두 기증자이고 기증자
    /// 사본이 살아 있으며, cc 사본이 살아 있지 않거나 기증자 사본이 엄격히 늦게 만료된다. 넣은 뒤에는 cc 가
    /// 기증자 grant 를 쥐므로 ``shareConvertProven(lane:donor:laneUuidBefore:laneUuidAfter:donorUuid:)`` 가 선다.
    static func shareConvertInject(lane c: Data, donor s: Data, laneUuidBefore: String, laneUuidAfter: String,
                                   donorUuid: String) -> Bool {
        guard laneIsDonor(laneUuidBefore, laneUuidAfter, donorUuid: donorUuid), let donor = liveExpiry(s) else {
            return false
        }
        guard let lane = liveExpiry(c) else { return true }
        return donor > lane
    }

    /// 전환이 기증자 슬롯을 비워도 되는가 — cc 가 그 계정의 살아 있는 grant 를 쥐었다는 양성 증명이다. 레인
    /// 문서가 두 번 읽어 모두 기증자이고, cc 사본이 살아 있으며, 기증자 사본과 같은 grant 이거나 기증자 사본이
    /// 살아 있지 않거나 cc 사본이 늦지 않게 만료돼야 한다. 읽기 실패·다른 계정의 레인 문서·살아 있지 않은 cc 는
    /// 모두 증명이 아니다.
    static func shareConvertProven(lane c: Data, donor s: Data, laneUuidBefore: String, laneUuidAfter: String,
                                   donorUuid: String) -> Bool {
        guard laneIsDonor(laneUuidBefore, laneUuidAfter, donorUuid: donorUuid), let lane = liveExpiry(c) else {
            return false
        }
        if sameOAuth(c, s) { return true }
        guard let donor = liveExpiry(s) else { return true }
        return lane >= donor
    }

    /// 공유 반환의 되쓰기를 해도 되는가 — 기증자 슬롯이 빈 봉투이거나, cc 사본이 살아 있고 기증자 사본보다
    /// 엄격히 늦게 만료된다. 살아 있지 않은 기증자 사본(죽은 triple·알아볼 수 없는 blob)은 cc 사본이 살아 있고
    /// 레인 문서가 두 번 읽어 모두 기증자일 때 빈 봉투처럼 덮는다 — 그 계정에 남은 살아 있는 grant 가 cc 사본뿐이다.
    /// 그 밖에는 기증자 슬롯이 도는 단계의 더 새 grant 를 들고 있을 수 있어 쓰지 않는다.
    static func shareWriteBackAllowed(lane c: Data, donor s: Data, laneUuidBefore: String, laneUuidAfter: String,
                                      donorUuid: String) -> Bool {
        if isEmptyEnvelope(s) { return true }
        guard let lane = liveExpiry(c) else { return false }
        guard let donor = liveExpiry(s) else {
            return laneIsDonor(laneUuidBefore, laneUuidAfter, donorUuid: donorUuid)
        }
        return lane > donor
    }

    // MARK: - 정착 확인

    enum BorrowedSettleVerdict: Equatable {
        case steady
        case dispute(BorrowSlotRole)
    }

    /// `borrowed/settle` 기한 뒤. cc 가 홈 계보로 돌아가 있거나 홈 문서 뒤에서 계보가 확정되지 않으면 누군가
    /// 레인을 되돌린 것이다. 홈과 기증자가 같은 계정이면 문서가 계보를 말하지 못하므로 같은 grant 만 본다.
    static func borrowedSettle(_ r: LaneReading) -> BorrowedSettleVerdict {
        switch lineage(r) {
        case .home, .homeUnproven(.documentMoved), .homeUnproven(.laneNotLive), .homeUnproven(.parkedNotLive),
             .homeUnproven(.notNewer), .homeUnproven(.donorNotQuiet):
            return .dispute(.lane)
        case .donor, .notHome, .homeUnproven(.aliasedAccounts):
            return .steady
        }
    }

    enum ReturningSettleVerdict: Equatable {
        case publish
        /// 되쓰기부터 다시. 새 되돌이 횟수를 싣는다.
        case writeback(attempt: Int64)
        case dispute(BorrowSlotRole)
    }

    /// `returning/settle` 기한 뒤. cc 가 홈 계보면 발행으로, 기증자 grant 로 돌아가 있으면 되쓰기부터 다시,
    /// 그 밖은 분쟁이다. 되돌이가 한도에 이르면 기록을 둔 채 분쟁이다.
    static func returningSettle(_ r: LaneReading, attempt: Int64) -> ReturningSettleVerdict {
        switch lineage(r) {
        case .home:
            return .publish
        case .donor:
            let next = attempt + 1
            return next >= attemptLimit ? .dispute(.lane) : .writeback(attempt: next)
        case .notHome, .homeUnproven:
            return .dispute(.lane)
        }
    }

    // MARK: - 정체

    /// 진행 단계의 기록이 기록 시각(정착 기한이 있으면 그 뒤) 뒤 600초 넘게 바뀌지 않았는지. 발행 대기는
    /// 따로 다뤄지므로 들지 않는다.
    static let stallSeconds: Int64 = 600

    static func stalled(_ record: BorrowRecord, now: Int64) -> Bool {
        switch record.phase {
        case .intent, .borrowed(.settle), .borrowed(.convert), .returning(.writeback), .returning(.reinject),
             .returning(.settle):
            break
        case .none, .borrowed(.steady), .borrowed(.shared), .returning(.publish):
            return false
        }
        return now - stallBase(record) > stallSeconds
    }

    /// 정체 나이를 재는 기준 시각.
    static func stallBase(_ record: BorrowRecord) -> Int64 {
        max(record.writtenAtEpoch, record.notBeforeEpoch ?? record.writtenAtEpoch)
    }

    // MARK: - 의도별 갈래

    /// 진행·반환 한 번이 할 일.
    enum Step: Equatable {
        /// 할 일이 없다. `before == after`.
        case idle(BorrowPhase)
        case refuse(BorrowRefusal)
        /// 기록이 없거나 `none` — 쌍 판정으로 고아 차용 바인딩을 찾는다.
        case pairing
        case abort(BorrowRecord, BorrowPhase.Intent)
        case settleBorrowed(BorrowRecord)
        case settleReturning(BorrowRecord)
        case publish(BorrowRecord)
        /// 공유 차용 중 — 메커니즘의 공유 점검(전환·동기화·종료 여유)이 할 일이다.
        case share(BorrowRecord)
        /// 크래시나 실패가 `borrowed/convert` 에 남긴 전환을 기증자 슬롯 상태로 바로잡는다.
        case resolveConvert(BorrowRecord)
        /// 차용 중인 기록에서 반환을 처음부터.
        case startReturn(BorrowRecord)
        /// 반환을 그 단계부터 이어 간다.
        case continueReturn(BorrowRecord, BorrowPhase.Returning)
    }

    /// `.reconcileBorrow` 한 번 — 한 행만 진행한다.
    static func reconcileStep(_ read: BorrowRecordRead, now: Int64) -> Step {
        let record: BorrowRecord
        switch read {
        case .corrupt: return .refuse(.recordCorrupt)
        case .absent: return .pairing
        case .valid(let held): record = held
        }
        if mustWait(record, now: now) { return .idle(record.phase) }
        switch record.phase {
        case .none:
            return .pairing
        case .intent(let stage):
            return .abort(record, stage)
        case .borrowed(let stage):
            switch stage {
            case .settle: return settleDue(record, now: now) ? .settleBorrowed(record) : .idle(record.phase)
            case .steady: return .idle(record.phase)
            case .shared: return .share(record)
            case .convert: return .resolveConvert(record)
            }
        case .returning(let stage):
            switch stage {
            case .writeback, .reinject: return .continueReturn(record, stage)
            case .settle: return settleDue(record, now: now) ? .settleReturning(record) : .idle(record.phase)
            case .publish: return .publish(record)
            }
        }
    }

    /// `.unborrow` 한 번. 중단 복구와 정착·발행은 진행 의도의 몫이라 여기서 하지 않는다.
    static func unborrowStep(_ read: BorrowRecordRead, now: Int64) -> Step {
        let record: BorrowRecord
        switch read {
        case .corrupt: return .refuse(.recordCorrupt)
        case .absent: return .idle(.none)
        case .valid(let held): record = held
        }
        switch record.phase {
        case .none:
            return .idle(.none)
        case .intent, .borrowed(.convert):
            return .refuse(.recordBusy)
        case .borrowed(.settle), .borrowed(.steady), .borrowed(.shared):
            return .startReturn(record)
        case .returning(let stage):
            switch stage {
            case .writeback, .reinject:
                return mustWait(record, now: now) ? .idle(record.phase) : .continueReturn(record, stage)
            case .settle, .publish:
                return .idle(record.phase)
            }
        }
    }
}
