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

    // MARK: 분쟁 감속

    private static let disputed = MutationOutcome.fault(.borrowSlotDisputed(
        BorrowDisputeReport(lane: .cc, phase: .returning(.settle), slot: .lane)))

    /// 같은 기록의 분쟁은 60초부터 배로 늘려 30분에서 멈추고, 그 뒤로도 30분마다 판정한다. 기다리는 틱은
    /// 탐침도 제출도 감사 행도 없다.
    @Test func disputesBackOffDoublingToTheCap() async {
        let rig = Self.rig(.valid(Self.record(.returning(.settle))))
        rig.setOutcome(Self.disputed)
        let controller = rig.controller()
        var at = F.now
        await controller.tick(now: at)
        #expect(rig.submitted.count == 1)
        for (n, gap) in [60, 120, 240, 480, 960, 1800, 1800, 1800].enumerated() {
            await controller.tick(now: at + Int64(gap) - 1)
            #expect(rig.submitted.count == n + 1, "간격 \(gap) 전")
            #expect(rig.events(BorrowController.Event.submitted).count == n + 1)
            at += Int64(gap)
            await controller.tick(now: at)
            #expect(rig.submitted.count == n + 2, "간격 \(gap)")
        }
    }

    /// 기다리는 동안 잠금이 잡혀 있어도 탐침하지 않으므로 잠금 건너뜀이 보고되지 않는다.
    @Test func backedOffTickDoesNotProbeTheLock() async throws {
        let rig = Self.rig(.valid(Self.record(.returning(.settle))))
        rig.setOutcome(Self.disputed)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        rig.setLockHeld(true)
        #expect(try await !Self.tickReport(controller, now: F.now + 30).lockBusySkipped)
        #expect(try await Self.tickReport(controller, now: F.now + 60).lockBusySkipped)
    }

    /// 분쟁이 아닌 결과는 감속을 지워, 다음 분쟁은 다시 60초부터 센다.
    @Test func otherOutcomeClearsTheBackoff() async {
        let rig = Self.rig(.valid(Self.record(.returning(.settle))))
        rig.queueOutcomes([Self.disputed, Self.disputed, .fault(.borrowStepFailed(.recheckMismatch)), Self.disputed])
        let controller = rig.controller()
        await controller.tick(now: F.now)
        await controller.tick(now: F.now + 60)
        await controller.tick(now: F.now + 180)
        #expect(rig.submitted.count == 3)
        await controller.tick(now: F.now + 181)
        #expect(rig.submitted.count == 4)
        await controller.tick(now: F.now + 240)
        #expect(rig.submitted.count == 4)
        await controller.tick(now: F.now + 241)
        #expect(rig.submitted.count == 5)
    }

    /// 레인 CLI 갱신 잠금에 막힌 재주입은 분쟁이 아니라 단계 실패라 감속하지 않고, 기록이 놓이는
    /// `returning/writeback` 에서 다음 틱이 바로 다시 제출한다.
    @Test func lockedReinjectStepFailureIsNotBackedOff() async {
        let rig = Self.rig(.valid(Self.record(.returning(.writeback))))
        rig.setOutcome(.fault(.borrowStepFailed(.step(.other("레인 CLI 갱신 잠금이 쥐어져 있다")))))
        let controller = rig.controller()
        await controller.tick(now: F.now)
        await controller.tick(now: F.now + 1)
        await controller.tick(now: F.now + 2)
        #expect(rig.submitted.count == 3)
        #expect(rig.intents.allSatisfy { $0 == .reconcileBorrow(lane: .cc) })
    }

    /// 기록이 바뀌면 키가 바뀌어 감속이 새 판정을 막지 않는다.
    @Test(arguments: ["written", "phase", "nonce"])
    func recordChangeLiftsTheBackoff(change: String) async {
        let rig = Self.rig(.valid(Self.record(.returning(.settle))))
        rig.setOutcome(Self.disputed)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        switch change {
        case "written": rig.setRecord(.valid(Self.record(.returning(.settle), written: F.now - 50)))
        case "phase": rig.setRecord(.valid(Self.record(.returning(.reinject))))
        default: rig.setRecord(.valid(Self.record(.returning(.settle), nonce: "n2")))
        }
        await controller.tick(now: F.now + 1)
        #expect(rig.submitted.count == 2)
    }

    /// 기록 없는 고아 차용 바인딩의 분쟁도 감속한다.
    @Test func orphanDisputeBacksOff() async {
        let rig = Self.rig(.valid(Self.record(.none)))
        rig.setPool(PoolFile(accounts: [], bindings: [PoolFile.Binding(lane: "cc", slug: "d1", generation: 3)]))
        rig.setOutcome(Self.disputed)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        await controller.tick(now: F.now + 59)
        #expect(rig.submitted.count == 1)
        await controller.tick(now: F.now + 60)
        #expect(rig.submitted.count == 2)
    }

    /// 감속은 메모리에만 있다 — 다시 만든 컨트롤러는 한 번 바로 판정한다.
    @Test func restartedControllerJudgesOnceRightAway() async {
        let rig = Self.rig(.valid(Self.record(.returning(.settle))))
        rig.setOutcome(Self.disputed)
        await rig.controller().tick(now: F.now)
        await rig.controller().tick(now: F.now + 1)
        #expect(rig.submitted.count == 2)
    }

    @Test func backoffIntervals() {
        #expect((1...9).map(BorrowController.backoffSeconds(after:)) == [60, 120, 240, 480, 960, 1800, 1800, 1800, 1800])
        #expect(BorrowController.backoffSeconds(after: 10_000) == 1800)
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

    /// 대화형 교체로 예약 계정 `me` 가 레인 cc 에 묶인 풀.
    private static let reservedPool = PoolFile(
        accounts: [PoolFile.Account(slug: "me", label: "me", credentialService: "svc-me")],
        bindings: [PoolFile.Binding(lane: "cc", slug: "me", generation: 3)])

    /// 트리거와 홈 창은 레인에 묶인 계정의 행에서 온다. cc 계정이 파킹됐으면 cc 행이 꽉 차도 발동하지 않고, 묶인
    /// 계정이 차면 cc 행에 여유가 있어도 그 계정의 창으로 발동한다.
    @Test func triggerFollowsTheAccountBoundToTheLane() async throws {
        let reserved = F.account("me", reserved: true, unattended: .disabled)
        func boundRig(cc: Double, me: Double) -> BorrowControllerRig {
            let rig = Self.rig(accounts: [F.ccAccount, reserved, F.account("d1")])
            rig.setPool(Self.reservedPool)
            rig.setUsage(Self.usage([("cc", Self.ccOrg, cc, 0.3), ("me", "me-org", me, 0.4),
                                     ("d1", Self.donorOrg, 0.2, 0.2)]))
            return rig
        }
        let idle = boundRig(cc: 1.0, me: 0.5)
        await idle.controller().tick(now: F.now)
        #expect(idle.submitted.isEmpty)

        let full = boundRig(cc: 0.2, me: 1.0)
        await full.controller().tick(now: F.now)
        let request = try #require(full.submitted.first)
        guard case .borrow(_, let donor) = request.intent else { Issue.record("차용 의도 기대"); return }
        #expect(donor.id == "d1")
        #expect(donor.homeWindows.fiveHour.utilizationBP == 10_000)
        #expect(donor.homeWindows.sevenDay.utilizationBP == 4000)
    }

    /// 한 발행의 확인 이력은 레인에 든 계정마다 따로 센다. cc 행의 확인 하나와 묶인 계정의 확인 하나가 합쳐져
    /// 발동하지 않는다.
    @Test func confirmationHistoryIsKeptPerAccountInTheLane() async {
        let reserved = F.account("me", reserved: true, unattended: .disabled)
        let rig = Self.rig(accounts: [F.ccAccount, reserved, F.account("d1")])
        let controller = rig.controller()
        rig.setUsage(Self.usage(writtenAt: F.now - 65, [("cc", Self.ccOrg, 0.92, 0.3), ("me", "me-org", 0.2, 0.3),
                                                        ("d1", Self.donorOrg, 0.2, 0.2)]))
        await controller.tick(now: F.now - 60)
        rig.setPool(Self.reservedPool)
        rig.setUsage(Self.usage(writtenAt: F.now - 5, [("cc", Self.ccOrg, 0.2, 0.3), ("me", "me-org", 0.92, 0.3),
                                                       ("d1", Self.donorOrg, 0.2, 0.2)]))
        await controller.tick(now: F.now)
        #expect(rig.submitted.isEmpty)
        #expect(rig.holds.last == BorrowHoldRow(stage: "borrow", reason: "trigger_unconfirmed"))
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
        // 차용 제출 행에는 반환 사유가 없다.
        #expect(submitted.fields["return_reason"] == nil)
        #expect(submitted.fields["forcing_causes"] == nil)
    }

    /// 한도 없는 계정만 남은 판독에서 — 기증자 후보의 5시간 창이 없어도 — 주간 순위로 기증자가 서고, 한도 없는
    /// 홈의 표시가 기증자 인자에 실린다. 한도 없는 홈의 5시간 1.0 은 트리거가 아니다.
    @Test func unlimitedOnlyReadingStillYieldsAWeeklyRankedDonor() async throws {
        let rig = Self.rig(accounts: [F.ccAccount, F.account("d1"), F.account("d2")])
        let seen = Double(F.now - 15)
        rig.setUsage(F.snapshot(writtenAt: F.now - 5, [
            F.row("cc", org: Self.ccOrg, five: F.window(1.0, observed: seen), seven: F.window(0.3, observed: seen),
                  fiveHourUnlimited: true),
            F.row("d1", org: "o1", five: nil, seven: F.window(0.4, observed: seen), fiveHourUnlimited: true),
            F.row("d2", org: "o2", five: F.window(0, observed: seen, resets: seen + 18_000),
                  seven: F.window(0.2, observed: seen), fiveHourUnlimited: true),
        ]))
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(rig.submitted.isEmpty)

        rig.setUsage(F.snapshot(writtenAt: F.now + 55, [
            F.row("cc", org: Self.ccOrg, five: F.window(0, observed: seen + 60), seven: F.window(1.0, observed: seen + 60),
                  fiveHourUnlimited: true),
            F.row("d1", org: "o1", five: nil, seven: F.window(0.4, observed: seen + 60), fiveHourUnlimited: true),
            F.row("d2", org: "o2", five: F.window(0, observed: seen + 60, resets: seen + 18_060),
                  seven: F.window(0.2, observed: seen + 60), fiveHourUnlimited: true),
        ]))
        await controller.tick(now: F.now + 60)
        let request = try #require(rig.submitted.first)
        guard case .borrow(_, let donor) = request.intent else { Issue.record("차용 의도 기대"); return }
        #expect(donor.id == "d2")
        #expect(donor.triggerWindow == .sevenDay)
        #expect(donor.homeFiveHourUnlimited)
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

    /// 체류가 지난 `none` 기록에서 임대 거절로 끝난 차용은 체류를 다시 세우지 않는다 — 기록 시각이 그대로라
    /// 다음 틱이 체류 보류 없이 다음 순위로 제출하고, 거절된 기증자는 재차용 체류 동안 다시 고르지 않는다.
    /// 거절 결과의 제출 행은 그 토큰을 `reason` 으로 싣고, 성공 행에는 `reason` 이 없다.
    @Test func admitRefusalMovesToTheNextCandidateWithoutADwellHold() async throws {
        let written = F.now - BorrowPolicyConfig.dwellSeconds - 100
        let rig = Self.rig(.valid(Self.record(.none, written: written)),
                           accounts: [F.ccAccount, F.account("d1"), F.account("d2")])
        func publish(_ at: Int64) {
            rig.setUsage(Self.usage(writtenAt: at - 5, [("cc", Self.ccOrg, 0.95, 0.3), ("d1", "o1", 0.1, 0.1),
                                                         ("d2", "o2", 0.2, 0.2)]))
        }
        let refused = MutationOutcome.fault(.borrowRefused(.admitRefused))
        rig.queueOutcomes([refused, refused])
        let controller = rig.controller()
        publish(F.now - 60)
        await controller.tick(now: F.now - 60)
        publish(F.now)
        await controller.tick(now: F.now)
        #expect(Self.borrowDonors(rig) == ["d1"])
        publish(F.now + 30)
        await controller.tick(now: F.now + 30)
        #expect(Self.borrowDonors(rig) == ["d1", "d2"])
        #expect(!rig.holds.contains(BorrowHoldRow(stage: "borrow", reason: "trigger_dwell")))

        let lastExcluded = F.now + BorrowPolicyConfig.dwellSeconds - 1
        publish(lastExcluded)
        await controller.tick(now: lastExcluded)
        #expect(Self.borrowDonors(rig) == ["d1", "d2"])
        publish(lastExcluded + 1)
        await controller.tick(now: lastExcluded + 1)
        #expect(Self.borrowDonors(rig) == ["d1", "d2", "d1"])

        let rows = rig.events(BorrowController.Event.submitted)
        #expect(rows.map { $0.fields["reason"] } == [.string("admit_refused"), .string("admit_refused"), nil])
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
        #expect(rig.holds == [BorrowHoldRow(stage: "borrow", reason: "no_candidate",
                                            accounts: ["cc": "not_unattended", "d1": "lease_table_undecidable"])])
    }

    // MARK: 실측 인벤토리 재현

    /// 실측 인벤토리의 (id, 5시간, 주간). 순위는 u7, u5, u2, u1, u6, u3, u4 다.
    private static let reproAccounts: [(String, Double, Double)] = [
        ("u1", 0.07, 0.76), ("u2", 0.34, 0.70), ("u3", 0, 0.80), ("u4", 0, 0.85),
        ("u5", 0.05, 0.63), ("u6", 0.01, 0.78), ("u7", 0.6, 0.38),
    ]

    /// 앞 세 순위(u7·u5·u2)는 임대 표에 걸리고 디렉터리도 쓰이는 중이다.
    private static func reproRig() -> BorrowControllerRig {
        let rig = Self.rig(accounts: [F.ccAccount] + reproAccounts.map { F.account($0.0) })
        for id in ["u2", "u5", "u7"] {
            rig.refuseAdmit(id)
            rig.setCensus("/acct/\(id)", .live(resolvedPath: "/acct/\(id)",
                                               counted: DirUsage(bySpelling: [.defaulted: [7]])))
        }
        return rig
    }

    /// cc 주간 0.90 인 발행 하나. cc 주간 리셋만 받은 값이다.
    private static func reproUsage(writtenAt: Int64, ccWeeklyReset: Double) -> BorrowUsageSnapshot {
        let seen = Double(writtenAt - 10)
        let weekReset = Double(F.now + 3 * 86_400)
        let cc = F.row("cc", org: ccOrg, five: F.window(0.2, observed: seen),
                       seven: F.window(0.90, observed: seen, resets: ccWeeklyReset))
        return F.snapshot(writtenAt: writtenAt, [cc] + reproAccounts.map { id, five, seven in
            F.row(id, org: "org-\(id)", five: F.window(five, observed: seen),
                  seven: F.window(seven, observed: seen, resets: weekReset))
        })
    }

    /// 두 발행에 걸쳐 cc 주간 리셋이 0.255초 흔들렸다. 대화형 세션은 없다.
    private static func runRepro(_ rig: BorrowControllerRig) async {
        let controller = rig.controller()
        let weekly = Double(F.now + 3 * 86_400) + 0.412
        rig.setUsage(reproUsage(writtenAt: F.now - 65, ccWeeklyReset: weekly))
        await controller.tick(now: F.now - 60)
        rig.setUsage(reproUsage(writtenAt: F.now - 5, ccWeeklyReset: weekly + 0.255))
        await controller.tick(now: F.now)
    }

    @Test func measuredInventoryBorrowsFirstLeaseFreeDonor() async throws {
        let rig = Self.reproRig()
        await Self.runRepro(rig)
        #expect(Self.borrowDonors(rig) == ["u1"])
        let request = try #require(rig.submitted.first)
        guard case .borrow(_, let donor) = request.intent else { Issue.record("차용 의도 기대"); return }
        #expect(donor.triggerWindow == .sevenDay)
        #expect(rig.submittedTiers == ["lease_free"])
    }

    @Test func measuredInventoryFallsToNextWhenFirstLeaseFreeIsRefused() async {
        let rig = Self.reproRig()
        rig.refuseAdmit("u1")
        await Self.runRepro(rig)
        #expect(Self.borrowDonors(rig) == ["u6"])
    }

    // MARK: 묵은 grant 단

    /// 임대 없는 계정이 없어 d1 만 남은 판독. d1 은 grant 를 쥐고 있다.
    private static func agedGrantRig(writtenAt: Int64) -> BorrowControllerRig {
        let rig = Self.rig()
        rig.grantLease("d1", writtenAt: writtenAt)
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        return rig
    }

    @Test func agedGrantDonorIsBorrowedOnSecondTier() async throws {
        let rig = Self.agedGrantRig(writtenAt: F.now - 301)
        await rig.controller().tick(now: F.now)
        let request = try #require(rig.submitted.first)
        guard case .borrow(_, let donor) = request.intent else { Issue.record("차용 의도 기대"); return }
        #expect(donor.id == "d1")
        #expect(donor.toleratedGrantsWrittenBy == F.now - BorrowPolicyConfig.leaseGrantMinAgeSeconds)
        #expect(donor.toleratedGrantHolders == [BorrowGroupMember(id: "d1", configDir: "/acct/d1")])
        #expect(rig.submittedTiers == ["aged_grants"])
    }

    @Test func leaseFreeDonorCarriesNoToleratedGrants() async throws {
        let rig = Self.rig()
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        await rig.controller().tick(now: F.now)
        guard case .borrow(_, let donor)? = rig.intents.first else { Issue.record("차용 의도 기대"); return }
        #expect(donor.toleratedGrantsWrittenBy == nil && donor.toleratedGrantHolders.isEmpty)
        #expect(rig.submittedTiers == ["lease_free"])
    }

    @Test func youngGrantLeavesNoCandidate() async {
        let rig = Self.agedGrantRig(writtenAt: F.now - 299)
        await rig.controller().tick(now: F.now)
        #expect(rig.submitted.isEmpty)
        #expect(rig.holds == [BorrowHoldRow(stage: "borrow", reason: "no_candidate",
                                            accounts: ["cc": "not_unattended", "d1": "lease_grant_young"])])
    }

    /// grant 가 인벤토리와 다른 디렉터리를 가리키면 2단은 받지 않는다. 기증자 디렉터리가 idle 이라 공유 단도
    /// 받지 않는다 — 구성원 디렉터리가 쓰이는 중인 경우는 공유 단이 고른다(`BorrowControllerTests.Share`).
    @Test func grantOutsideTheInventoryDirectoryLeavesNoCandidate() async {
        let rig = Self.agedGrantRig(writtenAt: F.now - 301)
        rig.grantLease("d1", writtenAt: F.now - 301, configDir: "/acct/elsewhere")
        await rig.controller().tick(now: F.now)
        #expect(rig.submitted.isEmpty)
        #expect(rig.holds == [BorrowHoldRow(stage: "borrow", reason: "no_candidate",
                                            accounts: ["cc": "not_unattended", "d1": "lease_member_busy"])])
    }

    // MARK: 보류 행

    /// cc 가 포화했고 후보가 모두 걸린 판독. `a` 는 5시간, `b` 는 주간 하한에 걸린다.
    private static func noCandidateUsage(writtenAt: Int64, cc: Double = 1.0, aFive: Double = 0.75)
        -> BorrowUsageSnapshot {
        usage(writtenAt: writtenAt, [("cc", ccOrg, cc, 0.3), ("a", "oa", aFive, 0.1), ("b", "ob", 0.1, 0.96),
                                     ("c", "oc", 0.1, 0.1), ("d", "od", 0.2, 0.2)])
    }

    private static func noCandidateRig() -> BorrowControllerRig {
        let rig = Self.rig(accounts: [F.ccAccount] + ["a", "b", "c", "d"].map { F.account($0) })
        rig.refuseAdmit("c")
        rig.setCensus("/acct/d", F.undeterminable("/acct/d", [F.process(.environmentDenied(uid: 502))]))
        return rig
    }

    private static let noCandidateAccounts = ["cc": "not_unattended", "a": "five_hour_floor", "b": "seven_day_floor",
                                              "c": "lease_wait", "d": "census_undeterminable"]

    @Test func noCandidateWritesOneRowPerEpisode() async {
        let rig = Self.noCandidateRig()
        let controller = rig.controller()
        rig.setUsage(Self.noCandidateUsage(writtenAt: F.now - 5))
        await controller.tick(now: F.now)
        let first = BorrowHoldRow(stage: "borrow", reason: "no_candidate", accounts: Self.noCandidateAccounts,
                                  censusCauses: ["environment_denied"])
        #expect(rig.holds == [first])
        #expect(rig.submitted.isEmpty)

        // 같은 상태의 다음 발행은 행을 쓰지 않는다. 센서스 원인만 바뀌어도 쓰지 않는다.
        rig.setUsage(Self.noCandidateUsage(writtenAt: F.now + 55))
        await controller.tick(now: F.now + 60)
        rig.setCensus("/acct/d", F.undeterminable("/acct/d", [.queryNonexistent]))
        rig.setUsage(Self.noCandidateUsage(writtenAt: F.now + 115))
        await controller.tick(now: F.now + 120)
        #expect(rig.holds == [first])

        // 토큰 하나가 바뀌면 새 행이다.
        rig.refuseAdmit("a")
        rig.setUsage(Self.noCandidateUsage(writtenAt: F.now + 175, aFive: 0.1))
        await controller.tick(now: F.now + 180)
        var changed = Self.noCandidateAccounts
        changed["a"] = "lease_wait"
        let second = BorrowHoldRow(stage: "borrow", reason: "no_candidate", accounts: changed,
                                   censusCauses: ["query_nonexistent"])
        #expect(rig.holds == [first, second])

        // cc 가 홈 확인 문턱 아래로 내려갔다 다시 오르면 같은 서명도 새 행이다.
        rig.setUsage(Self.noCandidateUsage(writtenAt: F.now + 235, cc: 0.5, aFive: 0.1))
        await controller.tick(now: F.now + 240)
        #expect(rig.holds == [first, second])
        rig.setUsage(Self.noCandidateUsage(writtenAt: F.now + 295, aFive: 0.1))
        await controller.tick(now: F.now + 300)
        #expect(rig.holds == [first, second, second])
        #expect(rig.submitted.isEmpty)
    }

    /// 어떤 제출 뒤에도 보류 에피소드가 끝나 같은 서명을 다시 쓴다.
    @Test func submissionEndsHoldEpisode() async {
        let rig = Self.noCandidateRig()
        let controller = rig.controller()
        rig.setUsage(Self.noCandidateUsage(writtenAt: F.now - 5))
        await controller.tick(now: F.now)
        // a 가 하한 아래로 내려와 차용한다.
        rig.setUsage(Self.noCandidateUsage(writtenAt: F.now + 55, aFive: 0.1))
        await controller.tick(now: F.now + 60)
        #expect(Self.borrowDonors(rig) == ["a"])
        rig.setUsage(Self.noCandidateUsage(writtenAt: F.now + 115))
        await controller.tick(now: F.now + 120)
        #expect(rig.holds.count == 2)
        #expect(rig.holds.allSatisfy { $0.accounts == Self.noCandidateAccounts })
    }

    @Test func waitedGroupIsLeaseWaitAndOwnGroupIsExcluded() async {
        let rig = Self.rig(accounts: [F.ccAccount, F.account("a"), F.account("b")])
        rig.setWaits([BorrowLiveWait(account: "b", configDir: nil)])
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("a", Self.ccOrg, 0.1, 0.1), ("b", "waited", 0.1, 0.1)]))
        await rig.controller().tick(now: F.now)
        #expect(rig.submitted.isEmpty)
        #expect(rig.holds == [BorrowHoldRow(stage: "borrow", reason: "no_candidate",
                                            accounts: ["cc": "not_unattended", "a": "excluded_group",
                                                       "b": "lease_wait"])])
    }

    /// 판독을 모르는 동안 한 행이고, cc 행이 돌아왔다가 다시 모르면 새 행이다.
    @Test func usageUnknownEpisode() async {
        let rig = Self.rig()
        let controller = rig.controller()
        rig.setUsage(nil)
        await controller.tick(now: F.now)
        await controller.tick(now: F.now + 30)
        // 파일은 있으나 cc 행이 없다.
        rig.setUsage(Self.usage(writtenAt: F.now + 55, [("d1", Self.donorOrg, 0.2, 0.2)]))
        await controller.tick(now: F.now + 60)
        let unknown = BorrowHoldRow(stage: "borrow", reason: "usage_unknown")
        #expect(rig.holds == [unknown])
        rig.setUsage(Self.usage(writtenAt: F.now + 85, [("cc", Self.ccOrg, 0.5, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        await controller.tick(now: F.now + 90)
        #expect(rig.holds == [unknown])
        rig.setUsage(nil)
        await controller.tick(now: F.now + 120)
        #expect(rig.holds == [unknown, unknown])
        #expect(rig.submitted.isEmpty)
    }

    /// 한 발행만 홈 확인 문턱 이상이면 확인이 아직 서지 않았다.
    @Test func singlePublicationAboveConfirmIsUnconfirmed() async {
        let rig = Self.rig()
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 0.92, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        await rig.controller().tick(now: F.now)
        #expect(rig.submitted.isEmpty)
        #expect(rig.holds == [BorrowHoldRow(stage: "borrow", reason: "trigger_unconfirmed")])
    }

    /// `none` 기록 뒤 체류 안에서 확인된 트리거는 체류에 막힌다.
    @Test func confirmedTriggerInsideDwellIsHeld() async {
        let rig = Self.rig(.valid(Self.record(.none, written: F.now - 100)))
        let controller = rig.controller()
        rig.setUsage(Self.confirmingUsage(F.now - 65))
        await controller.tick(now: F.now - 60)
        rig.setUsage(Self.confirmingUsage(F.now - 5))
        await controller.tick(now: F.now)
        #expect(rig.submitted.isEmpty)
        #expect(rig.holds.last == BorrowHoldRow(stage: "borrow", reason: "trigger_dwell"))
    }

    /// 트리거가 섰는데 레인 잠금이 잡혀 있다. 잠금 탐침 도우미가 아니라 차용 판단이 쓴다.
    @Test func lockBusyAfterTriggerIsHeld() async {
        let rig = Self.rig()
        rig.setLockHeld(true)
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        let controller = rig.controller()
        await controller.tick(now: F.now)
        await controller.tick(now: F.now + 30)
        #expect(rig.submitted.isEmpty)
        #expect(rig.holds == [BorrowHoldRow(stage: "borrow", reason: "lock_busy")])
    }

    @Test(arguments: ["flag", "interlock"])
    func closedGateWritesNoHold(cause: String) async {
        let rig = Self.rig()
        if cause == "flag" { rig.setEnabled(false) } else { rig.setInventory([F.account("cc"), F.account("d1")]) }
        let controller = rig.controller()
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        rig.setLockHeld(true)
        await controller.tick(now: F.now)
        rig.setUsage(nil)
        await controller.tick(now: F.now + 30)
        #expect(rig.holds.isEmpty)
    }

    /// 체인 표지 아래 판독을 모르면 체인 단계의 행이다.
    @Test func chainMarkerWithUnknownUsageIsChainHold() async {
        let rig = Self.steadyRig(home: Self.pendingFive, donorFive: 1.0)
        rig.setOutcome(Self.returnStarted)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(await controller.chainMarker != nil)
        rig.setRecord(.valid(Self.record(.borrowed(.steady)).revertedToNone(at: F.now + 60)))
        rig.setUsage(nil)
        await controller.tick(now: F.now + 61)
        #expect(rig.holds == [BorrowHoldRow(stage: "chain", reason: "usage_unknown")])
    }

    /// 차용 중 체인 탐색이 비면 체인 단계의 후보 없음이다. 지금 기증자는 행에 없다. 강제가 풀린 틱이나 기록이
    /// 바뀐 틱 뒤에는 같은 서명도 다시 쓴다.
    @Test func steadyChainSearchWithoutCandidateIsChainHold() async {
        let rig = Self.steadyRig(home: Self.pendingFive, donorFive: 1.0, accounts: [F.ccAccount, F.account("d1")])
        let controller = rig.controller()
        await controller.tick(now: F.now)
        let row = BorrowHoldRow(stage: "chain", reason: "no_candidate", accounts: ["cc": "not_unattended"])
        #expect(rig.holds == [row])
        await controller.tick(now: F.now + 30)
        #expect(rig.holds == [row])

        // 강제가 풀렸다가 다시 선다.
        rig.setUsage(Self.usage(writtenAt: F.now + 55, [("cc", Self.donorOrg, 0.3, 0.3),
                                                        ("d1", Self.donorOrg, 0.2, 0.3)]))
        await controller.tick(now: F.now + 60)
        rig.setUsage(Self.usage(writtenAt: F.now + 85, [("cc", Self.donorOrg, 0.3, 0.3),
                                                        ("d1", Self.donorOrg, 1.0, 0.3)]))
        await controller.tick(now: F.now + 90)
        #expect(rig.holds == [row, row])

        // 기록이 바뀌었다.
        rig.setRecord(.valid(Self.record(.borrowed(.steady), since: F.now - 4000, home: Self.pendingFive, nonce: "n2")))
        await controller.tick(now: F.now + 120)
        #expect(rig.holds == [row, row, row])
        #expect(rig.submitted.isEmpty)
    }

    // MARK: 반환의 발행 단계

    /// 도장과 같은 초의 발행은 cc 행이 홈 조직이어도 제출하지 않고, 도장 뒤의 발행은 기증자 조직이어도 제출한다.
    @Test func publishStepSubmitsOnlyWhenWitnessed() async {
        let stamp = F.now - 30
        let rig = Self.rig(.valid(Self.record(.returning(.publish), written: stamp)))
        let controller = rig.controller()
        rig.setUsage(Self.usage(writtenAt: stamp, [("cc", Self.homeOrg, 0.2, 0.2)]))
        await controller.tick(now: F.now)
        #expect(rig.submitted.isEmpty)
        rig.setUsage(Self.usage(writtenAt: stamp + 1, [("cc", Self.donorOrg, 0.2, 0.2)]))
        await controller.tick(now: F.now + 1)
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

    /// 홈의 최신 5시간 사용률(%). 정하지 않으면 리셋이 남은 기록(`pendingFive`)은 아직 안 빈 95, 그 밖에는 20 이다.
    private static func homeSessionPercent(_ given: Double?, home: BorrowHomeWindows) -> Double {
        given ?? (home == pendingFive ? 95 : 20)
    }

    private static func steadyRig(home: BorrowHomeWindows, since: Int64 = F.now - 4000, donorFive: Double = 0.2,
                                  trigger: BorrowTriggerWindow = .fiveHour,
                                  accounts: [InventoryAccount] = [F.ccAccount, F.account("d1"), F.account("d2")],
                                  homeSession: Double? = nil) -> BorrowControllerRig {
        let rig = Self.rig(.valid(Self.record(.borrowed(.steady), since: since, trigger: trigger, home: home)),
                           accounts: accounts)
        rig.setUsage(Self.usage([("cc", Self.donorOrg, 0.3, 0.3), ("d1", Self.donorOrg, donorFive, 0.3),
                                 ("d2", "other-org", 0.1, 0.1)]))
        rig.setCollection([F.homeObservation(org: Self.homeUUID, session: homeSessionPercent(homeSession, home: home),
                                             weekly: 40, observed: F.now - 60)])
        return rig
    }

    @Test func steadyReturnsWhenReturnConditionsHold() async {
        let rig = Self.steadyRig(home: Self.passedFive)
        await rig.controller().tick(now: F.now)
        #expect(rig.intents == [.unborrow(lane: .cc)])
        let row = rig.events(BorrowController.Event.submitted).first
        #expect(row?.fields["return_reason"] == .string("conditions"))
        #expect(row?.fields["forcing_causes"] == nil)
        #expect(row?.fields["return_basis"] == nil)
    }

    /// 기록된 리셋 전이라도 홈의 최신 사용률이 하한 미만이면 체류를 채운 차용은 반환하고, 행에 그 근거를 싣는다.
    @Test func steadyReturnsOnHomeUsageBeforeReset() async {
        let rig = Self.steadyRig(home: Self.pendingFive, homeSession: 20)
        await rig.controller().tick(now: F.now)
        #expect(rig.intents == [.unborrow(lane: .cc)])
        let row = rig.events(BorrowController.Event.submitted).first
        #expect(row?.fields["return_reason"] == .string("conditions"))
        #expect(row?.fields["return_basis"] == .string("home_usage"))
        #expect(row?.fields["forcing_causes"] == nil)
    }

    /// 리셋 전에 홈 관측이 없거나 생존 한계를 넘겼으면 체류를 채워도 유지한다.
    @Test(arguments: [nil, Int64(1801)])
    func steadyHoldsBeforeResetWithoutFreshHomeObservation(age: Int64?) async {
        let rig = Self.steadyRig(home: Self.pendingFive)
        rig.setCollection(age.map {
            [F.homeObservation(org: Self.homeUUID, session: 20, weekly: 40, observed: F.now - $0)]
        } ?? [])
        await rig.controller().tick(now: F.now)
        #expect(rig.submitted.isEmpty)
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
        // 경보 강제의 이른 반환은 남고, 반환 행이 그 사유와 원인을 싣는다.
        let row = rig.events(BorrowController.Event.submitted).first
        #expect(row?.fields["return_reason"] == .string("forced"))
        #expect(row?.fields["forcing_causes"] == .array([.string("saturated")]))
        #expect(row?.fields["return_basis"] == nil)
    }

    /// 체류 전에 기증자가 포화면, 리셋 전이라도 홈이 비었을 때 체인 후보(d2)가 있어도 홈으로 반환한다.
    @Test func forcedWithRecoveredHomeReturnsWithoutChain() async {
        let rig = Self.steadyRig(home: Self.pendingFive, since: F.now - 100, donorFive: 1.0, homeSession: 20)
        rig.setOutcome(Self.returnStarted)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(rig.intents == [.unborrow(lane: .cc)])
        #expect(await controller.chainMarker == nil)
        let row = rig.events(BorrowController.Event.submitted).first
        #expect(row?.fields["return_reason"] == .string("forced"))
        #expect(row?.fields["forcing_causes"] == .array([.string("saturated")]))
        #expect(row?.fields["return_basis"] == .string("home_usage"))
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

    // MARK: 멈춘 세션의 보호

    private static func held(_ id: String) -> BorrowHaltHold {
        BorrowHaltHold(account: id, configDir: "/acct/\(id)")
    }

    /// cc 가 포화되고 d1 이 1순위, d2 가 2순위인 새 차용 rig.
    private static func heldRig() -> BorrowControllerRig {
        let rig = Self.rig(accounts: [F.ccAccount, F.account("d1"), F.account("d2")])
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", "o1", 0.1, 0.1), ("d2", "o2", 0.2, 0.2)]))
        return rig
    }

    /// 새 차용 틱은 멈춘 세션이 묶인 그룹을 맨 뒤로 밀어 다른 기증자를 고른다.
    @Test func newBorrowSkipsHeldGroupForNextDonor() async {
        let rig = Self.heldRig()
        rig.setHaltHolds([[Self.held("d1")]])
        await rig.controller().tick(now: F.now)
        #expect(Self.borrowDonors(rig) == ["d2"])
    }

    /// 보호 판독이 `nil` 이면 보호 없이 지금처럼 고른다.
    @Test func unreadableHaltHoldsBorrowAsBefore() async {
        let rig = Self.heldRig()
        rig.setHaltHolds([nil])
        await rig.controller().tick(now: F.now)
        #expect(Self.borrowDonors(rig) == ["d1"])
    }

    /// 선택 앞의 판독에 없던 보호가 선택 뒤의 재판독에 나타나 고른 후보의 그룹을 가리키면, 새 보호 집합으로 다시
    /// 고른 후보를 쓴다 — 쓰는 쪽이 보호 기록을 쓰고 임대를 반납한 틈이 선택 중에 지나간 경우다.
    @Test func protectionAppearingDuringSelectionReselects() async {
        let rig = Self.heldRig()
        rig.setHaltHolds([[], [Self.held("d1")]])
        await rig.controller().tick(now: F.now)
        #expect(Self.borrowDonors(rig) == ["d2"])
        #expect(rig.haltHoldReadCount == 2)
    }

    /// 재판독이 처음과 같은 보호를 보이면 다시 고르지 않는다 — 보호받는 후보밖에 없을 때 그 후보를 그대로 쓴다.
    @Test func unchangedProtectionKeepsTheFirstSelection() async {
        let rig = Self.rig(accounts: [F.ccAccount, F.account("d1")])
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", "o1", 0.1, 0.1)]))
        rig.setHaltHolds([[Self.held("d1")]])
        await rig.controller().tick(now: F.now)
        #expect(Self.borrowDonors(rig) == ["d1"])
        #expect(rig.haltHoldReadCount == 2)
    }

    /// 기증자 그룹을 지명한 대기가 체류 뒤 체인 반환을 낸다. 체인 탐색은 후보가 있는지만 묻고, 순위는 이어지는
    /// 새 차용 틱에서 보인다 — 여유가 더 큰 보호받는 d3 보다 보호받지 않는 d2 를 고른다.
    @Test func chainAfterWaitPrefersUnheldCandidateOnNextBorrow() async {
        let accounts = [F.ccAccount, F.account("d1"), F.account("d2"), F.account("d3")]
        let rig = Self.rig(.valid(Self.record(.borrowed(.steady), home: Self.pendingFive)), accounts: accounts)
        rig.setUsage(Self.usage([("cc", Self.donorOrg, 0.3, 0.3), ("d1", Self.donorOrg, 0.2, 0.3),
                                 ("d2", "o2", 0.2, 0.2), ("d3", "o3", 0.1, 0.1)]))
        rig.setCollection([F.homeObservation(org: Self.homeUUID, session: 95, weekly: 40, observed: F.now - 60)])
        rig.setWaits([BorrowLiveWait(account: "d1", configDir: nil)])
        rig.setHaltHolds([[Self.held("d3")]])
        rig.setOutcome(Self.returnStarted)
        let controller = rig.controller()
        await controller.tick(now: F.now)
        #expect(rig.intents == [.unborrow(lane: .cc)])
        #expect(await controller.chainMarker != nil)

        rig.setRecord(.valid(Self.record(.borrowed(.steady)).revertedToNone(at: F.now + 60)))
        rig.setUsage(Self.usage(writtenAt: F.now + 55, [("cc", Self.homeOrg, 0.3, 0.3), ("d1", Self.donorOrg, 0.2, 0.3),
                                                        ("d2", "o2", 0.2, 0.2), ("d3", "o3", 0.1, 0.1)]))
        await controller.tick(now: F.now + 61)
        #expect(Self.borrowDonors(rig) == ["d2"])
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

    /// 제출하지 않는 단계에서도 기증자 행의 5시간 판독을 싣는다. 발행 단계의 도장은 사용량 발행(`F.now - 5`) 뒤다.
    @Test(arguments: [Self.record(.intent(.park), written: F.now - 1),
                      Self.record(.borrowed(.settle), notBefore: F.now + 10),
                      Self.record(.returning(.settle), notBefore: F.now + 10),
                      Self.record(.returning(.publish), written: F.now - 1)])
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

    /// 홈이 5시간 한도 없음으로 기록된 차용은 5시간 리셋을 버리고 주간 리셋을 쓴다 — 트리거 창이 5시간이어도 같다.
    @Test(arguments: [BorrowTriggerWindow.fiveHour, .sevenDay, .manual, .rejected])
    func reportHomeResetUsesWeeklyWhenHomeIsFiveHourUnlimited(_ trigger: BorrowTriggerWindow) async throws {
        let home = BorrowHomeWindows(fiveHour: BorrowWindowReading(utilizationBP: 0, resetsAtEpoch: F.now + 400),
                                     sevenDay: BorrowWindowReading(utilizationBP: 5000, resetsAtEpoch: F.now + 9000))
        var record = Self.record(.intent(.park), written: F.now - 1, trigger: trigger, home: home)
        record.homeFiveHourUnlimited = true
        let rig = Self.rig(.valid(record))
        let report = try await Self.tickReport(rig.controller())
        #expect(report.homeResetsAtEpoch == F.now + 9000)
        #expect(report.homeResetWindow == .sevenDay)
    }

    /// 주간 리셋을 모르면 한도 없는 홈의 기록은 재개 시각이 없다 — 5시간 리셋으로 돌아가지 않는다.
    @Test func reportHomeResetIsNilWhenUnlimitedHomeLacksWeeklyReset() async throws {
        let home = BorrowHomeWindows(fiveHour: BorrowWindowReading(utilizationBP: 0, resetsAtEpoch: F.now + 400),
                                     sevenDay: .unknown)
        var record = Self.record(.intent(.park), written: F.now - 1, trigger: .fiveHour, home: home)
        record.homeFiveHourUnlimited = true
        let rig = Self.rig(.valid(record))
        let report = try await Self.tickReport(rig.controller())
        #expect(report.homeResetsAtEpoch == nil && report.homeResetWindow == nil)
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

    /// 진행 단계의 기록이 600초를 넘게 바뀌지 않으면 매 틱 참이다. 발행 대기와 차용 중은 정체가 아니다.
    @Test func reportStalledFollowsRecordAge() async throws {
        let stamp = F.now
        let rig = Self.rig(.valid(Self.record(.intent(.inject), written: stamp)))
        rig.setOutcome(Self.disputed)
        let controller = rig.controller()
        #expect(try await !Self.tickReport(controller, now: stamp + 600).stalled)
        #expect(try await Self.tickReport(controller, now: stamp + 601).stalled)
        rig.setRecord(.valid(Self.record(.returning(.publish), written: stamp)))
        #expect(try await !Self.tickReport(controller, now: stamp + 9_000).stalled)
        rig.setRecord(.valid(Self.record(.borrowed(.steady), written: stamp)))
        #expect(try await !Self.tickReport(controller, now: stamp + 9_000).stalled)
        rig.setRecord(.corrupt)
        #expect(try await !Self.tickReport(controller, now: stamp + 9_000).stalled)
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
    /// 틱은 주기마다 돈다. 같은 창 인스턴스의 리셋 시각은 발행마다 ±1초 안에서 흔들린다 — 흔들림은 따로 난수를
    /// 써서 위상 집합을 바꾸지 않는다.
    private static func latencyTrial(_ rng: inout SplitMix64, jitter: inout SplitMix64,
                                     high: Double) async -> LatencyTrial {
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
        let resetJitter = (0..<count).map { _ in jitter.uniform(2) - 1 }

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
            func window(_ value: Double) -> BorrowUsageWindow {
                F.window(value, observed: seen, resets: farReset + resetJitter[k])
            }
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
        var jitter = SplitMix64(state: ~seed)
        var trials: [LatencyTrial] = []
        for _ in 0..<1000 { trials.append(await Self.latencyTrial(&rng, jitter: &jitter, high: high)) }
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

// MARK: - 보고 제출기

extension BorrowControllerTests {
    private static let stateUnknown = MutationFault.rollbackFailedStateUnknown(
        RollbackFailure(lane: .cc, stage: "restore", cause: .other("injected")))

    private func vault() throws -> URL {
        let vault = testTemporaryRoot.appendingPathComponent("cc-lane-borrow-report-\(UUID().uuidString)",
                                                            isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        trash.track(vault)
        return vault
    }

    /// 차용 메커니즘만 각본대로 도는 실제 조정자.
    private func scriptedCoordinator(vault: URL, borrow: FakeMutationMechanism, debounce: Duration = .zero,
                                     now: @escaping @Sendable () -> Date = Date.init) throws -> MutationCoordinator {
        MutationCoordinator(vaultDirectory: vault, laneLock: try LaneLock(vaultDirectory: vault),
                            mechanism: FakeMutationMechanism(), childSpawner: NoopChildSpawner(),
                            audit: InMemoryAuditLog(), sidecarWriter: InMemoryAtomicWriter(),
                            config: CoordinatorConfig(debounceWindow: debounce), now: now,
                            borrow: makeBorrowWiring(mechanism: borrow, store: InMemoryBorrowRecordStore(), root: vault))
    }

    /// 조정자에 주입하는 수동 벽시계. 디바운스 판정을 러너의 속도와 떼어 놓는다.
    private final class ManualDate: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_700_000_000)

        var now: Date { lock.lock(); defer { lock.unlock() }; return current }
        func advance(seconds: TimeInterval) { lock.lock(); current += seconds; lock.unlock() }
    }

    /// 가짜 한 벌의 배선에서 제출 자리만 보고 제출기로 바꾼다.
    private static func controller(_ rig: BorrowControllerRig, submitter: GateReportingSubmitter) -> BorrowController {
        let w = rig.wiring()
        return BorrowController(wiring: BorrowControllerWiring(
            usage: w.usage, inventory: w.inventory, flag: w.flag, records: w.records, pool: w.pool,
            collection: w.collection, census: w.census, leases: w.leases, homeOrg: w.homeOrg, lock: w.lock,
            submitter: submitter, audit: w.audit, clock: w.clock))
    }

    private static func latchedNotices(_ sink: RecordingNoticeSink) -> Int {
        sink.count { if case .latched = $0 { return true } else { return false } }
    }

    private static func incident(_ gate: SafeIdleGate) -> LatchIncident? {
        if case .engaged(let incident, _, _) = gate.state { return incident }
        return nil
    }

    /// 래치 류 결과는 틱마다 한 번 보고되고, 연속 두 결함은 사건을 바꿔 단다. 성공 결과는 래치도 알림도 내지
    /// 않는다.
    @Test func reportingSubmitterLatchesOncePerOutcome() async throws {
        let vault = try vault()
        let paths = SchedulerPaths(vaultRoot: vault)
        try paths.ensureDirectory()
        let io = ManualLatchIO()
        let sink = RecordingNoticeSink()
        let gateAudit = InMemoryAuditLog()
        let gate = SafeIdleGate.load(store: SafeIdleLatchStore(paths: paths), audit: gateAudit,
                                     notices: NoticeGate(sink: sink), now: Date.init, io: io)
        let borrow = makeBorrowFakeMechanism()
        borrow.configure { $0.applyError = Self.stateUnknown }
        let coordinator = try scriptedCoordinator(vault: vault, borrow: borrow)
        let rig = Self.rig(.valid(Self.record(.returning(.writeback))))
        let controller = Self.controller(rig, submitter: GateReportingSubmitter(coordinator: coordinator, gate: gate))

        await controller.tick(now: F.now)
        io.drain()
        #expect(await controller.takeTickReport()?.submitted?.outcome == .fault(Self.stateUnknown))
        #expect(Self.latchedNotices(sink) == 1)
        let first = try #require(Self.incident(gate))
        #expect(first.kind == .rollbackStateUnknown)
        let firstRow = try #require(gateAudit.last(event: "scheduler_safe_idle_latched"))
        #expect(firstRow.fields["reported_by"] == .string("scheduler"))
        #expect(firstRow.fields["replaced_incident"] == nil)

        await controller.tick(now: F.now + 30)
        io.drain()
        #expect(Self.latchedNotices(sink) == 2)
        let second = try #require(Self.incident(gate))
        #expect(second.id != first.id)
        #expect(second.kind == .rollbackStateUnknown)
        let secondRow = try #require(gateAudit.last(event: "scheduler_safe_idle_latched"))
        #expect(secondRow.fields["replaced_incident"] == .string(first.id.uuidString))
        #expect(secondRow.fields["reported_by"] == .string("scheduler"))

        borrow.configure { $0.applyError = nil }
        await controller.tick(now: F.now + 60)
        io.drain()
        guard case .borrowTransitioned? = await controller.takeTickReport()?.submitted?.outcome else {
            Issue.record("성공 결과의 틱이 아니다"); return
        }
        #expect(Self.latchedNotices(sink) == 2)
        #expect(Self.incident(gate)?.id == second.id)
        #expect(borrow.read { $0.applyCount } == 3)
    }

    /// 게이트가 없으면 결과를 그대로 돌려주고 아무것도 보고하지 않는다.
    @Test func reportingSubmitterWithoutGateOnlyPassesOutcome() async throws {
        let vault = try vault()
        let borrow = makeBorrowFakeMechanism()
        borrow.configure { $0.applyError = Self.stateUnknown }
        let coordinator = try scriptedCoordinator(vault: vault, borrow: borrow)
        let rig = Self.rig(.valid(Self.record(.returning(.writeback))))
        let controller = Self.controller(rig, submitter: GateReportingSubmitter(coordinator: coordinator, gate: nil))
        await controller.tick(now: F.now)
        #expect(await controller.takeTickReport()?.submitted?.outcome == .fault(Self.stateUnknown))
        #expect(rig.audit.last(event: "scheduler_safe_idle_latched") == nil)
        #expect(!FileManager.default.fileExists(atPath: SchedulerPaths(vaultRoot: vault).directory.path))
    }

    private static func reconcile() -> MutationRequest {
        MutationRequest(intent: .reconcileBorrow(lane: .cc), precondition: .none, actor: .scheduler,
                        coalescingKey: .reconcileBorrow(.cc))
    }

    /// 디바운스 창 안의 같은 요청 둘은 결과 하나를 나눈다. 메커니즘은 한 번 불리고 보고는 두 번이며, 둘째
    /// 보고가 사건을 바꿔 단다. 한 번만 내면 행 하나다. 두 요청의 간격은 주입한 시계로 50 ms 에 고정한다 —
    /// 벽시계에 기대면 느린 러너에서 둘째 요청이 창 밖으로 밀린다.
    @Test(arguments: [2, 1])
    func debouncedDuplicateReportsTwice(submissions: Int) async throws {
        let vault = try vault()
        let paths = SchedulerPaths(vaultRoot: vault)
        try paths.ensureDirectory()
        let gateAudit = InMemoryAuditLog()
        let gate = SafeIdleGate.load(paths: paths, audit: gateAudit, notices: NoticeGate(sink: RecordingNoticeSink()))
        let borrow = makeBorrowFakeMechanism()
        borrow.configure { $0.applyError = Self.stateUnknown }
        let clock = ManualDate()
        let coordinator = try scriptedCoordinator(vault: vault, borrow: borrow, debounce: .milliseconds(400),
                                                  now: { clock.now })
        let submitter = GateReportingSubmitter(coordinator: coordinator, gate: gate)

        var outcomes: [MutationOutcome] = []
        for index in 0..<submissions {
            if index > 0 { clock.advance(seconds: 0.05) }
            outcomes.append(await submitter.submit(Self.reconcile()))
        }
        gate.drainIO()

        #expect(outcomes.allSatisfy { $0 == .fault(Self.stateUnknown) })
        #expect(borrow.read { $0.applyCount } == 1)
        let rows = gateAudit.recorded().filter { $0.event == "scheduler_safe_idle_latched" }
        #expect(rows.count == submissions)
        #expect(rows.dropFirst().allSatisfy { $0.fields["replaced_incident"] != nil })
        #expect(Self.incident(gate)?.kind == .rollbackStateUnknown)
    }
}

// MARK: - 공유 조정자 위의 차용

extension BorrowControllerTests {
    private struct CoreInputs {
        let env: EngineEnv
        let usage: UsageEnvironment
    }

    private func coreInputs() throws -> CoreInputs {
        let fixture = try RebindFixture(trash: trash)
        let fm = FileManager.default
        let cci = fixture.root.appendingPathComponent("lane-cci", isDirectory: true)
        try fm.createDirectory(at: cci, withIntermediateDirectories: true)
        let env = EngineEnv(vaultRoot: fixture.env.vaultRoot, runStateRoot: fixture.env.runStateRoot,
                            laneConfigRoots: ["cc": fixture.env.laneConfigRoots["cc"]!, "cci": cci])
        let home = fixture.root.appendingPathComponent("home", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        let inventory = InventoryEnvironment(home: home.path,
                                             inventoryFile: fixture.root.appendingPathComponent("accounts.json"),
                                             leasesDirectory: fixture.root.appendingPathComponent("leases", isDirectory: true))
        let usage = UsageEnvironment(inventory: inventory, usageFile: fixture.root.appendingPathComponent("usage.json"))
        return CoreInputs(env: env, usage: usage)
    }

    private static func borrowRecords(_ inputs: CoreInputs) -> BorrowRecordFile {
        BorrowRecordFile(url: inputs.usage.usageDirectory.appendingPathComponent("borrow.json"))
    }

    /// 접기 전 앱 팩토리의 모양: 차용만의 조정자 하나와 그 레인 잠금. 차용 의도는 주 메커니즘 자리를 쓰지
    /// 않으므로 그 자리에는 부르지 않는 가짜를 둔다.
    private static func liveSlot(_ inputs: CoreInputs) throws -> KeychainSlot {
        let account = LoginKeychainAccount(environmentUser: nil, systemUserName: NSUserName()).name
        return try #require(BorrowAssembly.slot(configDir: try inputs.env.laneConfigRoot("cc").path, account: account))
    }

    private static func borrowOnlyCoordinator(
        _ inputs: CoreInputs, keychain: InMemoryKeychain = InMemoryKeychain(),
        clock: @escaping @Sendable () -> Int64 = { BorrowAssembly.epochSeconds(Date()) }
    ) throws -> MutationCoordinator {
        let account = LoginKeychainAccount(environmentUser: nil, systemUserName: NSUserName()).name
        let wiring = BorrowAssembly.wiring(
            env: inputs.env, store: keychain, liveSlot: try liveSlot(inputs), account: account,
            usageEnvironment: inputs.usage, records: borrowRecords(inputs),
            usage: BorrowUsageFile(url: inputs.usage.usageFile),
            inventory: BorrowInventoryFile(environment: inputs.usage.inventory),
            homeOrg: BorrowVaultHomeOrg(layout: inputs.env.vault), leaseTable: BorrowAssembly.leaseTable(inputs.usage),
            clock: clock, credentialsSignal: .disabled)
        return MutationCoordinator.production(env: inputs.env, laneLock: try LaneLock(vaultDirectory: inputs.env.vaultRoot),
                                              mechanism: FakeMutationMechanism(), audit: InMemoryAuditLog(),
                                              borrow: wiring)
    }

    /// 레인 핵심의 조정자로 낸 차용·반납은 차용만의 조정자로 낸 것과 같은 결과와 같은 기록을 낸다.
    @Test func sharedCoordinatorBorrowMatchesBorrowOnlyCoordinator() async throws {
        let shared = try coreInputs()
        let core = try InteractiveLaneCore(env: shared.env, usage: shared.usage, audit: InMemoryAuditLog(),
                                           keychain: InMemoryKeychain())
        let separate = try coreInputs()
        let borrowOnly = try Self.borrowOnlyCoordinator(separate)

        let donor = BorrowDonor(id: "u1", configDir: "/fixture/.claude-u1", triggerWindow: .manual,
                                homeWindows: .unknown)
        let requests = [
            MutationRequest(intent: .borrow(lane: .cc, donor: donor), precondition: .none, actor: .scheduler,
                            coalescingKey: .borrow(.cc)),
            MutationRequest(intent: .unborrow(lane: .cc), precondition: .none, actor: .scheduler,
                            coalescingKey: .unborrow(.cc)),
        ]
        let submitter = GateReportingSubmitter(coordinator: core.coordinator, gate: nil)
        for request in requests {
            let viaCore = await submitter.submit(request)
            let viaBorrowOnly = await borrowOnly.submit(request).outcome
            #expect(viaCore == viaBorrowOnly, "\(request.intent)")
            #expect(Self.borrowRecords(shared).read() == Self.borrowRecords(separate).read(), "\(request.intent)")
        }
    }

    /// 묵은 grant 그룹을 기증자로 한 `intent/admit` 이 남은 채 앱이 다시 떴다. 실제 차용 조립 위의 컨트롤러는
    /// 그 기록을 복구 의도로 내고, 기록은 `none` 이 되며, 키체인은 그대로이고 입장은 다시 돌지 않는다.
    @Test func leftoverAdmitOfAgedGrantGroupIsReconciledWithoutAdmission() async throws {
        let inputs = try coreInputs()
        let slot = try Self.liveSlot(inputs)
        let payload = Data("{\"claudeAiOauth\":{\"accessToken\":\"home\"}}".utf8)
        let keychain = InMemoryKeychain(seed: [slot: payload])
        let coordinator = try Self.borrowOnlyCoordinator(inputs, keychain: keychain, clock: { F.now })

        let leases = inputs.usage.inventory.leasesDirectory
        try FileManager.default.createDirectory(at: leases, withIntermediateDirectories: true)
        let lease = leases.appendingPathComponent(RouterLeaseTable.key(run: "run-1", lineage: "S2") + ".lease")
        try Data((InventoryFixture.leaseRecord(run: "run-1", lineage: "S2", configDir: "/acct/d1",
                                               holders: [(501, InventoryFixture.fingerprint)], account: "d1")
                  + "\n").utf8).write(to: lease)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: TimeInterval(F.now - 400))], ofItemAtPath: lease.path)

        let records = Self.borrowRecords(inputs)
        let leftover = BorrowRecord(
            phase: .intent(.admit), laneConfigDir: try inputs.env.laneConfigRoot("cc").path,
            donor: BorrowRecordDonor(id: "d1", configDir: "/acct/d1", group: Self.donorGroup),
            triggerWindow: .fiveHour, homeWindows: .unknown, home: "home", sinceEpoch: F.now - 100, nonce: "n1",
            writtenAtEpoch: F.now - 100, notBeforeEpoch: nil, attempt: 0)
        try records.write(leftover)

        let rig = Self.rig()
        rig.grantLease("d1", writtenAt: F.now - 400)
        rig.setUsage(Self.usage([("cc", Self.ccOrg, 1.0, 0.3), ("d1", Self.donorOrg, 0.2, 0.2)]))
        let w = rig.wiring()
        let controller = BorrowController(wiring: BorrowControllerWiring(
            usage: w.usage, inventory: w.inventory, flag: w.flag, records: records, pool: w.pool,
            collection: w.collection, census: w.census, leases: w.leases, homeOrg: w.homeOrg, lock: w.lock,
            submitter: GateReportingSubmitter(coordinator: coordinator, gate: nil), audit: w.audit, clock: w.clock))

        await controller.tick(now: F.now)
        let submitted = rig.events(BorrowController.Event.submitted)
        #expect(submitted.map { $0.fields["intent"] } == [.string("reconcile_borrow")])
        guard case .valid(let left) = records.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(left.phase == .none && left.donor == nil)
        #expect(left.nonce == "n1", "새 입장이 돌았다면 새 nonce 다")
        #expect(try await keychain.read(slot) == payload)
    }
}

// MARK: - 공유 차용

extension BorrowControllerTests {
    /// 기증자 디렉터리가 쓰이는 중일 때의 공유 단 선택과, 공유 기록의 점검 제출.
    @Suite(.offPool) struct Share {
        private typealias F = BorrowPolicyFixture
        private typealias T = BorrowControllerTests

        private static let live = DirLiveness.live(resolvedPath: "/acct/d1",
                                                   counted: DirUsage(bySpelling: [.defaulted: [7]]))

        private static func liveDir(_ id: String) -> DirLiveness {
            .live(resolvedPath: "/acct/\(id)", counted: DirUsage(bySpelling: [.defaulted: [7]]))
        }

        // MARK: 선택

        /// 관측 상황의 재현: 무인 계정이 모두 쓰이는 중이고 저마다 묵은 grant 를 쥐고 있으면, 1단·2단이 비어
        /// 홈 트리거의 첫 틱이 1순위 계정을 공유로 빌린다.
        @Test func everyDonorLiveWithAgedGrantsBorrowsFirstRankedAsShared() async throws {
            let rig = T.rig(accounts: [F.ccAccount, F.account("d1"), F.account("d2")])
            rig.setUsage(T.usage([("cc", T.ccOrg, 1.0, 0.3), ("d1", "o1", 0.2, 0.2), ("d2", "o2", 0.3, 0.3)]))
            for id in ["d1", "d2"] {
                rig.setCensus("/acct/\(id)", Self.liveDir(id))
                rig.grantLease(id, writtenAt: F.now - 400)
            }
            await rig.controller().tick(now: F.now)
            let request = try #require(rig.submitted.first)
            guard case .borrow(_, let donor) = request.intent else { Issue.record("차용 의도 기대"); return }
            #expect(rig.submitted.count == 1)
            #expect(donor.id == "d1" && donor.share)
            #expect(donor.toleratedGrantHolders == [BorrowGroupMember(id: "d1", configDir: "/acct/d1")])
            #expect(rig.submittedTiers == ["shared"])
            #expect(rig.holds.isEmpty)
        }

        /// 임대가 없어도 쓰이는 중인 계정뿐이면 공유로 빌리고, 견딜 보유자는 없다.
        @Test func everyDonorLiveWithoutLeasesBorrowsAsShared() async throws {
            let rig = T.rig(accounts: [F.ccAccount, F.account("d1"), F.account("d2")])
            rig.setUsage(T.usage([("cc", T.ccOrg, 1.0, 0.3), ("d1", "o1", 0.2, 0.2), ("d2", "o2", 0.3, 0.3)]))
            rig.setCensus("/acct/d1", Self.liveDir("d1"))
            rig.setCensus("/acct/d2", Self.liveDir("d2"))
            await rig.controller().tick(now: F.now)
            guard case .borrow(_, let donor)? = rig.intents.first else { Issue.record("차용 의도 기대"); return }
            #expect(donor.id == "d1" && donor.share)
            #expect(donor.toleratedGrantHolders.isEmpty)
            #expect(rig.submittedTiers == ["shared"])
        }

        /// grant 를 쥔 구성원 디렉터리가 쓰이는 중이라 2단에 걸린 계정은 3단이 공유로 고르고, 분류 때의 보유자와
        /// 경계를 싣는다.
        @Test func busyGrantHolderIsSharedOnThirdTier() async throws {
            let rig = T.rig()
            rig.grantLease("d1", writtenAt: F.now - 301)
            rig.setUsage(T.usage([("cc", T.ccOrg, 1.0, 0.3), ("d1", T.donorOrg, 0.2, 0.2)]))
            rig.setCensus("/acct/d1", Self.live)
            await rig.controller().tick(now: F.now)
            guard case .borrow(_, let donor)? = rig.intents.first else { Issue.record("차용 의도 기대"); return }
            #expect(donor.id == "d1" && donor.share)
            #expect(donor.toleratedGrantsWrittenBy == F.now - BorrowPolicyConfig.leaseGrantMinAgeSeconds)
            #expect(donor.toleratedGrantHolders == [BorrowGroupMember(id: "d1", configDir: "/acct/d1")])
            #expect(rig.submittedTiers == ["shared"])
        }

        /// idle 인 1단 후보가 있으면 순위가 앞선 쓰이는 중인 계정이 있어도 공유하지 않는다.
        @Test func leaseFreeIdleDonorBeatsSharing() async throws {
            let rig = T.rig(accounts: [F.ccAccount, F.account("d1"), F.account("d2")])
            rig.setUsage(T.usage([("cc", T.ccOrg, 1.0, 0.3), ("d1", "o1", 0.2, 0.2), ("d2", "o2", 0.3, 0.3)]))
            rig.setCensus("/acct/d1", Self.liveDir("d1"))
            await rig.controller().tick(now: F.now)
            guard case .borrow(_, let donor)? = rig.intents.first else { Issue.record("차용 의도 기대"); return }
            #expect(donor.id == "d2" && !donor.share)
            #expect(rig.submittedTiers == ["lease_free"])
        }

        // MARK: 공유 기록

        /// 반환 조건이 서지 않는 공유 기록. 홈 5시간 리셋은 1000초 뒤다.
        private static func sharedRig(_ phase: BorrowPhase = .borrowed(.shared), written: Int64 = F.now - 100,
                                      home: BorrowHomeWindows = T.pendingFive,
                                      donor: DirLiveness? = live,
                                      homeSession: Double? = nil) -> BorrowControllerRig {
            var record = T.record(phase, written: written, home: home)
            record.share = true
            let rig = T.rig(.valid(record))
            rig.setUsage(T.usage([("cc", T.donorOrg, 0.3, 0.3), ("d1", T.donorOrg, 0.2, 0.3)]))
            rig.setCollection([F.homeObservation(org: T.homeUUID, session: T.homeSessionPercent(homeSession, home: home),
                                                 weekly: 40, observed: F.now - 60)])
            if let donor { rig.setCensus("/acct/d1", donor) }
            return rig
        }

        /// 기증자 디렉터리가 idle 로 보이면 점검 주기를 기다리지 않고 맞춤을 낸다.
        @Test func idleDonorSubmitsTheCheckRightAway() async {
            let rig = Self.sharedRig(donor: nil)
            await rig.controller().tick(now: F.now)
            #expect(rig.intents == [.reconcileBorrow(lane: .cc)])
        }

        /// 쓰이는 중이면 기록 시각, 이어 마지막 점검에서 점검 주기가 지났을 때만 낸다.
        @Test func liveDonorIsCheckedEveryPeriod() async {
            let rig = Self.sharedRig()
            let controller = rig.controller()
            let period = BorrowPolicyConfig.shareCheckSeconds
            let first = F.now - 100 + period
            await controller.tick(now: first - 1)
            #expect(rig.submitted.isEmpty)
            await controller.tick(now: first)
            #expect(rig.intents == [.reconcileBorrow(lane: .cc)])
            await controller.tick(now: first + period - 1)
            #expect(rig.submitted.count == 1)
            await controller.tick(now: first + period)
            #expect(rig.submitted.count == 2)
        }

        /// 잠금에 막힌 틱은 점검 시각을 옮기지 않아, 잠금이 풀린 다음 틱이 바로 낸다.
        @Test func lockBusyTickDoesNotMoveTheCheck() async {
            let rig = Self.sharedRig(written: F.now - BorrowPolicyConfig.shareCheckSeconds)
            let controller = rig.controller()
            rig.setLockHeld(true)
            await controller.tick(now: F.now)
            #expect(rig.submitted.isEmpty)
            rig.setLockHeld(false)
            await controller.tick(now: F.now + 1)
            #expect(rig.intents == [.reconcileBorrow(lane: .cc)])
            await controller.tick(now: F.now + 2)
            #expect(rig.submitted.count == 1)
        }

        /// 공유 중에도 반환 판정은 `borrowed/steady` 와 같다 — 조건이 서면 점검이 아니라 반환을 낸다.
        @Test func sharedRecordReturnsWhenReturnConditionsHold() async {
            let rig = Self.sharedRig(home: T.passedFive)
            await rig.controller().tick(now: F.now)
            #expect(rig.intents == [.unborrow(lane: .cc)])
        }

        /// 전환 중인 기록은 맞춤으로 끝낸다.
        @Test func convertRecordSubmitsReconcile() async {
            let rig = Self.sharedRig(.borrowed(.convert))
            await rig.controller().tick(now: F.now)
            #expect(rig.intents == [.reconcileBorrow(lane: .cc)])
        }

        /// 결과가 동기화를 실었을 때만 방향 하나를 실은 동기화 행을 쓴다.
        @Test(arguments: [BorrowShareSync.laneToDonor, .donorToLane, nil])
        func shareSyncWritesTheDirectionOnly(sync: BorrowShareSync?) async throws {
            let rig = Self.sharedRig(donor: nil)
            rig.setOutcome(.borrowTransitioned(BorrowTransition(
                lane: .cc, before: .borrowed(.shared), after: .borrowed(.shared), donorID: "d1", notBeforeEpoch: nil,
                shareSync: sync)))
            await rig.controller().tick(now: F.now)
            let rows = rig.events(BorrowController.Event.shareSync)
            guard let sync else {
                #expect(rows.isEmpty)
                return
            }
            let row = try #require(rows.first)
            #expect(rows.count == 1)
            #expect(row.actor == .scheduler)
            #expect(Array(row.fields.keys) == ["direction"])
            #expect(row.fields["direction"] == .string(sync.rawValue))
        }

        @Test func tierNames() {
            let base = BorrowDonor(id: "d1", configDir: "/acct/d1", triggerWindow: .fiveHour, homeWindows: .unknown)
            #expect(BorrowController.tierName(base) == "lease_free")
            let aged = BorrowDonor(id: "d1", configDir: "/acct/d1", triggerWindow: .fiveHour, homeWindows: .unknown,
                                   toleratedGrantsWrittenBy: F.now - 300)
            #expect(BorrowController.tierName(aged) == "aged_grants")
            let shared = BorrowDonor(id: "d1", configDir: "/acct/d1", triggerWindow: .fiveHour, homeWindows: .unknown,
                                     toleratedGrantsWrittenBy: F.now - 300, share: true)
            #expect(BorrowController.tierName(shared) == "shared")
        }
    }
}

// MARK: - 생존 신호

extension BorrowControllerTests {
    /// 준비된 컨트롤러가 마친 틱마다 쓰는 생존 신호.
    @Suite(.offPool) struct Heartbeat {
        private typealias F = BorrowPolicyFixture
        private typealias T = BorrowControllerTests

        /// 준비된 컨트롤러는 마친 틱마다 그 틱의 시각을 쓴다. 차용 스위치가 꺼진 틱도 쓴다.
        @Test func readyControllerBeatsEveryTickEvenWhenDisabled() async {
            let rig = T.rig()
            let controller = rig.controller()
            await controller.tick(now: F.now)
            await controller.tick(now: F.now + 30)
            rig.setEnabled(false)
            await controller.tick(now: F.now + 60)
            #expect(rig.beats == [F.now, F.now + 30, F.now + 60])
        }

        /// 진행 중이라 버린 틱은 쓰지 않는다 — 진행 중인 틱이 끝날 때 한 번만 쓴다.
        @Test func droppedTickDoesNotBeat() async throws {
            let rig = T.rig(.valid(T.record(.returning(.writeback))))
            rig.holdSubmissions()
            let controller = rig.controller()
            // 틱이 끝났다는 표지만 나른다. 값은 보지 않는다.
            let done = OutcomeSink()
            OffPool.observe {
                await controller.tick(now: F.now)
                done.set(.refreshed(slug: "tick-finished"))
            }
            let deadline = Date().addingTimeInterval(5)
            while rig.submitted.isEmpty && Date() < deadline { await OffPool.pause(.milliseconds(10)) }
            #expect(rig.submitted.count == 1)
            await controller.tick(now: F.now + 30)
            #expect(rig.beats.isEmpty)
            rig.releaseSubmissions()
            #expect(await done.wait(upTo: 5) != nil)
            #expect(rig.beats == [F.now])
        }
    }
}

// MARK: - 시각 고정

extension BorrowControllerTests {
    /// 살아 있는 런의 시각 발행 고정. 새 차용은 고정 그룹을 순위 맨 뒤로 밀고, 차용 중에는 기증자 그룹을 겨냥한
    /// 고정이 체류를 기다리지 않고 체인 교체를 부른다.
    @Suite(.offPool) struct VisualPin {
        private typealias F = BorrowPolicyFixture
        private typealias T = BorrowControllerTests

        private static func pin(_ account: String, _ run: String = "run-a") -> BorrowVisualPin {
            BorrowVisualPin(account: account, runID: run)
        }

        // MARK: 새 차용

        /// 1순위 d1 의 그룹이 고정이면 d2 를 빌린다.
        @Test func newBorrowPutsPinnedGroupBehindOthers() async {
            let rig = T.heldRig()
            rig.setVisualPins([[Self.pin("d1")]])
            await rig.controller().tick(now: F.now)
            #expect(T.borrowDonors(rig) == ["d2"])
        }

        /// 고정 그룹은 멈춘 세션의 보호 그룹보다도 뒤다.
        @Test func pinnedGroupStandsBehindHeldGroup() async {
            let rig = T.heldRig()
            rig.setVisualPins([[Self.pin("d1")]])
            rig.setHaltHolds([[T.held("d2")]])
            await rig.controller().tick(now: F.now)
            #expect(T.borrowDonors(rig) == ["d2"])
        }

        /// 고정 후보만 통과하면 그 후보를 빌린다 — 새 차용에서 고정은 순위를 미는 것뿐이다.
        @Test func onlyPinnedCandidateIsBorrowed() async {
            let rig = T.rig(accounts: [F.ccAccount, F.account("d1")])
            rig.setUsage(T.usage([("cc", T.ccOrg, 1.0, 0.3), ("d1", "o1", 0.1, 0.1)]))
            rig.setVisualPins([[Self.pin("d1")]])
            await rig.controller().tick(now: F.now)
            #expect(T.borrowDonors(rig) == ["d1"])
        }

        /// 고정 표를 읽을 수 없으면 고정 없이 고른다.
        @Test func unreadablePinsBorrowAsBefore() async {
            let rig = T.heldRig()
            rig.setVisualPins([nil])
            await rig.controller().tick(now: F.now)
            #expect(T.borrowDonors(rig) == ["d1"])
        }

        // MARK: 차용 중

        /// 체류 안의 차용이라도 기증자 그룹을 겨냥한 고정이 있고 고정 아닌 후보가 통과하면 첫 틱에 체인 반환을 내고,
        /// 반환이 `none` 에 닿은 뒤 고정 아닌 후보를 빌린다.
        @Test func pinOnDonorGroupChainsBeforeDwell() async {
            let rig = T.steadyRig(home: T.pendingFive, since: F.now - 100)
            rig.setVisualPins([[Self.pin("d1")]])
            rig.setOutcome(T.returnStarted)
            let controller = rig.controller()
            await controller.tick(now: F.now)
            #expect(rig.intents == [.unborrow(lane: .cc)])
            #expect(await controller.chainMarker != nil)

            rig.setRecord(.valid(T.record(.borrowed(.steady)).revertedToNone(at: F.now + 60)))
            rig.setUsage(T.usage(writtenAt: F.now + 55, [("cc", T.homeOrg, 0.3, 0.3), ("d1", T.donorOrg, 0.1, 0.1),
                                                         ("d2", "other-org", 0.3, 0.3)]))
            await controller.tick(now: F.now + 61)
            #expect(T.borrowDonors(rig) == ["d2"])
        }

        /// 리셋이 지나고 홈이 하한 아래여도 고정만 선 강제는 체류 전에 반환하지 않는다 — 고정 아닌 체인 후보가
        /// 없으면 체류 내내 유지하고, 체류가 찬 틱에 세 조건으로 반환한다.
        @Test func pinOnDonorGroupWithPassedResetHoldsUntilDwell() async {
            let since = F.now - 100
            let rig = T.steadyRig(home: T.passedFive, since: since, accounts: [F.ccAccount, F.account("d1")])
            rig.setVisualPins([[Self.pin("d1")]])
            let controller = rig.controller()
            /// 그 틱에 막 발행된 사용량과 수집 관측.
            func freshInputs(at now: Int64) {
                rig.setUsage(T.usage(writtenAt: now - 5, [("cc", T.donorOrg, 0.3, 0.3), ("d1", T.donorOrg, 0.2, 0.3)]))
                rig.setCollection([F.homeObservation(org: T.homeUUID, session: 20, weekly: 40, observed: now - 60)])
            }
            for now in [F.now, F.now + 600, F.now + 1200, since + BorrowPolicyConfig.dwellSeconds - 1] {
                freshInputs(at: now)
                await controller.tick(now: now)
                #expect(rig.submitted.isEmpty, "체류 안 \(now - since)초")
            }
            let dwellEnd = since + BorrowPolicyConfig.dwellSeconds
            freshInputs(at: dwellEnd)
            await controller.tick(now: dwellEnd)
            #expect(rig.intents == [.unborrow(lane: .cc)])
            #expect(await controller.chainMarker == nil)
            let rows = rig.events(BorrowController.Event.submitted)
            #expect(rows.count == 1)
            #expect(rows.first?.fields["return_reason"] == .string("conditions"))
            #expect(rows.first?.fields["forcing_causes"] == nil)
        }

        /// 리셋이 지나고 홈이 하한 아래여도 고정만 선 강제는 고정 아닌 후보가 통과하면 첫 틱에 체인 반환을 내고,
        /// 반환 행에 체인 사유와 고정 원인을 싣는다.
        @Test func pinOnDonorGroupWithPassedResetChainsToUnpinned() async {
            let rig = T.steadyRig(home: T.passedFive, since: F.now - 100)
            rig.setVisualPins([[Self.pin("d1")]])
            rig.setOutcome(T.returnStarted)
            let controller = rig.controller()
            await controller.tick(now: F.now)
            #expect(rig.intents == [.unborrow(lane: .cc)])
            #expect(await controller.chainMarker != nil)
            let row = rig.events(BorrowController.Event.submitted).first
            #expect(row?.fields["return_reason"] == .string("chain"))
            #expect(row?.fields["forcing_causes"] == .array([.string("pin")]))
            #expect(row?.fields["return_basis"] == nil)
        }

        /// 리셋 전에 홈이 비었어도 고정만 선 강제는 체류 전에 홈으로 반환하지 않는다 — 고정 아닌 후보가 없으면 유지한다.
        @Test func pinOnDonorGroupWithRecoveredHomeHoldsBeforeDwell() async {
            let rig = T.steadyRig(home: T.pendingFive, since: F.now - 100, accounts: [F.ccAccount, F.account("d1")],
                                  homeSession: 20)
            rig.setVisualPins([[Self.pin("d1")]])
            await rig.controller().tick(now: F.now)
            #expect(rig.submitted.isEmpty)
        }

        /// 같은 상황에서 고정 아닌 후보가 통과하면 체인으로 나가고, 반환 행에 홈 사용률 근거를 싣지 않는다.
        @Test func pinOnDonorGroupWithRecoveredHomeChainsToUnpinned() async {
            let rig = T.steadyRig(home: T.pendingFive, since: F.now - 100, homeSession: 20)
            rig.setVisualPins([[Self.pin("d1")]])
            rig.setOutcome(T.returnStarted)
            let controller = rig.controller()
            await controller.tick(now: F.now)
            #expect(rig.intents == [.unborrow(lane: .cc)])
            #expect(await controller.chainMarker != nil)
            let row = rig.events(BorrowController.Event.submitted).first
            #expect(row?.fields["return_reason"] == .string("chain"))
            #expect(row?.fields["forcing_causes"] == .array([.string("pin")]))
            #expect(row?.fields["return_basis"] == nil)
        }

        /// 고정이 기증자 그룹을 겨냥했는데 체인 탐색이 고정 그룹 후보밖에 고르지 못하면 유지하고, 체인 단계의
        /// 후보 없음 행에 버린 후보와 그 그룹을 겨냥한 첫 런을 싣는다.
        @Test func onlyPinnedChainCandidateHoldsWithPinFields() async {
            let rig = T.steadyRig(home: T.pendingFive, since: F.now - 100)
            rig.setVisualPins([[Self.pin("d1"), Self.pin("d2", "run-c"), Self.pin("d2", "run-b")]])
            let controller = rig.controller()
            await controller.tick(now: F.now)
            #expect(rig.submitted.isEmpty)
            let row = rig.holds.first
            #expect(rig.holds.count == 1)
            #expect(row?.stage == "chain")
            #expect(row?.reason == "no_candidate")
            #expect(row?.pinnedCandidate == "d2")
            #expect(row?.pinRunID == "run-b")
            // 같은 고정이 이어지면 같은 서명이라 다시 쓰지 않는다.
            await controller.tick(now: F.now + 30)
            #expect(rig.holds.count == 1)
        }

        /// 기증자 경보로 선 강제에서는 고정 그룹 후보도 체인 후보다 — 고정은 기증자 그룹을 겨냥할 때만 후보를 버린다.
        @Test func alarmForcedChainMayTakePinnedCandidate() async {
            let rig = T.steadyRig(home: T.pendingFive, donorFive: 1.0)
            rig.setVisualPins([[Self.pin("d2")]])
            rig.setOutcome(T.returnStarted)
            let controller = rig.controller()
            await controller.tick(now: F.now)
            #expect(rig.intents == [.unborrow(lane: .cc)])
            #expect(await controller.chainMarker != nil)
            #expect(rig.holds.allSatisfy { $0.pinnedCandidate == nil && $0.pinRunID == nil })
        }

        // MARK: 고정 기증자의 경보 이동 — 고정 계정 둘(기증자 d1·후보 d2, 서로 다른 런)만 후보다.

        private static let twoPinnedRuns = [pin("d1", "run-a"), pin("d2", "run-b")]

        /// 기증자 주간 사용률이 `seven` 인 발행. d2 는 다른 조직이고 그 그룹은 `run-b` 의 고정이다.
        private static func donorSevenUsage(_ seven: Double, writtenAt: Int64) -> BorrowUsageSnapshot {
            T.usage(writtenAt: writtenAt, [("cc", T.donorOrg, 0.3, 0.3), ("d1", T.donorOrg, 0.2, seven),
                                           ("d2", "other-org", 0.1, 0.1)])
        }

        /// 반환이 `none` 에 닿은 기록과 그 뒤의 판독. 기증자는 하한에 걸려 d2 만 통과한다.
        private static func reachNone(_ rig: BorrowControllerRig, donorSeven: Double) {
            rig.setRecord(.valid(T.record(.borrowed(.steady)).revertedToNone(at: F.now + 60)))
            rig.setUsage(T.usage(writtenAt: F.now + 55, [("cc", T.homeOrg, 0.3, 0.3), ("d1", T.donorOrg, 0.2, donorSeven),
                                                         ("d2", "other-org", 0.1, 0.1)]))
        }

        /// 기증자가 포화면 체류 안이라도 고정 후보로 체인 반환을 내고, `none` 뒤 d2 를 빌린다. 고정 필드가 실린
        /// 보류 행은 없다.
        @Test func saturatedPinnedDonorMovesToPinnedCandidateInsideDwell() async {
            let rig = T.steadyRig(home: T.pendingFive, since: F.now - 100, donorFive: 1.0)
            rig.setVisualPins([Self.twoPinnedRuns])
            rig.setOutcome(T.returnStarted)
            let controller = rig.controller()
            await controller.tick(now: F.now)
            #expect(rig.intents == [.unborrow(lane: .cc)])
            #expect(await controller.chainMarker != nil)

            Self.reachNone(rig, donorSeven: 1.0)
            await controller.tick(now: F.now + 61)
            #expect(T.borrowDonors(rig) == ["d2"])
            #expect(rig.holds.allSatisfy { $0.pinnedCandidate == nil && $0.pinRunID == nil })
        }

        /// 체류를 채운 기증자가 두 발행 확인 경보(주간 0.95 이상)에 들면 고정 후보로 옮긴다. 확인 전의 첫 발행에서는
        /// 지금처럼 유지한다.
        @Test func confirmedAlarmAfterDwellMovesToPinnedCandidate() async {
            let rig = T.steadyRig(home: T.pendingFive)
            rig.setVisualPins([Self.twoPinnedRuns])
            rig.setOutcome(T.returnStarted)
            let controller = rig.controller()
            rig.setUsage(Self.donorSevenUsage(0.96, writtenAt: F.now - 65))
            await controller.tick(now: F.now - 60)
            #expect(rig.submitted.isEmpty)
            rig.setUsage(Self.donorSevenUsage(0.96, writtenAt: F.now - 5))
            await controller.tick(now: F.now)
            #expect(rig.intents == [.unborrow(lane: .cc)])
            #expect(await controller.chainMarker != nil)

            Self.reachNone(rig, donorSeven: 0.96)
            await controller.tick(now: F.now + 61)
            #expect(T.borrowDonors(rig) == ["d2"])
        }

        /// 체류 안의 확인 경보(포화 아님)에서는 고정 후보로 옮기지 않고, 고정 필드가 실린 보류 행을 남긴다.
        @Test func confirmedAlarmInsideDwellHoldsWithPinFields() async {
            let rig = T.steadyRig(home: T.pendingFive, since: F.now - 100)
            rig.setVisualPins([Self.twoPinnedRuns])
            let controller = rig.controller()
            rig.setUsage(Self.donorSevenUsage(0.96, writtenAt: F.now - 65))
            await controller.tick(now: F.now - 60)
            rig.setUsage(Self.donorSevenUsage(0.96, writtenAt: F.now - 5))
            await controller.tick(now: F.now)
            #expect(rig.submitted.isEmpty)
            #expect(rig.holds.last?.stage == "chain")
            #expect(rig.holds.last?.reason == "no_candidate")
            #expect(rig.holds.last?.pinnedCandidate == "d2")
            #expect(rig.holds.last?.pinRunID == "run-b")
        }

        /// 수동으로 세운 고정 기증자 차용도 고정 아닌 후보가 통과하면 체류 안이라도 첫 틱에 체인 반환을 낸다.
        @Test func manualPinnedDonorChainsToUnpinnedCandidateBeforeDwell() async {
            let rig = T.steadyRig(home: T.pendingFive, since: F.now - 100, trigger: .manual)
            // 수동 차용의 반환 조건은 홈의 두 실시간 창을 보므로, 홈을 하한 위에 두어 반환이 아니라 체인으로 나가게 한다.
            rig.setCollection([F.homeObservation(org: T.homeUUID, session: 95, weekly: 95, observed: F.now - 60)])
            rig.setVisualPins([[Self.pin("d1")]])
            rig.setOutcome(T.returnStarted)
            let controller = rig.controller()
            await controller.tick(now: F.now)
            #expect(rig.intents == [.unborrow(lane: .cc)])
            #expect(await controller.chainMarker == BorrowController.ChainMarker(nonce: "n1", triggerWindow: .manual))
        }

        /// 사용량을 읽지 못한 틱이나 고정 표를 읽지 못한 틱에는 고정으로 인한 강제가 서지 않는다.
        @Test(arguments: ["usage", "pins"])
        func unreadableInputDoesNotForce(cause: String) async {
            let rig = T.steadyRig(home: T.pendingFive, since: F.now - 100)
            if cause == "usage" {
                rig.setVisualPins([[Self.pin("d1")]])
                rig.setUsage(nil)
            } else {
                rig.setVisualPins([nil])
            }
            await rig.controller().tick(now: F.now)
            #expect(rig.submitted.isEmpty)
        }
    }
}

// MARK: - cc-lane 실행 임대

extension BorrowControllerTests {
    /// 운영 팩토리 표로 배선한 임대 자리. cc-lane 실행 임대가 쥔 기증자 후보는 라우터 임대처럼 빠진다.
    @Suite(.offPool) struct RunnerLease {
        private typealias F = BorrowPolicyFixture
        private typealias T = BorrowControllerTests

        private let trash = FixtureTrash()

        private static let runnerPid = 601
        private static let runnerStart = InventoryFixture.bootEpoch + 100

        /// 가짜 한 벌의 배선에서 임대 자리만 실제 표로 바꾼다.
        private static func controller(_ rig: BorrowControllerRig, fixture: InventoryFixture) -> BorrowController {
            let w = rig.wiring()
            let pid = pid_t(runnerPid)
            let probe = FakeProcessProbe(alive: [pid], starts: [pid: runnerStart])
            let table = RouterLeaseTable.production(fixture.environment, probe: probe,
                                                    bootEpoch: { InventoryFixture.bootEpoch })
            return BorrowController(wiring: BorrowControllerWiring(
                usage: w.usage, inventory: w.inventory, flag: w.flag, records: w.records, pool: w.pool,
                collection: w.collection, census: w.census, leases: BorrowRouterLeases(table: table), homeOrg: w.homeOrg,
                lock: w.lock, submitter: w.submitter, audit: w.audit, clock: w.clock, haltHolds: w.haltHolds,
                visualPins: w.visualPins, heartbeat: w.heartbeat))
        }

        private static func rig() -> BorrowControllerRig {
            let rig = T.rig(accounts: [F.ccAccount, F.account("d1"), F.account("d2")])
            rig.setUsage(T.usage([("cc", T.ccOrg, 1.0, 0.3), ("d1", "o1", 0.1, 0.1), ("d2", "o2", 0.2, 0.2)]))
            return rig
        }

        /// 1순위 후보를 쥔 산 실행 임대가 있으면 틱이 다음 후보로 차용을 낸다.
        @Test func liveRunnerLeaseSkipsTheFirstCandidate() async throws {
            let fixture = try InventoryFixture(trash: trash)
            try fixture.writeRunnerLease(id: "0123456789abcdef0123456789abcdef", account: "d1", configDir: "/acct/d1",
                                         holders: [(Self.runnerPid, Self.runnerStart)])
            let rig = Self.rig()
            await Self.controller(rig, fixture: fixture).tick(now: F.now)
            #expect(T.borrowDonors(rig) == ["d2"])
        }

        /// 보유자가 죽은 실행 임대만 있으면 1순위 후보를 그대로 고른다.
        @Test func deadRunnerLeaseKeepsTheFirstCandidate() async throws {
            let fixture = try InventoryFixture(trash: trash)
            try fixture.writeRunnerLease(id: "0123456789abcdef0123456789abcdef", account: "d1", configDir: "/acct/d1",
                                         holders: [(777, Self.runnerStart)])
            let rig = Self.rig()
            await Self.controller(rig, fixture: fixture).tick(now: F.now)
            #expect(T.borrowDonors(rig) == ["d1"])
        }
    }
}
