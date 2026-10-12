import Foundation
import Testing
@testable import CCLaneKit

/// 차용 컨트롤러. 기록 갈래마다의 제출, 단일 비행과 잠금 탐침, 체인 수명, 강등과 감사 가장자리, 탐지 지연.
@Suite struct BorrowControllerTests {
    private typealias F = BorrowPolicyFixture

    private let trash = FixtureTrash()

    private static let ccOrg = "cc-org"
    private static let donorOrg = "donor-org"
    private static let homeUUID = "home-uuid"
    private static var homeOrg: String { OrgHash(organizationUUID: homeUUID).value }

    private static let donorGroup = [BorrowGroupMember(id: "d1", configDir: "/acct/d1")]

    private static func record(_ phase: BorrowPhase, written: Int64 = F.now - 100, since: Int64 = F.now - 4000,
                               trigger: BorrowTriggerWindow? = .fiveHour, home: BorrowHomeWindows = .unknown,
                               notBefore: Int64? = nil, nonce: String = "n1") -> BorrowRecord {
        let borrowing = phase != .none
        return BorrowRecord(phase: phase, laneConfigDir: "/acct/cc",
                            donor: borrowing ? BorrowRecordDonor(id: "d1", configDir: "/acct/d1", group: donorGroup) : nil,
                            triggerWindow: borrowing ? trigger : nil, homeWindows: home,
                            home: borrowing ? "home" : nil, sinceEpoch: borrowing ? since : 0, nonce: nonce,
                            writtenAtEpoch: written, notBeforeEpoch: notBefore, attempt: 0)
    }

    /// 지금 발행된 문서 하나. 행마다 (id, 조직, 5시간, 7일) 이고 관측은 발행 10초 전이다.
    private static func usage(writtenAt: Int64 = F.now - 5, observed: Double? = nil,
                              _ rows: [(String, String?, Double, Double)]) -> BorrowUsageSnapshot {
        let seen = observed ?? Double(writtenAt - 10)
        return F.snapshot(writtenAt: writtenAt, rows.map { id, org, five, seven in
            F.row(id, org: org, five: F.window(five, observed: seen), seven: F.window(seven, observed: seen))
        })
    }

    private static func rig(_ read: BorrowRecordRead = .absent,
                            accounts: [InventoryAccount] = [F.ccAccount, F.account("d1")]) -> BorrowControllerRig {
        let rig = BorrowControllerRig(record: read)
        rig.setInventory(accounts)
        rig.setHomeOrg(homeOrg)
        return rig
    }

    // MARK: 기록 갈래

    @Test func corruptRecordBlocksOnceAndSubmitsNothing() async {
        let rig = Self.rig(.corrupt)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        await controller.tick(now: F.now + 30)
        #expect(rig.submitted.isEmpty)
        let blocked = rig.events(BorrowController.Event.blocked)
        #expect(blocked.count == 1)
        #expect(blocked.first?.fields["reason"] == .string("record_corrupt"))
    }

    @Test func windowPhaseInQuietWaitSubmitsNothing() async {
        let rig = Self.rig(.valid(Self.record(.intent(.park), written: F.now - 1)))
        await rig.controller().tick(now: F.now)
        #expect(rig.submitted.isEmpty)
    }

    @Test(arguments: [BorrowPhase.intent(.admit), .intent(.park), .intent(.inject), .intent(.empty),
                      .borrowed(.settle), .returning(.writeback), .returning(.reinject), .returning(.settle)])
    func progressPhasesSubmitReconcile(phase: BorrowPhase) async {
        let rig = Self.rig(.valid(Self.record(phase)))
        await rig.controller().tick(now: F.now)
        #expect(rig.intents == [.reconcileBorrow(lane: .cc)])
    }

    @Test(arguments: [BorrowPhase.borrowed(.settle), .returning(.settle)])
    func settleBeforeDeadlineSubmitsNothing(phase: BorrowPhase) async {
        let rig = Self.rig(.valid(Self.record(phase, notBefore: F.now + 10)))
        await rig.controller().tick(now: F.now)
        #expect(rig.submitted.isEmpty)
    }

    @Test func orphanBindingSubmitsReconcile() async {
        let rig = Self.rig(.valid(Self.record(.none)))
        rig.setPool(PoolFile(accounts: [], bindings: [PoolFile.Binding(lane: "cc", slug: "d1", generation: 3)]))
        await rig.controller().tick(now: F.now)
        #expect(rig.intents == [.reconcileBorrow(lane: .cc)])
    }

    /// 맞춤이 없고 트리거도 없으면 빈 진행 의도를 내지 않는다.
    @Test(arguments: [BorrowRecordRead.absent, .valid(record(.none))])
    func consistentNoneWithoutTriggerSubmitsNothing(read: BorrowRecordRead) async {
        let rig = Self.rig(read)
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 0.5, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        let controller = rig.controller()
        await controller.tick(now: F.now)
        await controller.tick(now: F.now + 30)
        #expect(rig.submitted.isEmpty)
    }

    @Test func poolUnreadableBlocksNewBorrow() async {
        let rig = Self.rig()
        rig.setPool(nil)
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        await rig.controller().tick(now: F.now)
        #expect(rig.submitted.isEmpty)
        #expect(rig.events(BorrowController.Event.blocked).first?.fields["reason"] == .string("pool_unreadable"))
    }

    @Test func saturatedCcSubmitsBorrowWithReadingWindows() async throws {
        let rig = Self.rig()
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        await rig.controller().tick(now: F.now)
        let request = try #require(rig.submitted.first)
        guard case .borrow(let lane, let donor) = request.intent else {
            Issue.record("차용 의도 기대, 실제 \(request.intent)"); return
        }
        #expect(rig.submitted.count == 1)
        #expect(lane == .cc && request.actor == .scheduler)
        #expect(donor.id == "d1" && donor.configDir == "/acct/d1")
        #expect(donor.triggerWindow == .fiveHour)
        #expect(donor.homeWindows.fiveHour == BorrowWindowReading(utilizationBP: 10_000, resetsAtEpoch: Int64(F.reset)))
        #expect(donor.homeWindows.sevenDay.utilizationBP == 3000)
        let submitted = try #require(rig.events(BorrowController.Event.submitted).first)
        #expect(submitted.actor == .scheduler)
        #expect(submitted.fields["intent"] == .string("borrow"))
        #expect(submitted.fields["outcome"] == .string("none->borrowed/settle"))
        #expect(submitted.fields["donor"] == .string("d1"))
    }

    @Test func candidateFiltersSkipToSecond() async throws {
        let rig = Self.rig(accounts: [F.ccAccount, F.account("d1"), F.account("d2"), F.account("d3")])
        // d1 이 1순위, d2 가 2순위, d3 이 3순위. d1 은 센서스에서, d2 는 임대 표에서 떨어진다.
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", "o1", 0.1, 0.1), ("d2", "o2", 0.2, 0.2),
                                 ("d3", "o3", 0.3, 0.3)]))
        rig.setCensus("/acct/d1", .live(resolvedPath: "/acct/d1", counted: DirUsage(bySpelling: [.defaulted: [7]])))
        rig.refuseAdmit("d2")
        await rig.controller().tick(now: F.now)
        guard case .borrow(_, let donor)? = rig.intents.first else { Issue.record("차용 의도 기대"); return }
        #expect(donor.id == "d3")
    }

    private static let borrowRefused = MutationOutcome.fault(.borrowRefused(.donorIneligible))

    private static func borrowDonors(_ rig: BorrowControllerRig) -> [String] {
        rig.intents.compactMap { intent in
            guard case .borrow(_, let donor) = intent else { return nil }
            return donor.id
        }
    }

    /// 거절된 기증자는 재차용 체류 동안 빠지고, 포화로 체류를 건너뛰어도 다음 순위가 평가된다.
    @Test func refusedDonorIsSkippedForNextCandidate() async {
        let rig = Self.rig(accounts: [F.ccAccount, F.account("d1"), F.account("d2")])
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", "o1", 0.1, 0.1), ("d2", "o2", 0.2, 0.2)]))
        rig.queueOutcomes([Self.borrowRefused])
        let controller = rig.controller()
        await controller.tick(now: F.now)
        await controller.tick(now: F.now + 30)
        #expect(Self.borrowDonors(rig) == ["d1", "d2"])
    }

    /// 첫 쓰기 뒤 실패해 롤백되거나 단계가 실패한 차용도 거절처럼 그 기증자를 빼고 다음 순위로 넘어간다.
    @Test(arguments: [
        MutationOutcome.autoRolledBack(RollbackReport(lane: .cc, restoredGeneration: 1, reason: .verifyFailed,
                                                      cause: .other("donorCredentialUnusable"))),
        .fault(.borrowStepFailed(.recheckMismatch)),
    ])
    func failedBorrowSkipsDonorForNextCandidate(failure: MutationOutcome) async {
        let rig = Self.rig(accounts: [F.ccAccount, F.account("d1"), F.account("d2")])
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", "o1", 0.1, 0.1), ("d2", "o2", 0.2, 0.2)]))
        rig.queueOutcomes([failure])
        let controller = rig.controller()
        await controller.tick(now: F.now)
        await controller.tick(now: F.now + 30)
        #expect(Self.borrowDonors(rig) == ["d1", "d2"])
    }

    @Test func refusedSoleDonorIsRetriedOnlyAfterDwell() async {
        let rig = Self.rig()
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        rig.setOutcome(Self.borrowRefused)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        await controller.tick(now: F.now + 30)
        #expect(Self.borrowDonors(rig) == ["d1"])
        let later = F.now + BorrowPolicyConfig.dwellSeconds
        rig.setUsage(Self.usage(writtenAt: later - 5, [("cc", Self.ccOrg, 1.0, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        await controller.tick(now: later)
        #expect(Self.borrowDonors(rig) == ["d1", "d1"])
    }

    @Test func undecidableLeaseTableLeavesNoCandidate() async {
        let rig = Self.rig()
        rig.setWaits(nil)
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        await rig.controller().tick(now: F.now)
        #expect(rig.submitted.isEmpty)
    }

    // MARK: 반환의 발행 단계

    @Test func publishStepSubmitsOnlyWhenWitnessed() async {
        let stamp = F.now - 30
        let rig = Self.rig(.valid(Self.record(.returning(.publish), written: stamp)))
        let controller = rig.controller()
        rig.setUsage(Self.usage(writtenAt: stamp, [("cc", Self.homeOrg, 0.2, 0.2)]))
        await controller.tick(now: F.now)
        #expect(rig.submitted.isEmpty)
        rig.setUsage(Self.usage(writtenAt: stamp + 1, [("cc", Self.donorOrg, 0.2, 0.2)]))
        await controller.tick(now: F.now + 1)
        #expect(rig.submitted.isEmpty)
        rig.setUsage(Self.usage(writtenAt: stamp + 1, [("cc", Self.homeOrg, 0.2, 0.2)]))
        await controller.tick(now: F.now + 2)
        #expect(rig.intents == [.reconcileBorrow(lane: .cc)])
    }

    @Test func waitingPublishAuditIsWrittenOncePerNonceAfterHorizon() async {
        let stamp = F.now
        let rig = Self.rig(.valid(Self.record(.returning(.publish), written: stamp)))
        let controller = rig.controller()
        rig.setUsage(nil)
        await controller.tick(now: stamp + 180)
        #expect(rig.events(BorrowController.Event.returnWaitingPublish).isEmpty)
        await controller.tick(now: stamp + 181)
        await controller.tick(now: stamp + 240)
        let audited = rig.events(BorrowController.Event.returnWaitingPublish)
        #expect(audited.count == 1)
        #expect(audited.first?.fields["nonce"] == .string("n1"))
        // 새 기록 nonce 는 다시 한 번 쓴다.
        rig.setRecord(.valid(Self.record(.returning(.publish), written: stamp, nonce: "n2")))
        await controller.tick(now: stamp + 300)
        #expect(rig.events(BorrowController.Event.returnWaitingPublish).count == 2)
        #expect(rig.submitted.isEmpty)
    }

    // MARK: 차용 중

    private static let passedFive = BorrowHomeWindows(
        fiveHour: BorrowWindowReading(utilizationBP: 9500, resetsAtEpoch: F.now - 10),
        sevenDay: BorrowWindowReading(utilizationBP: 5000, resetsAtEpoch: F.now + 86_400))
    private static let pendingFive = BorrowHomeWindows(
        fiveHour: BorrowWindowReading(utilizationBP: 9500, resetsAtEpoch: F.now + 1000),
        sevenDay: BorrowWindowReading(utilizationBP: 5000, resetsAtEpoch: F.now + 86_400))

    private static func steadyRig(home: BorrowHomeWindows, since: Int64 = F.now - 4000, donorFive: Double = 0.2,
                                  accounts: [InventoryAccount] = [F.ccAccount, F.account("d1"), F.account("d2")])
        -> BorrowControllerRig {
        let rig = Self.rig(.valid(Self.record(.borrowed(.steady), since: since, home: home)), accounts: accounts)
        rig.setUsage(Self.usage([("cc", Self.donorOrg, 0.3, 0.3), ("d1", Self.donorOrg, donorFive, 0.3),
                                 ("d2", "other-org", 0.1, 0.1)]))
        rig.setTracker([F.trackerRow(org: Self.homeUUID, session: 20, weekly: 40, updated: F.now - 60)])
        return rig
    }

    @Test func steadyReturnsWhenReturnConditionsHold() async {
        let rig = Self.steadyRig(home: Self.passedFive)
        await rig.controller().tick(now: F.now)
        #expect(rig.intents == [.unborrow(lane: .cc)])
    }

    @Test func steadyHoldsBeforeDwell() async {
        let rig = Self.steadyRig(home: Self.passedFive, since: F.now - 1799)
        await rig.controller().tick(now: F.now)
        #expect(rig.submitted.isEmpty)
    }

    /// 플래그를 꺼도 반환은 계속한다.
    @Test func returnContinuesWithFlagOff() async {
        let rig = Self.steadyRig(home: Self.passedFive)
        rig.setEnabled(false)
        await rig.controller().tick(now: F.now)
        #expect(rig.intents == [.unborrow(lane: .cc)])
    }

    @Test func forcedWithoutChainHolds() async {
        let rig = Self.steadyRig(home: Self.pendingFive, donorFive: 1.0, accounts: [F.ccAccount, F.account("d1")])
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(rig.submitted.isEmpty)
        #expect(await controller.chainMarker == nil)
    }

    @Test func forcedWithPassedResetReturnsWithoutChain() async {
        let rig = Self.steadyRig(home: Self.passedFive, since: F.now - 100, donorFive: 1.0)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(rig.intents == [.unborrow(lane: .cc)])
        #expect(await controller.chainMarker == nil)
    }

    /// 미상 홈 창으로 기록된 차용도 홈이 실시간으로 회복되면 반환한다.
    @Test func steadyWithUnknownHomeReturnsWhenHomeRecovers() async {
        let rig = Self.steadyRig(home: .unknown)
        await rig.controller().tick(now: F.now)
        #expect(rig.intents == [.unborrow(lane: .cc)])
    }

    // MARK: 체인

    /// 반환을 기록의 반환 단계로 옮긴 제출 결과.
    private static let returnStarted = MutationOutcome.borrowTransitioned(
        BorrowTransition(lane: .cc, before: .borrowed(.steady), after: .returning(.writeback), donorID: "d1",
                         notBeforeEpoch: nil))

    /// 기록을 옮기지 못한 반환 제출의 결과.
    private static let returnFailed = MutationOutcome.fault(.borrowStepFailed(.publishFailed))

    /// 반환이 `none` 에 닿은 기록과 그 뒤의 판독. cc 트리거는 없고 d2 만 후보다.
    private static func reachNone(_ rig: BorrowControllerRig, nonce: String = "n1") {
        rig.setRecord(.valid(Self.record(.borrowed(.steady), nonce: nonce).revertedToNone(at: F.now + 60)))
        rig.setUsage(Self.usage(writtenAt: F.now + 55, [("cc", Self.homeOrg, 0.3, 0.3),
                                                        ("d1", Self.donorOrg, 1.0, 0.3), ("d2", "other-org", 0.1, 0.1)]))
    }

    /// 표지 → 반환 → `none` → 차용. 반환이 시작된 제출로 표지가 서고, 차용 제출에 지워진다.
    @Test func chainLifecycleBorrowsAfterReturnReachesNone() async throws {
        let rig = Self.steadyRig(home: Self.pendingFive, donorFive: 1.0)
        rig.setOutcome(Self.returnStarted)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(rig.intents == [.unborrow(lane: .cc)])
        #expect(await controller.chainMarker == BorrowController.ChainMarker(nonce: "n1", triggerWindow: .fiveHour))

        // 기록을 옮기지 못한 체인 반환은 표지를 남기지 않고, 다음 틱이 다시 판단한다.
        rig.queueOutcomes([Self.returnFailed])
        await controller.tick(now: F.now + 30)
        #expect(rig.intents.count == 2)
        #expect(await controller.chainMarker == nil)
        await controller.tick(now: F.now + 40)
        #expect(rig.intents.count == 3)
        #expect(await controller.chainMarker != nil)

        // 반환이 `none` 에 닿았다. 재차용 체류 안이고 cc 트리거도 없지만 표지 아래라 차용한다.
        rig.setRecord(.valid(Self.record(.borrowed(.steady)).revertedToNone(at: F.now + 60)))
        rig.setUsage(Self.usage(writtenAt: F.now + 55, [("cc", Self.homeOrg, 0.3, 0.3),
                                                        ("d1", Self.donorOrg, 1.0, 0.3), ("d2", "other-org", 0.1, 0.1)]))
        await controller.tick(now: F.now + 61)
        guard case .borrow(_, let donor)? = rig.intents.last else { Issue.record("차용 의도 기대"); return }
        #expect(donor.id == "d2")
        #expect(donor.triggerWindow == .fiveHour)
        #expect(await controller.chainMarker == nil)
    }

    @Test(arguments: ["flag", "interlock"])
    func chainMarkerClearsWhenGateCloses(cause: String) async {
        let rig = Self.steadyRig(home: Self.pendingFive, donorFive: 1.0)
        rig.setOutcome(Self.returnStarted)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(await controller.chainMarker != nil)
        if cause == "flag" { rig.setEnabled(false) } else { rig.setInventory(nil) }
        await controller.tick(now: F.now + 30)
        #expect(await controller.chainMarker == nil)
    }

    @Test func chainMarkerClearsWhenFirstDecisionAfterNoneHasNoCandidate() async {
        let rig = Self.steadyRig(home: Self.pendingFive, donorFive: 1.0)
        rig.setOutcome(Self.returnStarted)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(await controller.chainMarker != nil)
        rig.setRecord(.valid(Self.record(.borrowed(.steady)).revertedToNone(at: F.now + 60)))
        rig.refuseAdmit("d2")
        await controller.tick(now: F.now + 61)
        #expect(rig.intents == [.unborrow(lane: .cc)])
        #expect(await controller.chainMarker == nil)
    }

    /// 실패한 체인 반환 뒤 일반 반환이 `none` 에 닿아도 트리거 없이는 차용하지 않는다.
    @Test func failedChainReturnLeavesNoMarker() async {
        let rig = Self.steadyRig(home: Self.pendingFive, donorFive: 1.0)
        rig.setOutcome(Self.returnFailed)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(rig.intents == [.unborrow(lane: .cc)])
        #expect(await controller.chainMarker == nil)

        rig.setOutcome(Self.returnStarted)
        Self.reachNone(rig)
        await controller.tick(now: F.now + 61)
        #expect(rig.intents == [.unborrow(lane: .cc)])
        #expect(await controller.chainMarker == nil)
    }

    /// 차용 중인 기록에서 체인이 아닌 판단이 나오면 그 기록의 표지를 지운다.
    @Test func steadyHoldClearsChainMarkerOfSameRecord() async {
        let rig = Self.steadyRig(home: Self.pendingFive, donorFive: 1.0)
        rig.setOutcome(Self.returnStarted)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(await controller.chainMarker != nil)
        // 기증자가 리셋되어 강제가 풀렸다.
        rig.setUsage(Self.usage(writtenAt: F.now + 25, [("cc", Self.donorOrg, 0.3, 0.3), ("d1", Self.donorOrg, 0.2, 0.3),
                                                        ("d2", "other-org", 0.1, 0.1)]))
        await controller.tick(now: F.now + 30)
        #expect(rig.intents == [.unborrow(lane: .cc)])
        #expect(await controller.chainMarker == nil)
    }

    /// 표지는 그것을 세운 기록의 nonce 가 `none` 에 닿았을 때만 따른다.
    @Test func chainMarkerOfOtherNonceIsNotFollowed() async {
        let rig = Self.steadyRig(home: Self.pendingFive, donorFive: 1.0)
        rig.setOutcome(Self.returnStarted)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(await controller.chainMarker != nil)
        Self.reachNone(rig, nonce: "n2")
        await controller.tick(now: F.now + 61)
        #expect(rig.intents == [.unborrow(lane: .cc)])
        #expect(await controller.chainMarker == nil)
    }

    /// 재시작한 컨트롤러에는 표지가 없어 체류 안의 `none` 에서 차용하지 않는다.
    @Test func restartedControllerHasNoChainMarker() async {
        let rig = Self.rig(.valid(Self.record(.borrowed(.steady)).revertedToNone(at: F.now - 60)),
                           accounts: [F.ccAccount, F.account("d1"), F.account("d2")])
        rig.setUsage(Self.usage([("cc", Self.homeOrg, 0.3, 0.3), ("d2", "other-org", 0.1, 0.1)]))
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(rig.submitted.isEmpty)
        #expect(await controller.chainMarker == nil)
    }

    // MARK: 단일 비행과 잠금

    @Test func lockHeldSkipsQuietly() async {
        let rig = Self.rig(.valid(Self.record(.returning(.writeback))))
        rig.setLockHeld(true)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(rig.submitted.isEmpty)
        #expect(rig.audit.recorded().isEmpty)
        rig.setLockHeld(false)
        await controller.tick(now: F.now + 30)
        #expect(rig.intents == [.reconcileBorrow(lane: .cc)])
    }

    /// 잠금을 잡은 기술자와 다른 기술자로 탐침하므로, 같은 프로세스가 쥔 잠금도 잡혀 있다고 본다.
    @Test func sameProcessLaneLockIsSeenThroughControllerProbe() async throws {
        let vault = testTemporaryRoot
            .appendingPathComponent("cc-lane-borrow-lock-\(UUID().uuidString)", isDirectory: true)
        trash.track(vault)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let lock = try LaneLock(vaultDirectory: vault)
        let probe = BorrowLaneLockProbe(lock)

        #expect(try lock.acquireExclusive(within: .seconds(1)) == .acquired)
        #expect(probe.probe() == .heldByOther)
        let rig = Self.rig(.valid(Self.record(.returning(.writeback))))
        let controller = rig.controller(lock: probe)
        await controller.tick(now: F.now)
        #expect(rig.submitted.isEmpty)

        try lock.release()
        #expect(probe.probe() == .free)
        await controller.tick(now: F.now + 30)
        #expect(rig.intents == [.reconcileBorrow(lane: .cc)])
    }

    @Test func tickInFlightDropsConcurrentTick() async throws {
        let rig = Self.rig(.valid(Self.record(.returning(.writeback))))
        rig.holdSubmissions()
        let controller = rig.controller()
        let first = Task { await controller.tick(now: F.now) }
        let deadline = Date().addingTimeInterval(5)
        while rig.submitted.isEmpty && Date() < deadline { await OffPool.pause(.milliseconds(10)) }
        #expect(rig.submitted.count == 1)
        await controller.tick(now: F.now + 30)
        #expect(rig.submitted.count == 1)
        rig.releaseSubmissions()
        await first.value
        #expect(rig.events(BorrowController.Event.submitted).count == 1)
    }

    // MARK: 강등과 감사

    @Test func degradedControllerAuditsOnceAndDoesNothing() async {
        let audit = InMemoryAuditLog()
        let controller = BorrowController(unavailable: "menubar_usage_path_missing", audit: audit)
        await controller.tick(now: F.now)
        await controller.tick()
        #expect(await controller.state == .wiringUnavailable(reason: "menubar_usage_path_missing"))
        let events = audit.recorded()
        #expect(events.count == 1)
        #expect(events.first?.event == BorrowController.Event.wiringUnavailable)
        #expect(events.first?.actor == .scheduler)
    }

    @Test func blockedIsAuditedOnlyWhenReasonChanges() async {
        let rig = Self.rig()
        rig.setEnabled(false)
        let controller = rig.controller()
        for step in 0..<3 { await controller.tick(now: F.now + Int64(step) * 30) }
        #expect(rig.events(BorrowController.Event.blocked).count == 1)
        rig.setEnabled(true)
        rig.setInventory([F.account("d1")])
        await controller.tick(now: F.now + 90)
        rig.setInventory([F.ccAccount, F.account("d1")])
        await controller.tick(now: F.now + 120)
        rig.setEnabled(false)
        await controller.tick(now: F.now + 150)
        let reasons = rig.events(BorrowController.Event.blocked).map { $0.fields["reason"] }
        #expect(reasons == [.string("disabled"), .string("interlock_closed"), .string("disabled")])
    }

    // MARK: 틱 보고

    /// 한 틱을 돌리고 그 틱의 보고를 꺼낸다.
    private static func tickReport(_ controller: BorrowController, now: Int64 = F.now) async throws -> BorrowTickReport {
        await controller.tick(now: now)
        return try #require(await controller.takeTickReport())
    }

    /// 제출하지 않는 단계에서도 기증자 행의 5시간 판독을 싣는다.
    @Test(arguments: [Self.record(.intent(.park), written: F.now - 1),
                      Self.record(.borrowed(.settle), notBefore: F.now + 10),
                      Self.record(.returning(.settle), notBefore: F.now + 10),
                      Self.record(.returning(.publish), written: F.now - 30)])
    func reportCarriesDonorFiveHourInEveryPhase(record: BorrowRecord) async throws {
        let rig = Self.rig(.valid(record))
        rig.setUsage(Self.usage([("cc", Self.donorOrg, 0.3, 0.3), ("d1", Self.donorOrg, 0.2, 0.4)]))
        let report = try await Self.tickReport(rig.controller())
        #expect(rig.submitted.isEmpty)
        #expect(report.donorFiveHour == BorrowWindowReading(utilizationBP: 2000, resetsAtEpoch: Int64(F.reset)))
        #expect(report.recordAtEnd == .valid(record))
    }

    /// 낡은 판독은 마지막 값 대신 모름이고, 기증자 행이 없거나 기록이 없으면 `nil` 이다.
    @Test func reportDonorFiveHourIsUnknownWhenStaleAndNilWithoutRow() async throws {
        let rig = Self.rig(.valid(Self.record(.intent(.park), written: F.now - 1)))
        rig.setUsage(Self.usage(writtenAt: F.now - 600, [("d1", Self.donorOrg, 0.2, 0.4)]))
        let controller = rig.controller()
        #expect(try await Self.tickReport(controller).donorFiveHour == .unknown)
        rig.setUsage(Self.usage([("cc", Self.donorOrg, 0.3, 0.3)]))
        #expect(try await Self.tickReport(controller, now: F.now + 1).donorFiveHour == nil)
        rig.setRecord(.absent)
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 0.3, 0.3), ("d1", Self.donorOrg, 0.2, 0.4)]))
        let none = try await Self.tickReport(controller, now: F.now + 2)
        #expect(none.donorFiveHour == nil)
        #expect(none.recordAtEnd == .absent)
        #expect(none.homeResetsAtEpoch == nil && none.homeResetWindow == nil)
    }

    @Test func reportRecordAtEndCarriesCorruptRecord() async throws {
        let rig = Self.rig(.corrupt)
        let report = try await Self.tickReport(rig.controller())
        #expect(report.recordAtEnd == .corrupt)
        #expect(report.blocked == .recordCorrupt)
    }

    struct HomeResetCase: Sendable, CustomTestStringConvertible {
        let trigger: BorrowTriggerWindow
        let five: Int64?
        let seven: Int64?
        let expected: Int64?
        let window: BorrowTriggerWindow?
        var testDescription: String { "\(trigger) \(String(describing: five)) \(String(describing: seven))" }
    }

    private static let homeResetCases: [HomeResetCase] = [
        HomeResetCase(trigger: .fiveHour, five: F.now + 1000, seven: F.now + 500, expected: F.now + 1000,
                      window: .fiveHour),
        HomeResetCase(trigger: .sevenDay, five: F.now + 1000, seven: F.now + 500, expected: F.now + 500,
                      window: .sevenDay),
        HomeResetCase(trigger: .manual, five: F.now + 1000, seven: F.now + 500, expected: F.now + 500,
                      window: .sevenDay),
        HomeResetCase(trigger: .rejected, five: F.now + 400, seven: F.now + 500, expected: F.now + 400,
                      window: .fiveHour),
        HomeResetCase(trigger: .manual, five: nil, seven: F.now + 500, expected: F.now + 500, window: .sevenDay),
        HomeResetCase(trigger: .rejected, five: nil, seven: nil, expected: nil, window: nil),
        HomeResetCase(trigger: .fiveHour, five: nil, seven: F.now + 500, expected: nil, window: nil),
    ]

    /// 홈 리셋은 트리거 창이 5시간·7일이면 그 창, 수동·거부면 리셋을 아는 둘 중 이른 쪽이다.
    @Test(arguments: Self.homeResetCases)
    func reportHomeResetFollowsTriggerWindow(_ given: HomeResetCase) async throws {
        let home = BorrowHomeWindows(fiveHour: BorrowWindowReading(utilizationBP: 9000, resetsAtEpoch: given.five),
                                     sevenDay: BorrowWindowReading(utilizationBP: 5000, resetsAtEpoch: given.seven))
        let rig = Self.rig(.valid(Self.record(.intent(.park), written: F.now - 1, trigger: given.trigger, home: home)))
        let report = try await Self.tickReport(rig.controller())
        #expect(report.homeResetsAtEpoch == given.expected)
        #expect(report.homeResetWindow == given.window)
    }

    @Test func reportInteractiveAccountIDIsReservedRow() async throws {
        let rig = Self.rig()
        let controller = rig.controller()
        #expect(try await Self.tickReport(controller).interactiveAccountID == "cc")
        rig.setInventory([F.account("cc"), F.account("d1")])
        #expect(try await Self.tickReport(controller, now: F.now + 1).interactiveAccountID == nil)
        rig.setInventory(nil)
        #expect(try await Self.tickReport(controller, now: F.now + 2).interactiveAccountID == nil)
    }

    /// 닫힌 게이트 아래에서도 트리거가 섰다는 것과 막힌 사유를 싣고, 아무것도 제출하지 않는다.
    @Test(arguments: [("flag", BorrowController.BlockReason.disabled), ("interlock", .interlockClosed)])
    func reportCarriesBlockedTriggerUnderClosedGate(cause: String, reason: BorrowController.BlockReason) async throws {
        let rig = Self.rig()
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        if cause == "flag" { rig.setEnabled(false) } else { rig.setInventory([F.account("cc"), F.account("d1")]) }
        let report = try await Self.tickReport(rig.controller())
        #expect(rig.submitted.isEmpty)
        #expect(report.blocked == reason)
        #expect(report.newBorrowTriggerStood)
        #expect(report.submitted == nil)
        #expect(report.steadyHold == nil)
    }

    @Test func reportWithoutTriggerHasNoBlockOrSubmission() async throws {
        let rig = Self.rig()
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 0.5, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        let report = try await Self.tickReport(rig.controller())
        #expect(report.blocked == nil)
        #expect(!report.newBorrowTriggerStood)
        #expect(report.submitted == nil)
        #expect(!report.publishOverdue && !report.lockBusySkipped)
    }

    @Test func reportSubmittedCarriesIntentAndOutcome() async throws {
        let rig = Self.rig()
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        let report = try await Self.tickReport(rig.controller())
        let submitted = try #require(report.submitted)
        guard case .borrow(.cc, let donor) = submitted.intent else {
            Issue.record("차용 의도 기대, 실제 \(submitted.intent)"); return
        }
        #expect(donor.id == "d1")
        guard case .borrowTransitioned(let transition) = submitted.outcome else {
            Issue.record("차용 전이 기대, 실제 \(submitted.outcome)"); return
        }
        #expect(transition.after == .borrowed(.settle))
        #expect(!submitted.chained)
        #expect(report.newBorrowTriggerStood)
    }

    @Test func reportSteadyHoldNotForcing() async throws {
        let rig = Self.steadyRig(home: Self.pendingFive)
        let report = try await Self.tickReport(rig.controller())
        #expect(rig.submitted.isEmpty)
        #expect(report.steadyHold == .notForcing)
    }

    @Test func reportSteadyHoldNoCandidate() async throws {
        let rig = Self.steadyRig(home: Self.pendingFive, donorFive: 1.0, accounts: [F.ccAccount, F.account("d1")])
        let report = try await Self.tickReport(rig.controller())
        #expect(rig.submitted.isEmpty)
        #expect(report.steadyHold == .noCandidate)
        #expect(report.donorFiveHour?.utilizationBP == 10_000)
    }

    @Test func reportSteadyHoldGateClosed() async throws {
        let rig = Self.steadyRig(home: Self.pendingFive, donorFive: 1.0)
        rig.setEnabled(false)
        let report = try await Self.tickReport(rig.controller())
        #expect(rig.submitted.isEmpty)
        #expect(report.steadyHold == .gateClosed)
        #expect(report.blocked == .disabled)
    }

    /// 대기가 기증자 그룹을 겨냥해 강제가 섰는데 사용량을 읽지 못했다.
    @Test func reportSteadyHoldUsageUnknown() async throws {
        let rig = Self.steadyRig(home: Self.pendingFive)
        rig.setUsage(nil)
        rig.setWaits([BorrowLiveWait(account: "d1", configDir: "/acct/d1")])
        let report = try await Self.tickReport(rig.controller())
        #expect(rig.submitted.isEmpty)
        #expect(report.steadyHold == .usageUnknown)
        #expect(report.donorFiveHour == nil)
    }

    /// 체인 아래의 차용 제출은 `chained` 를 싣는다.
    @Test func reportMarksChainedBorrow() async throws {
        let rig = Self.steadyRig(home: Self.pendingFive, donorFive: 1.0)
        rig.setOutcome(Self.returnStarted)
        let controller = rig.controller()
        let first = try await Self.tickReport(controller)
        #expect(first.submitted?.intent == .unborrow(lane: .cc))
        #expect(first.submitted?.chained == false)
        #expect(first.steadyHold == nil)

        let borrowed = MutationOutcome.borrowTransitioned(
            BorrowTransition(lane: .cc, before: .none, after: .borrowed(.settle), donorID: "d2", notBeforeEpoch: nil))
        rig.setOutcome(borrowed)
        Self.reachNone(rig)
        let chained = try await Self.tickReport(controller, now: F.now + 61)
        let submitted = try #require(chained.submitted)
        guard case .borrow(.cc, let donor) = submitted.intent else {
            Issue.record("차용 의도 기대, 실제 \(submitted.intent)"); return
        }
        #expect(donor.id == "d2")
        #expect(submitted.outcome == borrowed)
        #expect(submitted.chained)
    }

    /// 발행 대기가 지평을 넘는 동안 매 틱 참이고, 기록이 그 단계를 떠나면 거짓이다. 감사 가드와 무관하다.
    @Test func reportPublishOverdueIsReevaluatedEveryTick() async throws {
        let stamp = F.now
        let rig = Self.rig(.valid(Self.record(.returning(.publish), written: stamp)))
        rig.setUsage(nil)
        let controller = rig.controller()
        #expect(try await !Self.tickReport(controller, now: stamp + 180).publishOverdue)
        #expect(try await Self.tickReport(controller, now: stamp + 181).publishOverdue)
        #expect(try await Self.tickReport(controller, now: stamp + 240).publishOverdue)
        #expect(rig.events(BorrowController.Event.returnWaitingPublish).count == 1)
        rig.setRecord(.valid(Self.record(.returning(.publish), written: stamp).revertedToNone(at: stamp + 250)))
        #expect(try await !Self.tickReport(controller, now: stamp + 260).publishOverdue)
    }

    @Test func reportMarksLockBusySkip() async throws {
        let rig = Self.rig(.valid(Self.record(.returning(.writeback))))
        rig.setLockHeld(true)
        let controller = rig.controller()
        let skipped = try await Self.tickReport(controller)
        #expect(skipped.lockBusySkipped)
        #expect(skipped.submitted == nil)
        rig.setLockHeld(false)
        let next = try await Self.tickReport(controller, now: F.now + 30)
        #expect(!next.lockBusySkipped)
        #expect(next.submitted?.intent == .reconcileBorrow(lane: .cc))
    }

    /// 꺼낸 보고는 다시 나오지 않는다.
    @Test func takenReportIsNotTakenTwice() async throws {
        let rig = Self.rig()
        let controller = rig.controller()
        #expect(await controller.takeTickReport() == nil)
        _ = try await Self.tickReport(controller)
        #expect(await controller.takeTickReport() == nil)
    }

    /// 진행 중에 겹쳐 온 틱은 보고를 남기지 않는다. 끝난 틱의 보고만 남는다.
    @Test func overlappingTickLeavesNoReport() async throws {
        let rig = Self.rig(.valid(Self.record(.returning(.writeback))))
        rig.holdSubmissions()
        let controller = rig.controller()
        let first = Task { await controller.tick(now: F.now) }
        let deadline = Date().addingTimeInterval(5)
        while rig.submitted.isEmpty && Date() < deadline { await OffPool.pause(.milliseconds(10)) }
        await controller.tick(now: F.now + 30)
        #expect(await controller.takeTickReport() == nil)
        rig.releaseSubmissions()
        await first.value
        let report = try #require(await controller.takeTickReport())
        #expect(report.submitted?.intent == .reconcileBorrow(lane: .cc))
    }

    /// 배선 없는 틱은 보고를 남기지 않고, 표시 쪽은 상태에서 강등을 읽는다.
    @Test func degradedTickLeavesNoReport() async {
        let controller = BorrowController(unavailable: "menubar_usage_path_missing", audit: InMemoryAuditLog())
        await controller.tick()
        #expect(await controller.takeTickReport() == nil)
        await controller.tick(now: F.now)
        #expect(await controller.takeTickReport() == nil)
        #expect(await controller.state == .wiringUnavailable(reason: "menubar_usage_path_missing"))
    }

    // MARK: 깨어남

    private static func confirmingUsage(_ writtenAt: Int64) -> BorrowUsageSnapshot {
        usage(writtenAt: writtenAt, [("cc", ccOrg, 0.95, 0.3), ("d1", donorOrg, 0.2, 0.2)])
    }

    @Test func wakeResetsTriggerHistory() async {
        let rig = Self.rig()
        let controller = rig.controller()
        rig.setUsage(Self.confirmingUsage(F.now))
        await controller.tick(now: F.now + 1)
        await controller.noteWake()
        rig.setUsage(Self.confirmingUsage(F.now + 60))
        await controller.tick(now: F.now + 61)
        #expect(rig.submitted.isEmpty)
        rig.setUsage(Self.confirmingUsage(F.now + 120))
        await controller.tick(now: F.now + 121)
        #expect(rig.submitted.count == 1)
    }

    // MARK: 탐지 지연

    /// 고정 시드 난수. 시험이 같은 위상 집합을 되풀이한다.
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func uniform(_ upper: Double) -> Double { Double(next() >> 11) / Double(1 << 53) * upper }
    }

    private struct LatencyTrial {
        let latency: Double?
        /// 넘은 뒤의 연속 두 발행이 같은 관측을 실었다.
        let echo: Bool
        /// 넘은 뒤 어느 틱에서 cc 관측이 지평 밖이었다.
        let unknownSample: Bool
    }

    /// 한 번의 위상. 트래커는 60초마다 쓸고 쓸기마다 폭 0–6초가 더해진다. 발행은 60초 간격이고 그 시각까지의
    /// 마지막 쓸기를 싣는다 — 관측→발행 지연은 두 타이머의 상대 위상이라 0–60초에 폭이 더해진 값이다.
    /// 틱은 주기마다 돈다.
    private static func latencyTrial(_ rng: inout SplitMix64, high: Double) async -> LatencyTrial {
        let base = F.now
        let period = Double(PublishSchedule.intervalSeconds)
        let tick = Double(BorrowPolicyConfig.tickPeriodSeconds)
        let publishPhase = rng.uniform(period)
        let lag = rng.uniform(period)
        let sweepPhase = publishPhase - lag
        let tickPhase = rng.uniform(tick)
        let crossing = 10 * period + rng.uniform(period)
        let count = 25
        let sweeps = (0..<count).map { sweepPhase + period * Double($0) + rng.uniform(6) }
        let publishes = (0..<count).map { (publishPhase + period * Double($0)).rounded(.down) }
        let carried: [Int?] = publishes.map { w in sweeps.lastIndex { $0 <= w } }

        let rig = Self.rig()
        let controller = rig.controller()
        let farReset = Double(base + 86_400)
        var unknown = false
        var submittedAt: Double?
        var m = 0
        while true {
            let t = (tickPhase + tick * Double(m)).rounded(.up)
            m += 1
            guard t <= crossing + 600 else { break }
            guard t >= 2 * period, let k = publishes.lastIndex(where: { $0 <= t }), let j = carried[k] else { continue }
            let observed = sweeps[j]
            let u = observed >= crossing ? high : 0.5
            let seen = Double(base) + observed
            func window(_ value: Double) -> BorrowUsageWindow { F.window(value, observed: seen, resets: farReset) }
            rig.setUsage(F.snapshot(writtenAt: base + Int64(publishes[k]), [
                F.row("cc", org: Self.ccOrg, five: window(u), seven: window(0.3)),
                F.row("d1", org: Self.donorOrg, five: window(0.2), seven: window(0.2)),
            ]))
            if t >= crossing, t - observed > 3 * period { unknown = true }
            await controller.tick(now: base + Int64(t))
            if !rig.submitted.isEmpty {
                submittedAt = t
                break
            }
        }
        var echo = false
        if let submittedAt {
            for k in 1..<count where publishes[k] <= submittedAt {
                guard let j = carried[k], sweeps[j] >= crossing, carried[k - 1] == j else { continue }
                echo = true
            }
        }
        return LatencyTrial(latency: submittedAt.map { $0 - crossing }, echo: echo, unknownSample: unknown)
    }

    // 수천 번 틱을 도는 CPU 중심 시험이라, 폭 1 협력 풀(STRICT)을 오래 붙잡아 같은 풀에서 재개를
    // 기다리는 다른 시험을 굶긴다. 그래서 풀 밖에서 돈다.
    @Test(.offPool, arguments: [(0.95, 240.0, UInt64(0x0B0B_0B0B)), (1.0, 180.0, UInt64(0x1A1A_1A1A))])
    func detectionLatencyStaysUnderTargetAcrossPhases(high: Double, target: Double, seed: UInt64) async {
        var rng = SplitMix64(state: seed)
        var trials: [LatencyTrial] = []
        for _ in 0..<1000 { trials.append(await Self.latencyTrial(&rng, high: high)) }
        #expect(trials.allSatisfy { $0.latency != nil })
        let healthy = trials.filter { !$0.echo && !$0.unknownSample }
        let worstHealthy = healthy.compactMap(\.latency).max() ?? .infinity
        let worstAll = trials.compactMap(\.latency).max() ?? .infinity
        print("탐지 지연 u=\(high): 건강한 위상 \(healthy.count)/1000 최대 \(worstHealthy)초, "
              + "메아리 \(trials.filter(\.echo).count) 모르는 표본 \(trials.filter(\.unknownSample).count) "
              + "전체 최대 \(worstAll)초")
        // 메아리와 모르는 표본은 목표에서 뺀다. 그래도 위상 대부분이 건강해야 시험이 비지 않는다.
        #expect(healthy.count >= 900)
        #expect(worstHealthy <= target)
    }
}
