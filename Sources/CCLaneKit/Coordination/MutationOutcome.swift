import Darwin
import Foundation

/// 변형 스텝이 실패한 원인. `String`을 쓰면 하류가 "출력만 못 읽었다"와
/// "mechanism 로직이 틀렸다"를 문자열 매칭 없이 구분할 수 없다.
package enum StepFailure: Sendable, Equatable {
    /// 자식 프로세스 계층에서 난 실패. 타입 있는 원인이 그대로 실린다.
    case childSpawn(ChildSpawnError)
    /// 그 밖의 실패. 자격증명 출력이 이 문자열로 새지 않도록 **레드액션을 거친 값만** 담는다.
    case other(String)
}

/// 변형 결과. 기대된 경합은 던지지 않는 결과값이고(.droppedPreconditionMismatch), 실패는 타입 있는 fault가 나른다.
///
/// **축약된 요청을 위한 별도 케이스는 없다.** 축약 술어가 `intent`·`precondition` 동일성이므로
/// 대상의 결과가 곧 이 요청이 원한 결과이고, 축약된 요청은 대상 변형의 종단 결과를 그대로 받는다.
/// 별도 케이스를 두면 "무엇이 일어났는지"를 알 수 없는 exit 0이 생기고, 재제출 판단을 소비자에게
/// 넘기게 되는데 소비자에게는 재제출이 필요한지 알 방법이 없다 — 이행 불가능한 의무는 계약이 아니다.
package enum MutationOutcome: Sendable, Equatable {
    case applied(LaneBinding)                                                                     // exit 0 — rebind·migrate 성공
    case refreshed(slug: String)                                                                  // exit 0 — refresh 성공(account-scoped, laneless)
    case droppedPreconditionMismatch(expected: MutationPrecondition, observed: LaneObservation)   // exit 0 — 기대된 경합
    case autoRolledBack(RollbackReport)                                                           // exit 2 — 변형 중 실패, 자동 롤백 성공
    case rolledBack(RollbackReport)                                                               // exit 2 — 사용자 의도 rollback 성공
    case fault(MutationFault)                                                                     // exit 1/3/4
    /// exit 0 — 차용 의도가 기록을 한 단계 옮겼거나, 할 일이 없어 그대로 두었다(`before == after`).
    case borrowTransitioned(BorrowTransition)
}

/// 서브프로세스 정수 exit code가 잃는 정밀도를 나르는 타입 있는 fault. CLI 프론트엔드가 프로세스 exit code로 매핑한다.
package enum MutationFault: Error, Sendable, Equatable {
    case rollbackRefusedLaneDrifted(LaneDriftReport)    // exit 3 — 스냅샷 보존, health 무변경
    case rollbackFailedStateUnknown(RollbackFailure)    // exit 4 — safe-idle + red, "손으로 고쳐라"
    case unreapableChildLockRetained(StuckHolderReport) // exit 4 — 락 의도적 보유, health: degraded
    case keychainLocked                                 // exit 1 — preflight 거부; 데몬은 상태 폴링으로 자동 재개
    case lockHeldByStuckHolder                          // exit 1 — 직전 변형 teardown 중 거부
    /// exit 1 — **다른 프로세스**가 레인 락을 쥐고 있어 예산이 소진됐다.
    ///
    /// payload가 옵셔널인 것은 값을 지어내지 않기 위해서다. 홀더 사이드카를 읽을 수 있으면 관측값이
    /// 실리고, 사이드카가 없거나 읽히지 않으면 `nil`로 **예산 소진 자체만** 보고한다. 사이드카 없이
    /// 필드를 채우려면 pid나 시각을 추정해야 하는데, 그 추정값은 실재하는 형태를 갖고 있어 하류에서
    /// 관측값과 구별되지 않는다.
    case lockHeldByOtherProcess(LaneLockContention?)
    /// exit 1 — 락 **프리미티브 자체**가 실패했다(경합이 아니다).
    ///
    /// 경합과 한 케이스로 뭉치면 "다른 프로세스가 쥐고 있다"와 "flock이 고장났다"가 같은 문장으로
    /// 보고되어, 조치가 전혀 다른 두 상황을 하류가 가를 수 없다. errno를 나르는 `LockError`를
    /// 그대로 싣는 이유가 그것이다.
    case laneLockUnavailable(LockError)
    case configCorrupt                                  // exit 1 — refuse-to-start(preflight)
    case store(StoreError)                              // exit 1 — preflight store 읽기/디코드 실패
    case refreshFailed(slug: String, cause: StepFailure)// exit 1 — refresh apply/verify 실패(account-scoped, lane 롤백 없음)
    /// exit 1 — 첫 키체인 쓰기 전의 차용 거부. 키체인은 손대지 않았다.
    case borrowRefused(BorrowRefusal)
    /// exit 1 — 차용 기록이 레인을 쥐고 있어 차용 외 변형을 거부했다. `nil` 은 기록이 손상이라 단계를
    /// 모른다는 뜻이다 — 단계를 지어내면 실재하는 단계와 구별되지 않는다.
    case laneHeldByBorrow(BorrowPhase?)
    /// exit 1 — 반환·진행의 한 단계가 실패했다. 기록은 그 단계에 남고 다음 진행이 이어 간다.
    case borrowStepFailed(BorrowStepFailure)
    /// exit 3 — 슬롯에 예상 밖의 것이 있어 아무것도 쓰지 않고 기록을 보존했다.
    case borrowSlotDisputed(BorrowDisputeReport)

    /// OUR 네임스페이스 안정 문자열.
    package var errorCode: String {
        switch self {
        case .rollbackRefusedLaneDrifted:  return "ROLLBACK_LANE_DRIFTED"
        case .rollbackFailedStateUnknown:  return "ROLLBACK_FAILED_STATE_UNKNOWN"
        case .unreapableChildLockRetained: return "UNREAPABLE_CHILD_LOCK_RETAINED"
        case .keychainLocked:              return "KEYCHAIN_LOCKED"
        case .lockHeldByStuckHolder:       return "LOCK_HELD_BY_STUCK_HOLDER"
        case .lockHeldByOtherProcess:      return "LOCK_HELD_BY_OTHER_PROCESS"
        case .laneLockUnavailable:         return "LANE_LOCK_UNAVAILABLE"
        case .configCorrupt:               return "CONFIG_CORRUPT"
        case .store(let error):            return error.code
        case .refreshFailed:               return "REFRESH_FAILED"
        case .borrowRefused:               return "BORROW_REFUSED"
        case .laneHeldByBorrow:            return "LANE_HELD_BY_BORROW"
        case .borrowStepFailed:            return "BORROW_STEP_FAILED"
        case .borrowSlotDisputed:          return "BORROW_SLOT_DISPUTED"
        }
    }
}

/// 프로세스 exit code 매핑의 단일 원천. CLI 프론트엔드에 상주하며 닫힌 집합 `{0,1,2,3,4}`를 쓴다.
///
/// - 0: 성공, 또는 기대된 경합으로 아무 일도 하지 않음
/// - 1: **거부 또는 복구 없는 실패.** 대부분은 변형을 시작하기 전의 preflight 거부이지만,
///   `.refreshFailed`와 `.borrowStepFailed`는 예외로 **apply 이후**에 나온다 — refresh는
///   account-scoped·laneless라 되돌릴 lane 스냅샷이 없어 롤백 경로 자체가 없고, 반환·진행의 실패는
///   되돌리는 대신 기록의 단계를 유지해 다음 진행이 이어 가기 때문이다. 따라서 exit 1을 "아무것도
///   바뀌지 않았다"로 읽어선 안 되고, "이 도구가 되돌릴 것이 없다"로 읽어야 한다
/// - 2: 변형이 실패했으나 롤백이 성공함
/// - 3: 상태를 보존하고 아무것도 쓰지 않은 거부(레인 드리프트, 슬롯 분쟁)
/// - 4: 롤백이 실패했거나 자식을 수확하지 못해 상태가 불명 — "손으로 고쳐라"
package enum ProcessExitCode {
    package static func code(for outcome: MutationOutcome) -> Int32 {
        switch outcome {
        case .applied, .refreshed, .droppedPreconditionMismatch, .borrowTransitioned: return 0
        case .autoRolledBack, .rolledBack:                       return 2
        case .fault(let fault):                                  return code(for: fault)
        }
    }

    package static func code(for fault: MutationFault) -> Int32 {
        switch fault {
        case .rollbackRefusedLaneDrifted, .borrowSlotDisputed:  return 3
        case .rollbackFailedStateUnknown, .unreapableChildLockRetained: return 4
        case .keychainLocked, .lockHeldByStuckHolder, .lockHeldByOtherProcess,
             .laneLockUnavailable, .configCorrupt, .store, .refreshFailed,
             .borrowRefused, .laneHeldByBorrow, .borrowStepFailed: return 1
        }
    }
}

package struct RollbackReport: Sendable, Equatable {
    package let lane: LaneID
    package let restoredGeneration: Int
    package let reason: RollbackTrigger
    /// 이 롤백을 촉발한 forward 실패의 원인. 사용자 의도 롤백에서는 `nil`이다.
    ///
    /// **기본값을 주지 않는다** — 주면 auto-rollback 조립부가 원인 전달을 빠뜨려도 컴파일 신호가
    /// 0이 되고, exit 2 경로에서 원인이 통째로 사라진다.
    package let cause: StepFailure?

    package init(lane: LaneID, restoredGeneration: Int, reason: RollbackTrigger, cause: StepFailure?) {
        self.lane = lane
        self.restoredGeneration = restoredGeneration
        self.reason = reason
        self.cause = cause
    }
}

package struct RollbackFailure: Sendable, Equatable {
    package let lane: LaneID
    package let stage: String
    package let cause: StepFailure

    package init(lane: LaneID, stage: String, cause: StepFailure) {
        self.lane = lane
        self.stage = stage
        self.cause = cause
    }
}

/// exit-3 payload — T1 동결, 온디스크 백업 메타는 T6.
package struct LaneDriftReport: Sendable, Equatable {
    package let lane: LaneID
    package let expectedPostAccountUuid: String
    package let liveAccountUuid: String
    package let expectedGenerationAfter: Int
    package let liveLaneGeneration: Int
    package init(lane: LaneID, expectedPostAccountUuid: String, liveAccountUuid: String,
                 expectedGenerationAfter: Int, liveLaneGeneration: Int) {
        self.lane = lane
        self.expectedPostAccountUuid = expectedPostAccountUuid
        self.liveAccountUuid = liveAccountUuid
        self.expectedGenerationAfter = expectedGenerationAfter
        self.liveLaneGeneration = liveLaneGeneration
    }
}

/// exit-4 포렌식 payload. 세 필드가 서로 다른 사실을 나르며 **하나도 지어내지 않는다.**
package struct StuckHolderReport: Sendable, Equatable {
    /// 유기된 변형이 건드리던 레인. laneless intent(`refresh`)에서는 `nil`이다 —
    /// 건드린 적 없는 레인을 채우면 exit 4의 유일한 용도("사람이 어디를 고치는가")가 거짓이 되고,
    /// 그 값이 **실재하는 유효 레인이라 탐지되지 않는다.**
    package let lane: LaneID?
    /// lane 부재 시 "어디"를 담당한다. lane-bearing intent에서는 대상 slug가 있으면 함께 싣는다.
    package let slug: String?
    /// 유기 시점에 in-flight였던 가장 오래된 자식. **sentinel `0`을 쓰지 않는다** —
    /// `kill(0, SIGTERM)`은 no-op이 아니라 **호출자의 프로세스 그룹 전체**를 죽인다. 옵셔널화가
    /// `if let` 없이 `pid_t`를 꺼내지 못하게 만들어 그 지점에서 한 번 멈추게 한다.
    ///
    /// `nil`은 "자식 없음"과 "스텝이 아직 시작하지 않아 관측 불가"를 둘 다 포함한다. 둘의 구분은
    /// 감사 이벤트 `stuck_holder_lock_retained`의 `step_started`가 담당한다 — 후자는 협력 풀 폭이
    /// 좁을 때만 나타나는 환경 아티팩트이므로 이 동결 payload의 세 번째 케이스로 만들지 않는다.
    package let childPid: pid_t?
    package let heldSince: Date

    package init(lane: LaneID?, slug: String?, childPid: pid_t?, heldSince: Date) {
        self.lane = lane
        self.slug = slug
        self.childPid = childPid
        self.heldSince = heldSince
    }
}

package enum RollbackTrigger: Sendable, Equatable {
    case verifyFailed
    case applyThrew
    case userRequested   // 사용자 .rollback intent
}
