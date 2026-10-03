import Foundation
import Testing
@testable import CCLaneKit

/// 중단 표(R3), 정숙(R5), 정착 확인(R6), 되돌이 한도, 발행 재시도, 차용 연쇄. 순수 판정과 진행 경로를
/// 함께 잰다 — 같은 행이 같은 변형 안의 롤백과 크래시 뒤 진행 양쪽에 쓰인다.
@Suite struct BorrowRecoveryTests {
    private let trash = FixtureTrash()

    // MARK: - 블롭

    private static func grant(_ access: String, _ refresh: String) -> Data {
        Data(BorrowFixture.credential(access: access, refresh: refresh, expiresAt: 1).utf8)
    }

    private static let home = grant("home-acc", "home-ref")
    /// 회전 없이 갱신된 홈 grant — 액세스 토큰만 바뀌었다.
    private static let homeRefreshed = grant("home-acc-2", "home-ref")
    private static let homeRotated = grant("home-acc-3", "home-ref-3")
    private static let donor = grant("donor-acc", "donor-ref")
    /// 회전 없이 갱신된 기증자 grant.
    private static let donorRefreshed = grant("donor-acc-2", "donor-ref")
    private static let donorRotated = grant("donor-acc-9", "donor-ref-9")
    /// 홈도 기증자도 아닌 grant.
    private static let stranger = grant("other-acc", "other-ref")
    private static let empty = Data(#"{"mcpOAuth":{"x":1}}"#.utf8)

    private static func reading(_ stage: BorrowPhase.Intent, c: Data, s: Data, p: Data = home,
                                docs: (String?, String?, String?) = (nil, nil, nil)) -> BorrowRecovery.AbortReading {
        BorrowRecovery.AbortReading(stage: stage, c: c, s: s, p: p, laneDoc1Uuid: docs.0, laneDoc2Uuid: docs.1,
                                    donorSnapshotUuid: docs.2)
    }

    private static let held = ("uuid-donor", "uuid-donor", "uuid-donor")

    // MARK: - R3 중단 표 전 칸

    struct Cell: Sendable, CustomTestStringConvertible {
        let name: String
        let stage: BorrowPhase.Intent
        let c: Data
        let s: Data
        let docs: (String?, String?, String?)
        let expected: BorrowRecovery.AbortRow
        var testDescription: String { name }
    }

    /// `C` 축. 순서가 아래 기대 행의 열 순서다.
    private static let slots: [(String, Data)] = [
        ("홈", home), ("홈갱신", homeRefreshed), ("홈회전", homeRotated), ("기증자", donor),
        ("기증자갱신", donorRefreshed), ("기증자회전", donorRotated), ("낯선", stranger), ("빈봉투", empty),
    ]

    static let cells: [Cell] = {
        typealias Row = BorrowRecovery.AbortRow
        let n = Row.revertToNone, r = Row.reinjectHome, w = Row.writeBackThenReinject, x = Row.dispute(.lane)
        let sides: [(String, Data)] = [("기증자", donor), ("빈봉투", empty), ("다른", stranger)]
        var cells: [Cell] = []
        func add(_ stage: BorrowPhase.Intent, _ sn: String, _ s: Data, _ rows: [Row],
                 docs: (String?, String?, String?) = held, docName: String = "") {
            for ((cn, c), row) in zip(slots, rows) {
                cells.append(Cell(name: "\(stage) C=\(cn) S=\(sn)\(docName)", stage: stage, c: c, s: s, docs: docs,
                                  expected: row))
            }
        }
        // admit·park 는 슬롯과 무관하게 A1.
        for stage in [BorrowPhase.Intent.admit, .park] {
            for (sn, s) in sides { add(stage, sn, s, Array(repeating: n, count: slots.count)) }
        }
        // inject — cc 가 아직 홈이면 A2, `S` 와 같은 grant 면 A3, 나머지는 분쟁.
        add(.inject, "기증자", donor, [n, n, x, r, r, x, x, x])
        add(.inject, "빈봉투", empty, [n, n, x, x, x, x, x, x])
        add(.inject, "다른", stranger, [n, n, x, x, x, x, r, x])
        // empty — `S` 가 비지 않았으면 A3 이거나 분쟁.
        add(.empty, "기증자", donor, [x, x, x, r, r, x, x, x])
        add(.empty, "다른", stranger, [x, x, x, x, x, x, r, x])
        // empty — `S` 가 빈 봉투. 레인 문서 축을 함께 돈다. 기증자를 쥐고 있을 때만 A4.
        let docAxis: [(String, (String?, String?, String?), Bool)] = [
            ("유지", held, true),
            ("판독사이변경", ("uuid-donor", "uuid-other", "uuid-donor"), false),
            ("다른계정", ("uuid-other", "uuid-other", "uuid-donor"), false),
            ("빈uuid", ("", "", ""), false),
            ("사본uuid없음", ("uuid-donor", "uuid-donor", nil), false),
        ]
        for (dn, docs, isHeld) in docAxis {
            add(.empty, "빈봉투", empty, isHeld ? [x, x, w, w, w, w, w, x] : Array(repeating: x, count: slots.count),
                docs: docs, docName: " 문서=\(dn)")
        }
        return cells
    }()

    @Test(arguments: cells)
    func abortTableCell(_ cell: Cell) {
        #expect(BorrowRecovery.abortRow(Self.reading(cell.stage, c: cell.c, s: cell.s, docs: cell.docs)) == cell.expected)
    }

    @Test func everyAbortCellIsCovered() {
        // admit·park 2×8×3 + inject 8×3 + empty(S 비지 않음) 8×2 + empty(S 빈 봉투) 8×5.
        #expect(Self.cells.count == 128)
        #expect(Set(Self.cells.map(\.name)).count == Self.cells.count)
    }

    // MARK: - R3 진행 경로 — 크래시 뒤 새 프로세스가 같은 행을 돈다

    /// 같은 실패를 같은 변형 안의 롤백이 아니라 정숙 뒤의 진행이 되돌린다. 결과는 같은 행이다.
    @Test(arguments: [1, 2, 3])
    func reconcileRunsTheSameRowAfterACrash(k: Int) async throws {
        let fx = try BorrowFixture(trash: trash)
        await fx.keychain.failWrite(attempt: k)
        await #expect(throws: (any Error).self) { try await fx.borrow() }

        // 크래시 — 이 프로세스의 메커니즘은 버리고 새 메커니즘이 진행한다.
        fx.clock.advance(BorrowRecovery.quietSeconds)
        await fx.keychain.resetSpawnCount()
        let transition = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(await fx.keychain.spawnCount <= 7)
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        #expect(transition.after == (k == 3 ? .returning(.settle) : BorrowPhase.none))
        #expect(try fx.generation() == (k == 3 ? 5 : 3))
    }

    enum DocumentFault: String, CaseIterable, Sendable {
        /// 판독 전부터 레인 문서가 다른 계정을 가리킨다.
        case otherAccount
        /// 두 레인 문서 판독 사이에 문서가 바뀐다.
        case changesBetweenReads
        /// 둘째 레인 문서 판독이 던진다.
        case unreadable
    }

    /// `intent/empty`·`S` 빈 봉투에서 기증자를 쥐고 있다고 볼 수 없으면 아무것도 쓰지 않는다. 같은 변형
    /// 안의 롤백과 정숙 뒤의 진행이 같은 결론이다 — 문서가 다르면 분쟁, 판독이 던지면 타입 없는 오류.
    @Test(arguments: [false, true], DocumentFault.allCases)
    func emptyStageDocumentFaultsWriteNothingOnBothPaths(reconcile: Bool, fault: DocumentFault) async throws {
        let fx = try BorrowFixture(trash: trash)
        fx.records.failWrite(attempt: 5)
        let mechanism = fx.mechanism()
        await #expect(throws: (any Error).self) {
            _ = try await mechanism.apply(.borrow(lane: .cc, donor: fx.donor), spawn: fx.spawn)
        }
        #expect(fx.phase == .intent(.empty))
        #expect(try await !fx.hasOAuth(fx.donorSlot))

        let url = fx.documentURL
        let pointElsewhere: @Sendable () -> Void = {
            guard var document = try? LaneDocumentIO.read(url) else { return }
            var account = JSONObject()
            account.set("accountUuid", .mint("uuid-other"))
            document.set("oauthAccount", .object(account))
            try? LaneDocumentIO.write(document, to: url)
        }
        switch fault {
        case .otherAccount:
            pointElsewhere()
        case .changesBetweenReads:
            let seen = await fx.keychain.reads(of: fx.liveSlot)
            await fx.keychain.onRead(fx.liveSlot, occurrence: seen + 1, .init(run: pointElsewhere))
        case .unreadable:
            let seen = await fx.keychain.reads(of: fx.donorSlot)
            await fx.keychain.onRead(fx.donorSlot, occurrence: seen + 1, .init(run: {
                try? Data("{".utf8).write(to: url)
            }))
        }
        let keychainWrites = await fx.keychain.totalWriteAttempts
        let recordWrites = fx.records.writeAttempts
        do {
            if reconcile {
                fx.clock.advance(BorrowRecovery.quietSeconds)
                _ = try await fx.run(.reconcileBorrow(lane: .cc))
            } else {
                _ = try await mechanism.rollback(.cc, spawn: fx.spawn)
            }
            Issue.record("\(fault) 는 멈춰야 한다")
        } catch {
            switch fault {
            case .otherAccount, .changesBetweenReads:
                #expect(error as? MutationFault == .borrowSlotDisputed(
                    BorrowDisputeReport(lane: .cc, phase: .intent(.empty), slot: .lane)))
            case .unreadable:
                #expect(!(error is MutationFault))
            }
        }
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites)
        #expect(fx.records.writeAttempts == recordWrites)
        #expect(try await !fx.hasOAuth(fx.donorSlot))
        #expect(fx.phase == .intent(.empty))
    }

    // MARK: - R5 정숙

    static let windowPhases: [BorrowPhase] = [.intent(.park), .intent(.inject), .intent(.empty),
                                              .returning(.writeback), .returning(.reinject)]

    @Test func windowPhasesAreExactlyTheFive() {
        #expect(BorrowPhase.allPhases.filter(BorrowRecovery.isWindowPhase) == Self.windowPhases)
    }

    /// 창 단계마다 `written_at = now − 1` 이면 슬롯을 읽지 않고 그대로, `now − 6` 이면 판독으로 넘어간다.
    @Test(arguments: windowPhases)
    func quietWindowHoldsThenReleases(phase: BorrowPhase) async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        guard case .valid(var record) = fx.records.read() else { Issue.record("기록이 있어야 한다"); return }
        record.phase = phase
        record.writtenAtEpoch = fx.clock.now - 1
        fx.records.set(.valid(record))
        await fx.keychain.resetSpawnCount()

        let held = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(held.before == phase && held.after == phase)
        #expect(await fx.keychain.spawnCount == 0)
        #expect(fx.records.read() == .valid(record))

        record.writtenAtEpoch = fx.clock.now - 6
        fx.records.set(.valid(record))
        let released = try? await fx.run(.reconcileBorrow(lane: .cc))
        if phase == .intent(.park) {
            // A1 은 슬롯을 읽지 않고 `none` 으로 간다.
            #expect(released?.after == BorrowPhase.none)
        } else {
            #expect(await fx.keychain.spawnCount > 0)
        }
    }

    @Test func admitNeverWaits() async throws {
        let fx = try BorrowFixture(trash: trash)
        var record = BorrowRecordTests.record(.intent(.admit))
        record.writtenAtEpoch = fx.clock.now
        fx.records.set(.valid(record))
        let transition = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(transition.after == BorrowPhase.none)
        #expect(await fx.keychain.spawnCount == 0)
    }

    /// 고아 자식의 늦은 쓰기가 창 안에 떨어져도 진행은 그 앞에서 슬롯을 읽지 않는다. 창 뒤에는 그 쓰기가
    /// 반영된 새 판독으로 판정한다 — 여기서는 기증자 슬롯을 비운 늦은 쓰기를 보고 A4 로 되쓴다.
    @Test func lateWriteInsideTheWindowIsSeenAfterIt() async throws {
        let fx = try BorrowFixture(trash: trash)
        // 비우기 쓰기가 실패한 것처럼 둔다 — 고아 자식이 아직 그 쓰기를 쥐고 있다.
        await fx.keychain.failWrite(attempt: 3)
        await #expect(throws: (any Error).self) { try await fx.borrow() }
        #expect(fx.phase == .intent(.empty))

        let idle = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(idle.before == idle.after)
        let emptied = Data(#"{"mcpOAuth":{"donor":"stays"}}"#.utf8)
        await fx.keychain.plant(emptied, in: fx.donorSlot)

        fx.clock.advance(BorrowRecovery.quietSeconds)
        let resumed = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(resumed.after == .returning(.settle))
        #expect(try await fx.access(fx.donorSlot) == "donor-acc")
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
    }

    /// 창이 끝난 뒤에 떨어진 늦은 쓰기는 진행이 새로 읽는 판독에 그대로 잡힌다. 진행의 첫 판독 직전에
    /// 기증자 슬롯을 비우면 그 비운 슬롯으로 판정해 A4 로 되쓴다 — 비우기 전의 판독으로 A3 를 내지 않는다.
    @Test func lateWriteOutsideTheWindowIsReadFresh() async throws {
        let fx = try BorrowFixture(trash: trash)
        await fx.keychain.failWrite(attempt: 3)
        await #expect(throws: (any Error).self) { try await fx.borrow() }
        #expect(fx.phase == .intent(.empty))

        fx.clock.advance(BorrowRecovery.quietSeconds)
        let emptied = Data(#"{"mcpOAuth":{"donor":"stays"}}"#.utf8)
        let seen = await fx.keychain.reads(of: fx.parkingSlot)
        await fx.keychain.onRead(fx.parkingSlot, occurrence: seen + 1, .init(plant: [fx.donorSlot: emptied]))
        let keychainWrites = await fx.keychain.totalWriteAttempts

        let resumed = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(resumed.after == .returning(.settle))
        // 되쓰기와 재주입 — A3 였다면 기증자 슬롯에 쓰지 않는다.
        #expect(await fx.keychain.totalWriteAttempts == keychainWrites + 2)
        #expect(try await fx.access(fx.donorSlot) == "donor-acc")
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
    }

    // MARK: - R6 정착 확인

    @Test func borrowedSettleVerdicts() {
        #expect(BorrowRecovery.borrowedSettle(c: Self.donor, p: Self.home) == .steady)
        #expect(BorrowRecovery.borrowedSettle(c: Self.donorRotated, p: Self.home) == .steady)
        #expect(BorrowRecovery.borrowedSettle(c: Self.home, p: Self.home) == .dispute(.lane))
        #expect(BorrowRecovery.borrowedSettle(c: Self.homeRefreshed, p: Self.home) == .dispute(.lane))
    }

    @Test func returningSettleVerdicts() {
        let verdict = { (c: Data, attempt: Int64) in
            BorrowRecovery.returningSettle(c: c, p: Self.home, s: Self.donor, attempt: attempt)
        }
        #expect(verdict(Self.home, 0) == .publish)
        #expect(verdict(Self.homeRefreshed, 0) == .publish)
        #expect(verdict(Self.donor, 0) == .writeback(attempt: 1))
        #expect(verdict(Self.donor, 1) == .writeback(attempt: 2))
        #expect(verdict(Self.donor, 2) == .dispute(.lane))
        // 회전된 홈 grant 와 회전된 기증자 grant 는 어느 쪽과도 같은 grant 가 아니다.
        #expect(verdict(Self.homeRotated, 0) == .dispute(.lane))
        #expect(verdict(Self.donorRotated, 0) == .dispute(.lane))
    }

    @Test func borrowedSettleWaitsForTheDeadlineThenSteadies() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        fx.clock.advance(BorrowRecovery.settleSeconds - 1)
        let early = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(early.before == .borrowed(.settle) && early.after == .borrowed(.settle))

        fx.clock.advance(1)
        let settled = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(settled.after == .borrowed(.steady))
        let steady = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(steady.before == steady.after)
    }

    @Test func borrowedSettleWithHomeBackInTheLaneIsADisputeKeepingTheRecord() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        await fx.keychain.plant(Data(BorrowFixture.homeBlob.utf8), in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.settleSeconds)
        await #expect(throws: MutationFault.borrowSlotDisputed(BorrowDisputeReport(lane: .cc, phase: .borrowed(.settle),
                                                                                  slot: .lane))) {
            _ = try await fx.run(.reconcileBorrow(lane: .cc))
        }
        #expect(fx.phase == .borrowed(.settle))
    }

    /// 반환 정착 뒤 cc 가 회전된 grant 면(홈이든 기증자든) 분쟁이고 기록은 남는다.
    @Test(arguments: [("home-acc-3", "home-ref-3"), ("donor-acc-9", "donor-ref-9")])
    func rotatedGrantAfterReturnIsADispute(access: String, refresh: String) async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        _ = try await fx.run(.unborrow(lane: .cc))
        await fx.keychain.plant(Data(BorrowFixture.credential(access: access, refresh: refresh, expiresAt: 1).utf8),
                                in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.settleSeconds)
        await #expect(throws: MutationFault.self) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }
        #expect(fx.phase == .returning(.settle))
    }

    /// cc 가 기증자 grant 로 돌아가면 되쓰기부터 다시 하고, 세 번째에 기록을 둔 채 분쟁이다.
    @Test func returnAttemptsStopAtTheLimit() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        _ = try await fx.run(.unborrow(lane: .cc))
        for attempt in 1...2 {
            await fx.keychain.plant(Data(BorrowFixture.donorBlob.utf8), in: fx.liveSlot)
            fx.clock.advance(BorrowRecovery.settleSeconds)
            let back = try await fx.run(.reconcileBorrow(lane: .cc))
            #expect(back.after == .returning(.writeback))
            guard case .valid(let record) = fx.records.read() else { Issue.record("기록이 있어야 한다"); return }
            #expect(record.attempt == Int64(attempt))
            fx.clock.advance(BorrowRecovery.quietSeconds)
            let again = try await fx.run(.reconcileBorrow(lane: .cc))
            #expect(again.after == .returning(.settle))
            #expect(try await fx.access(fx.liveSlot) == "home-acc")
        }
        await fx.keychain.plant(Data(BorrowFixture.donorBlob.utf8), in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.settleSeconds)
        await #expect(throws: MutationFault.self) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }
        #expect(fx.phase == .returning(.settle))
    }

    // MARK: - 발행

    /// 발행이 어떤 오류로 실패하든 단계를 유지하고 다음 진행이 다시 발행한다.
    @Test(arguments: FakeBorrowPublisher.allPublishErrors.indices)
    func publishFailureKeepsThePhase(index: Int) async throws {
        let fx = try BorrowFixture(trash: trash)
        var record = BorrowRecordTests.record(.returning(.publish))
        record.writtenAtEpoch = fx.clock.now
        fx.records.set(.valid(record))
        fx.publisher.fail(with: FakeBorrowPublisher.allPublishErrors[index])
        await #expect(throws: MutationFault.borrowStepFailed(.publishFailed)) {
            _ = try await fx.run(.reconcileBorrow(lane: .cc))
        }
        #expect(fx.phase == .returning(.publish))

        fx.publisher.fail(with: nil)
        let done = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(done.after == BorrowPhase.none)
        #expect(fx.publisher.publishCount == 2)
    }

    // MARK: - 연쇄

    /// 완전한 반환 뒤에 새 차용이 된다. 반환이 끝나기 전의 새 차용은 `recordBusy` 다.
    @Test func fullReturnThenANewBorrow() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        _ = try await fx.run(.unborrow(lane: .cc))
        await #expect(throws: MutationFault.borrowRefused(.recordBusy)) { try await fx.borrow() }

        fx.clock.advance(BorrowRecovery.settleSeconds)
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.publish))
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == BorrowPhase.none)

        let again = try await fx.borrow()
        #expect(again.after == .borrowed(.settle))
        #expect(try await fx.access(fx.liveSlot) == "donor-acc")
    }

    // MARK: - 기록 재구성과 손상

    @Test func orphanBorrowBindingIsReconstructed() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        fx.records.set(.absent)
        let rebuilt = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(rebuilt.before == BorrowPhase.none && rebuilt.after == .borrowed(.steady))
        guard case .valid(let record) = fx.records.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(record.home == "work" && record.donor?.id == "u1" && record.triggerWindow == .manual)
        #expect(record.laneConfigDir == fx.laneDirectory)
    }

    @Test func orphanWithoutTheHomeFileIsADisputeWritingNothing() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        fx.records.set(.absent)
        try FileManager.default.removeItem(at: HomeAdoption(layout: fx.env.vault).file)
        let attempts = fx.records.writeAttempts
        await #expect(throws: MutationFault.borrowSlotDisputed(BorrowDisputeReport(lane: .cc, phase: .none, slot: .lane))) {
            _ = try await fx.run(.reconcileBorrow(lane: .cc))
        }
        #expect(fx.records.writeAttempts == attempts)
    }

    @Test func consistentPoolIsIdle() async throws {
        let fx = try BorrowFixture(trash: trash)
        let idle = try await fx.run(.reconcileBorrow(lane: .cc))
        #expect(idle.before == BorrowPhase.none && idle.after == BorrowPhase.none)
        fx.records.set(.corrupt)
        await #expect(throws: MutationFault.borrowRefused(.recordCorrupt)) {
            _ = try await fx.run(.reconcileBorrow(lane: .cc))
        }
        #expect(await fx.keychain.spawnCount == 0)
    }
}
