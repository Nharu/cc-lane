import Testing
import Foundation
import CCLaneKit

@Suite struct ProcessExitCodeTests {
    private let binding = LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2)
    private let observation = LaneObservation(lane: .cc, boundSlug: "a", boundAccountUuid: "u", laneGeneration: 1)
    private let rollback = RollbackReport(lane: .cc, restoredGeneration: 1, reason: .verifyFailed)
    private let drift = LaneDriftReport(lane: .cc, expectedPostAccountUuid: "e", liveAccountUuid: "l", expectedGenerationAfter: 2, liveLaneGeneration: 3)
    private let failure = RollbackFailure(lane: .cc, stage: "s", underlying: "u")
    private let stuck = StuckHolderReport(lane: .cc, childPid: 0, heldSince: Date(timeIntervalSince1970: 0))

    @Test func successAndBenignOutcomesAreZero() {
        #expect(ProcessExitCode.code(for: .applied(binding)) == 0)
        #expect(ProcessExitCode.code(for: .refreshed(slug: "s")) == 0)
        #expect(ProcessExitCode.code(for: .droppedPreconditionMismatch(expected: .none, observed: observation)) == 0)
        #expect(ProcessExitCode.code(for: .debounced(coalescedInto: UUID())) == 0)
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
        #expect(ProcessExitCode.code(for: .fault(.refreshFailed(slug: "s", underlying: "x"))) == 1)
    }
}
