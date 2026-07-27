import Darwin
import Foundation

/// 변형 결과. 기대된 경합은 던지지 않는 결과값이고(.droppedPreconditionMismatch), 실패는 타입 있는 fault가 나른다.
public enum MutationOutcome: Sendable, Equatable {
    case applied(LaneBinding)                                                                     // exit 0 — rebind 성공
    case refreshed(slug: String)                                                                  // exit 0 — refresh 성공(account-scoped, laneless)
    case droppedPreconditionMismatch(expected: MutationPrecondition, observed: LaneObservation)   // exit 0 — 기대된 경합
    case debounced(coalescedInto: UUID)                                                           // exit 0
    case autoRolledBack(RollbackReport)                                                           // exit 2 — 변형 중 실패, 자동 롤백 성공
    case rolledBack(RollbackReport)                                                               // exit 2 — 사용자 의도 rollback 성공
    case fault(MutationFault)                                                                     // exit 1/3/4
}

/// 서브프로세스 정수 exit code가 잃는 정밀도를 나르는 타입 있는 fault. CLI 프론트엔드가 프로세스 exit code로 매핑한다.
public enum MutationFault: Error, Sendable, Equatable {
    case rollbackRefusedLaneDrifted(LaneDriftReport)    // exit 3 — 스냅샷 보존, health 무변경
    case rollbackFailedStateUnknown(RollbackFailure)    // exit 4 — safe-idle + red, "손으로 고쳐라"
    case unreapableChildLockRetained(StuckHolderReport) // exit 4 — 락 의도적 보유, health: degraded
    case keychainLocked                                 // exit 1 — preflight 거부; 데몬은 상태 폴링으로 자동 재개
    case lockHeldByStuckHolder                          // exit 1 — 직전 변형 teardown 중 거부
    case configCorrupt                                  // exit 1 — refuse-to-start(preflight)
    case store(StoreError)                              // exit 1 — preflight store 읽기/디코드 실패
    case refreshFailed(slug: String, underlying: String)// exit 1 — refresh apply/verify 실패(account-scoped, lane 롤백 없음)

    /// OUR 네임스페이스 안정 문자열.
    public var errorCode: String {
        switch self {
        case .rollbackRefusedLaneDrifted:  return "ROLLBACK_LANE_DRIFTED"
        case .rollbackFailedStateUnknown:  return "ROLLBACK_FAILED_STATE_UNKNOWN"
        case .unreapableChildLockRetained: return "UNREAPABLE_CHILD_LOCK_RETAINED"
        case .keychainLocked:              return "KEYCHAIN_LOCKED"
        case .lockHeldByStuckHolder:       return "LOCK_HELD_BY_STUCK_HOLDER"
        case .configCorrupt:               return "CONFIG_CORRUPT"
        case .store(let error):            return error.code
        case .refreshFailed:               return "REFRESH_FAILED"
        }
    }
}

/// 프로세스 exit code 매핑의 단일 원천. CLI 프론트엔드에 상주하며 닫힌 집합 `{0,1,2,3,4}`를 쓴다.
///
/// - 0: 성공, 또는 기대된 경합·병합으로 아무 일도 하지 않음
/// - 1: **거부 또는 복구 없는 실패.** 대부분은 변형을 시작하기 전의 preflight 거부이지만,
///   `.refreshFailed`는 예외로 **apply 이후**에 나온다 — refresh는 account-scoped·laneless라
///   되돌릴 lane 스냅샷이 없어 롤백 경로 자체가 없기 때문이다. 따라서 exit 1을 "아무것도
///   바뀌지 않았다"로 읽어선 안 되고, "이 도구가 되돌릴 것이 없다"로 읽어야 한다
/// - 2: 변형이 실패했으나 롤백이 성공함
/// - 3: 롤백을 거부함(레인이 드리프트해 스냅샷을 보존함)
/// - 4: 롤백이 실패했거나 자식을 수확하지 못해 상태가 불명 — 유일한 "손으로 고쳐라"
public enum ProcessExitCode {
    public static func code(for outcome: MutationOutcome) -> Int32 {
        switch outcome {
        case .applied, .refreshed, .droppedPreconditionMismatch, .debounced: return 0
        case .autoRolledBack, .rolledBack:                                    return 2
        case .fault(let fault):                                               return code(for: fault)
        }
    }

    public static func code(for fault: MutationFault) -> Int32 {
        switch fault {
        case .rollbackRefusedLaneDrifted:                       return 3
        case .rollbackFailedStateUnknown, .unreapableChildLockRetained: return 4
        case .keychainLocked, .lockHeldByStuckHolder, .configCorrupt, .store, .refreshFailed: return 1
        }
    }
}

public struct RollbackReport: Sendable, Equatable {
    public let lane: LaneID
    public let restoredGeneration: Int
    public let reason: RollbackTrigger
    public init(lane: LaneID, restoredGeneration: Int, reason: RollbackTrigger) {
        self.lane = lane
        self.restoredGeneration = restoredGeneration
        self.reason = reason
    }
}

public struct RollbackFailure: Sendable, Equatable {
    public let lane: LaneID
    public let stage: String
    public let underlying: String
    public init(lane: LaneID, stage: String, underlying: String) {
        self.lane = lane
        self.stage = stage
        self.underlying = underlying
    }
}

/// exit-3 payload — T1 동결, 온디스크 백업 메타는 T6.
public struct LaneDriftReport: Sendable, Equatable {
    public let lane: LaneID
    public let expectedPostAccountUuid: String
    public let liveAccountUuid: String
    public let expectedGenerationAfter: Int
    public let liveLaneGeneration: Int
    public init(lane: LaneID, expectedPostAccountUuid: String, liveAccountUuid: String,
                expectedGenerationAfter: Int, liveLaneGeneration: Int) {
        self.lane = lane
        self.expectedPostAccountUuid = expectedPostAccountUuid
        self.liveAccountUuid = liveAccountUuid
        self.expectedGenerationAfter = expectedGenerationAfter
        self.liveLaneGeneration = liveLaneGeneration
    }
}

public struct StuckHolderReport: Sendable, Equatable {
    public let lane: LaneID
    public let childPid: pid_t
    public let heldSince: Date
    public init(lane: LaneID, childPid: pid_t, heldSince: Date) {
        self.lane = lane
        self.childPid = childPid
        self.heldSince = heldSince
    }
}

public enum RollbackTrigger: Sendable, Equatable {
    case verifyFailed
    case applyThrew
    case userRequested   // 사용자 .rollback intent
}
