import Testing
import Foundation
@testable import CCLaneKit

/// 차용 중 변형 배제의 표. 기록의 그룹은 u3·u4, 홈은 work 다(``BorrowRecordTests/record(_:)``).
@Suite struct BorrowExclusionTests {
    private let trash = FixtureTrash()

    private static let held = BorrowRecordRead.valid(BorrowRecordTests.record(.borrowed(.steady)))
    private static let refusal = MutationFault.laneHeldByBorrow(.borrowed(.steady))

    private static let nonBorrowIntents: [MutationIntent] = [
        .rebind(lane: .cc, targetSlug: "other"), .rebind(lane: .cci, targetSlug: "other"),
        .rollback(lane: .cc), .rollback(lane: .cci),
        .migrate(lane: .cc), .migrate(lane: .cci),
        .refresh(slug: "other"), .refresh(slug: "u3"),
    ]
    private static let borrowIntents: [MutationIntent] = [
        .borrow(lane: .cc, donor: BorrowDonor(id: "u3", configDir: "/fixture/.claude-u3", triggerWindow: .manual,
                                              homeWindows: .unknown)),
        .unborrow(lane: .cc), .reconcileBorrow(lane: .cc),
    ]

    /// 풀을 읽지 않아야 하는 판정에서 풀 판독이 일어나면 시험을 실패시킨다.
    private static func noPool(_ lane: LaneID) -> BorrowExclusion.PoolBinding {
        Issue.record("풀을 읽지 않아야 한다: \(lane.rawValue)")
        return .unreadable
    }

    private func decide(_ intent: MutationIntent, _ record: BorrowRecordRead = held,
                        binding: BorrowExclusion.PoolBinding? = nil) -> MutationFault? {
        BorrowExclusion.decide(intent, record: record) { lane in binding ?? Self.noPool(lane) }
    }

    // MARK: - 거부 행

    @Test func borrowLaneRefusesRebindRollbackAndMigrate() {
        #expect(decide(.rebind(lane: .cc, targetSlug: "other")) == Self.refusal)
        #expect(decide(.rollback(lane: .cc)) == Self.refusal)
        #expect(decide(.migrate(lane: .cc)) == Self.refusal)
    }

    @Test func otherLaneRebindRefusesOnlyWhenItTouchesHomeOrGroup() {
        #expect(decide(.rebind(lane: .cci, targetSlug: "work")) == Self.refusal)
        #expect(decide(.rebind(lane: .cci, targetSlug: "u3")) == Self.refusal)
        #expect(decide(.rebind(lane: .cci, targetSlug: "u4")) == Self.refusal)
        #expect(decide(.rebind(lane: .cci, targetSlug: "u5")) == nil)
    }

    @Test func otherLaneMigrateIsJudgedByItsCurrentPoolBinding() {
        #expect(decide(.migrate(lane: .cci), binding: .bound(slug: "u4")) == Self.refusal)
        #expect(decide(.migrate(lane: .cci), binding: .bound(slug: "work")) == Self.refusal)
        #expect(decide(.migrate(lane: .cci), binding: .bound(slug: "u5")) == nil)
        // 옮길 계정을 모르면 닿는 것으로 본다.
        #expect(decide(.migrate(lane: .cci), binding: .unreadable) == Self.refusal)
        #expect(decide(.migrate(lane: .cci), binding: .unbound) == Self.refusal)
    }

    @Test func refreshRefusesOnlyHomeAndGroup() {
        #expect(decide(.refresh(slug: "work")) == Self.refusal)
        #expect(decide(.refresh(slug: "u3")) == Self.refusal)
        #expect(decide(.refresh(slug: "u5")) == nil)
    }

    /// 다른 레인의 롤백은 되돌릴 대상 계정을 미리 알 수 없다.
    @Test func otherLaneRollbackRefuses() {
        #expect(decide(.rollback(lane: .cci)) == Self.refusal)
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

    // MARK: - 풀 판독

    private func poolFile(_ contents: Data?) throws -> URL {
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-exclusion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        let url = root.appendingPathComponent("pool.json")
        if let contents { try contents.write(to: url) }
        return url
    }

    @Test func checkReadsTheVaultPool() throws {
        let pool = PoolFile(accounts: [], bindings: [PoolFile.Binding(lane: "cci", slug: "u4", generation: 3)])
        let touching = BorrowExclusion(poolFile: try poolFile(pool.encoded()))
        #expect(touching.check(.migrate(lane: .cci), record: Self.held) == Self.refusal)

        let elsewhere = PoolFile(accounts: [], bindings: [PoolFile.Binding(lane: "cci", slug: "u5", generation: 3)])
        #expect(BorrowExclusion(poolFile: try poolFile(elsewhere.encoded()))
            .check(.migrate(lane: .cci), record: Self.held) == nil)
    }

    @Test func unreadablePoolRefusesOtherLaneMigrate() throws {
        #expect(BorrowExclusion(poolFile: try poolFile(nil)).check(.migrate(lane: .cci), record: Self.held)
            == Self.refusal)
        #expect(BorrowExclusion(poolFile: try poolFile(Data("{not json".utf8)))
            .check(.migrate(lane: .cci), record: Self.held) == Self.refusal)
        let oversize = Data(repeating: 0x20, count: BorrowExclusion.poolReadLimit + 1)
        #expect(BorrowExclusion(poolFile: try poolFile(oversize)).check(.migrate(lane: .cci), record: Self.held)
            == Self.refusal)
    }
}
