import Testing
import Foundation
import CCLaneKit

@Suite struct ProcessExitCodeTests {
    private let binding = LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2)
    private let observation = LaneObservation(lane: .cc, boundSlug: "a", boundAccountUuid: "u", laneGeneration: 1)
    private let rollback = RollbackReport(lane: .cc, restoredGeneration: 1, reason: .verifyFailed,
                                          cause: .other("boom"))
    private let drift = LaneDriftReport(lane: .cc, expectedPostAccountUuid: "e", liveAccountUuid: "l", expectedGenerationAfter: 2, liveLaneGeneration: 3)
    private let failure = RollbackFailure(lane: .cc, stage: "s", cause: .childSpawn(.waitFailed(errno: 5)))
    private let stuck = StuckHolderReport(lane: .cc, slug: "b", childPid: nil,
                                          heldSince: Date(timeIntervalSince1970: 0))
    private let contention = LaneLockContention(holderPid: 4242,
                                                heldSince: Date(timeIntervalSince1970: 0),
                                                waitedFor: .seconds(5))

    @Test func successAndBenignOutcomesAreZero() {
        #expect(ProcessExitCode.code(for: .applied(binding)) == 0)
        #expect(ProcessExitCode.code(for: .refreshed(slug: "s")) == 0)
        #expect(ProcessExitCode.code(for: .droppedPreconditionMismatch(expected: .none, observed: observation)) == 0)
    }

    @Test func rollbackSuccessesAreTwo() {
        #expect(ProcessExitCode.code(for: .autoRolledBack(rollback)) == 2)
        #expect(ProcessExitCode.code(for: .rolledBack(rollback)) == 2)
    }

    @Test func laneDriftedIsThree() {
        #expect(ProcessExitCode.code(for: .fault(.rollbackRefusedLaneDrifted(drift))) == 3)
        #expect(MutationFault.rollbackRefusedLaneDrifted(drift).errorCode == "ROLLBACK_LANE_DRIFTED")
    }

    @Test func handItselfFixFaultsAreFour() {
        #expect(ProcessExitCode.code(for: .fault(.rollbackFailedStateUnknown(failure))) == 4)
        #expect(ProcessExitCode.code(for: .fault(.unreapableChildLockRetained(stuck))) == 4)
    }

    @Test func preflightFaultsAreOne() {
        #expect(ProcessExitCode.code(for: .fault(.keychainLocked)) == 1)
        #expect(ProcessExitCode.code(for: .fault(.lockHeldByStuckHolder)) == 1)
        #expect(ProcessExitCode.code(for: .fault(.configCorrupt)) == 1)
        #expect(ProcessExitCode.code(for: .fault(.store(.writeFailed(errno: 1)))) == 1)
        #expect(ProcessExitCode.code(for: .fault(.refreshFailed(slug: "s", cause: .other("x")))) == 1)
    }

    /// 경합과 프리미티브 고장은 같은 exit code를 쓰지만 **다른 사건**이고, 문자열이 그것을 갈라야
    /// 한다 — 하나로 뭉치면 조치가 전혀 다른 두 상황을 하류가 구분할 수 없다.
    @Test func lockFaultsAreDistinguishableAtOne() {
        #expect(ProcessExitCode.code(for: .fault(.lockHeldByOtherProcess(contention))) == 1)
        #expect(ProcessExitCode.code(for: .fault(.lockHeldByOtherProcess(nil))) == 1)
        #expect(ProcessExitCode.code(for: .fault(.laneLockUnavailable(.flockFailed(errno: 9)))) == 1)

        #expect(MutationFault.lockHeldByOtherProcess(contention).errorCode == "LOCK_HELD_BY_OTHER_PROCESS")
        #expect(MutationFault.laneLockUnavailable(.flockFailed(errno: 9)).errorCode == "LANE_LOCK_UNAVAILABLE")
        #expect(MutationFault.lockHeldByStuckHolder.errorCode == "LOCK_HELD_BY_STUCK_HOLDER")
    }

    // MARK: - 차용

    private let transition = BorrowTransition(lane: .cc, before: .intent(.admit), after: .intent(.park),
                                              donorID: "u1", notBeforeEpoch: nil)
    private let dispute = BorrowDisputeReport(lane: .cc, phase: .intent(.empty), slot: .donor)

    /// 할 일이 없어 기록을 그대로 둔 진행도 0 이다 — 단계가 옮겨졌는지는 `before`·`after` 가 나른다.
    @Test func borrowTransitionIsZero() {
        #expect(ProcessExitCode.code(for: .borrowTransitioned(transition)) == 0)
        let idle = BorrowTransition(lane: .cc, before: .borrowed(.steady), after: .borrowed(.steady),
                                    donorID: "u1", notBeforeEpoch: 1_790_416_900)
        #expect(ProcessExitCode.code(for: .borrowTransitioned(idle)) == 0)
    }

    @Test func borrowRefusalsAndStepFailuresAreOne() {
        #expect(ProcessExitCode.code(for: .fault(.borrowRefused(.wiringAbsent))) == 1)
        #expect(ProcessExitCode.code(for: .fault(.borrowRefused(.admitRefused))) == 1)
        #expect(ProcessExitCode.code(for: .fault(.laneHeldByBorrow(.borrowed(.steady)))) == 1)
        #expect(ProcessExitCode.code(for: .fault(.laneHeldByBorrow(nil))) == 1)
        #expect(ProcessExitCode.code(for: .fault(.borrowStepFailed(.step(.other("x"))))) == 1)
        #expect(ProcessExitCode.code(for: .fault(.borrowStepFailed(.publishFailed))) == 1)

        #expect(MutationFault.borrowRefused(.recordBusy).errorCode == "BORROW_REFUSED")
        #expect(MutationFault.laneHeldByBorrow(nil).errorCode == "LANE_HELD_BY_BORROW")
        #expect(MutationFault.borrowStepFailed(.recheckMismatch).errorCode == "BORROW_STEP_FAILED")
    }

    /// 분쟁은 아무것도 쓰지 않고 기록을 보존한다 — 레인 드리프트와 같은 3 이다.
    @Test func borrowSlotDisputeIsThree() {
        #expect(ProcessExitCode.code(for: .fault(.borrowSlotDisputed(dispute))) == 3)
        #expect(MutationFault.borrowSlotDisputed(dispute).errorCode == "BORROW_SLOT_DISPUTED")
    }

    /// exit 2 payload가 원인을 나른다 — 없으면 롤백 성공 경로에서 원인이 완전히 소실된다.
    @Test func rollbackReportCarriesCauseOnlyWhenThereIsOne() {
        #expect(rollback.cause == .other("boom"))
        let userRequested = RollbackReport(lane: .cc, restoredGeneration: 1, reason: .userRequested, cause: nil)
        #expect(userRequested.cause == nil)
    }
}
