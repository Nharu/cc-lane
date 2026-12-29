import Testing
import Foundation
@testable import CCLaneKit

/// 차용 중 변형 배제의 표. 기록의 그룹은 u3·u4, 홈은 work 다(``BorrowRecordTests/record(_:)``).
@Suite struct BorrowExclusionTests {
    private static let held = BorrowRecordRead.valid(BorrowRecordTests.record(.borrowed(.steady)))
    private static let refusal = MutationFault.laneHeldByBorrow(.borrowed(.steady))

    private static let nonBorrowIntents: [MutationIntent] = [
        .rebind(lane: .cc, targetSlug: "other"), .rollback(lane: .cc), .migrate(lane: .cc),
        .refresh(slug: "other"), .refresh(slug: "u3"),
    ]
    private static let borrowIntents: [MutationIntent] = [
        .borrow(lane: .cc, donor: BorrowDonor(id: "u3", configDir: "/fixture/.claude-u3", triggerWindow: .manual,
                                              homeWindows: .unknown)),
        .unborrow(lane: .cc), .reconcileBorrow(lane: .cc),
    ]

    private func decide(_ intent: MutationIntent, _ record: BorrowRecordRead = held) -> MutationFault? {
        BorrowExclusion.decide(intent, record: record)
    }

    // MARK: - 거부 행

    @Test func borrowLaneRefusesRebindRollbackAndMigrate() {
        #expect(decide(.rebind(lane: .cc, targetSlug: "other")) == Self.refusal)
        #expect(decide(.rollback(lane: .cc)) == Self.refusal)
        #expect(decide(.migrate(lane: .cc)) == Self.refusal)
    }

    @Test func refreshRefusesOnlyHomeAndGroup() {
        #expect(decide(.refresh(slug: "work")) == Self.refusal)
        #expect(decide(.refresh(slug: "u3")) == Self.refusal)
        #expect(decide(.refresh(slug: "u5")) == nil)
    }

    /// 거부 결함은 기록의 단계를 나른다.
    @Test func refusalCarriesThePhase() {
        let parked = BorrowRecordRead.valid(BorrowRecordTests.record(.intent(.park)))
        #expect(decide(.rollback(lane: .cc), parked) == .laneHeldByBorrow(.intent(.park)))
        let returning = BorrowRecordRead.valid(BorrowRecordTests.record(.returning(.publish)))
        #expect(decide(.refresh(slug: "u4"), returning) == .laneHeldByBorrow(.returning(.publish)))
    }

    // MARK: - 통과 행

    @Test func noBorrowPassesEverything() {
        let none = BorrowRecordRead.valid(BorrowRecordTests.record(.none).revertedToNone(at: 1))
        for intent in Self.nonBorrowIntents + Self.borrowIntents {
            #expect(decide(intent, .absent) == nil, "\(intent)")
            #expect(decide(intent, none) == nil, "\(intent)")
        }
    }

    @Test func borrowIntentsAlwaysPass() {
        for intent in Self.borrowIntents {
            #expect(decide(intent) == nil)
            #expect(decide(intent, .corrupt) == nil)
        }
    }

    @Test func corruptRecordRefusesEveryNonBorrowIntent() {
        for intent in Self.nonBorrowIntents {
            #expect(decide(intent, .corrupt) == .laneHeldByBorrow(nil), "\(intent)")
        }
    }
}
