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
        case .none, .borrowed:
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

    // MARK: - 정착 확인

    enum BorrowedSettleVerdict: Equatable {
        case steady
        case dispute(BorrowSlotRole)
    }

    /// `borrowed/settle` 기한 뒤. cc 가 홈 grant 로 돌아가 있으면 누군가 레인을 되돌린 것이다.
    static func borrowedSettle(c: Data, p: Data) -> BorrowedSettleVerdict {
        sameOrMatch(c, p) ? .dispute(.lane) : .steady
    }

    enum ReturningSettleVerdict: Equatable {
        case publish
        /// 되쓰기부터 다시. 새 되돌이 횟수를 싣는다.
        case writeback(attempt: Int64)
        case dispute(BorrowSlotRole)
    }

    /// `returning/settle` 기한 뒤. cc 가 홈이면 발행으로, 기증자 grant 로 돌아가 있으면 되쓰기부터 다시,
    /// 둘 다 아니면 분쟁이다. 되돌이가 한도에 이르면 기록을 둔 채 분쟁이다.
    static func returningSettle(c: Data, p: Data, s: Data, attempt: Int64) -> ReturningSettleVerdict {
        if sameOrMatch(c, p) { return .publish }
        guard sameOrMatch(c, s) else { return .dispute(.lane) }
        let next = attempt + 1
        return next >= attemptLimit ? .dispute(.lane) : .writeback(attempt: next)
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
        case .intent:
            return .refuse(.recordBusy)
        case .borrowed:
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
