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

    /// 공유에서 옮김으로의 전환(`borrowed/convert`)도 기증자 슬롯을 비우는 쓰기를 쥐므로 창 단계다. 공유 중인
    /// `borrowed/shared` 는 아니다.
    static let windowPhases: [BorrowPhase] = [.intent(.park), .intent(.inject), .intent(.empty),
                                              .borrowed(.convert), .returning(.writeback), .returning(.reinject)]

    @Test func windowPhasesAreExactlyTheSix() {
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
        // 차용 중 레인 문서는 기증자의 것이다.
        let verdict = { (c: Data) in
            BorrowRecovery.borrowedSettle(Self.lane(c: c, p: Self.home, s: Self.empty, docs: Self.donorDocs))
        }
        #expect(verdict(Self.donor) == .steady)
        #expect(verdict(Self.donorRotated) == .steady)
        #expect(verdict(Self.home) == .dispute(.lane))
        #expect(verdict(Self.homeRefreshed) == .dispute(.lane))
    }

    @Test func returningSettleVerdicts() {
        // 반환 뒤 레인 문서는 홈의 것이다.
        let verdict = { (c: Data, attempt: Int64) in
            BorrowRecovery.returningSettle(Self.lane(c: c, p: Self.home, s: Self.donor), attempt: attempt)
        }
        #expect(verdict(Self.home, 0) == .publish)
        #expect(verdict(Self.homeRefreshed, 0) == .publish)
        #expect(verdict(Self.donor, 0) == .writeback(attempt: 1))
        #expect(verdict(Self.donor, 1) == .writeback(attempt: 2))
        #expect(verdict(Self.donor, 2) == .dispute(.lane))
        #expect(verdict(Self.stranger, 0) == .dispute(.lane))
        // 회전된 grant 는 어느 쪽과도 같은 grant 가 아니다. 홈 계보 회전은 계보 조건을 모두 통과하면 발행이고,
        // 기증자 계보 회전은 기증자가 기준 시각 뒤 여유 안에 만료되므로 분쟁이다.
        let quiet = { (c: Data) in
            BorrowRecovery.returningSettle(Self.lane(c: c), attempt: 0)
        }
        #expect(quiet(Self.rotatedLive) == .publish)
        #expect(quiet(Self.donorRotated) == .dispute(.lane))
        #expect(BorrowRecovery.returningSettle(Self.lane(c: Self.donorRotatedLive, s: Self.donorExpiring),
                                               attempt: 0) == .dispute(.lane))
        // 옛 회전 상수(만료 1)는 홈 사본보다 새롭지 않다.
        #expect(BorrowRecovery.returningSettle(Self.lane(c: Self.homeRotated), attempt: 0) == .dispute(.lane))
    }

    // MARK: - 계보 판정 (U11)

    /// 기준 시각. 기증자 정숙과 만료 시각은 이것에서 잰다.
    private static let anchor = BorrowFixture.epoch

    private static func live(_ access: String, _ refresh: String, in seconds: Int64) -> Data {
        Data(BorrowFixture.credential(access: access, refresh: refresh, expiresAt: (anchor + seconds) * 1000).utf8)
    }

    /// 홈 사본 — 기준 뒤 한 시간에 만료된다.
    private static let parkedLive = live("home-acc", "home-ref", in: 3_600)
    /// 회전된 홈 — 두 토큰이 모두 새 값이고 홈 사본보다 늦게 만료된다.
    private static let rotatedLive = live("home-acc-R", "home-ref-R", in: 28_800)
    /// 기준 뒤 여유(600초)보다 늦게 만료되는 기증자.
    private static let donorQuiet = live("donor-acc", "donor-ref", in: 3_600)
    /// 기준 뒤 여유 안에 만료되는 기증자.
    private static let donorExpiring = live("donor-acc", "donor-ref", in: 300)
    /// 레인 CLI 가 회전시킨 기증자 계보 grant.
    private static let donorRotatedLive = live("donor-acc-9", "donor-ref-9", in: 28_800)
    private static let homeDocs = ("uuid-home", "uuid-home")
    private static let donorDocs = ("uuid-donor", "uuid-donor")

    private static func lane(c: Data = rotatedLive, p: Data = parkedLive, s: Data = donorQuiet,
                             docs: (String, String) = homeDocs, home: String = "uuid-home",
                             donor: String = "uuid-donor") -> BorrowRecovery.LaneReading {
        BorrowRecovery.LaneReading(c: c, p: p, s: s, laneUuidBefore: docs.0, laneUuidAfter: docs.1,
                                   homeUuid: home, donorUuid: donor, anchorEpoch: anchor)
    }

    struct LineageCell: Sendable, CustomTestStringConvertible {
        let name: String
        let reading: BorrowRecovery.LaneReading
        let expected: BorrowRecovery.Lineage
        var testDescription: String { name }
    }

    static let lineageCells: [LineageCell] = {
        var cells: [LineageCell] = []
        func add(_ name: String, _ reading: BorrowRecovery.LaneReading, _ expected: BorrowRecovery.Lineage) {
            cells.append(LineageCell(name: name, reading: reading, expected: expected))
        }
        // 모든 조건이 통과하는 구석만 회전된 홈이다.
        add("모두 통과", lane(), .home(.rotation))
        // 기존 grant 일치 두 갈래가 먼저 돈다.
        add("홈 사본과 같은 grant", lane(c: parkedLive), .home(.grant))
        add("홈 사본과 같은 grant·기증자 문서", lane(c: parkedLive, docs: donorDocs), .home(.grant))
        add("기증자와 같은 grant", lane(c: donorQuiet), .donor)
        add("기증자 빈 봉투면 기증자 갈래를 건너뜀", lane(c: empty, s: empty), .homeUnproven(.laneNotLive))
        // 문서 축.
        add("문서 기증자", lane(docs: donorDocs), .notHome)
        add("문서 다른 계정", lane(docs: ("uuid-other", "uuid-other")), .notHome)
        add("문서 빈 값", lane(docs: ("", "")), .notHome)
        add("문서 두 읽기 사이 바뀜", lane(docs: ("uuid-home", "uuid-other")), .homeUnproven(.documentMoved))
        add("문서 두 읽기 사이 홈이 됨", lane(docs: ("uuid-donor", "uuid-home")), .homeUnproven(.documentMoved))
        add("홈 사본 uuid 빈 값", lane(home: ""), .notHome)
        // 홈과 기증자가 같은 계정.
        add("홈=기증자", lane(donor: "uuid-home"), .homeUnproven(.aliasedAccounts))
        // 기증자 축.
        add("기증자 여유 초과 만료", lane(s: live("donor-acc", "donor-ref", in: 601)), .home(.rotation))
        add("기증자 여유 경계", lane(s: live("donor-acc", "donor-ref", in: 600)), .homeUnproven(.donorNotQuiet))
        add("기증자 여유 이하 만료", lane(s: donorExpiring), .homeUnproven(.donorNotQuiet))
        add("기증자 빈 봉투", lane(s: empty), .homeUnproven(.donorNotQuiet))
        add("기증자 죽음", lane(s: Data(BorrowFixture.credential(access: "", refresh: "", expiresAt: 0).utf8)),
            .homeUnproven(.donorNotQuiet))
        // cc 축.
        add("cc 홈 사본보다 오래됨", lane(c: live("home-acc-R", "home-ref-R", in: 1_800)), .homeUnproven(.notNewer))
        add("cc 홈 사본과 같은 만료", lane(c: live("home-acc-R", "home-ref-R", in: 3_600)), .homeUnproven(.notNewer))
        add("cc 죽음", lane(c: Data(BorrowFixture.credential(access: "", refresh: "", expiresAt: 0).utf8)),
            .homeUnproven(.laneNotLive))
        add("cc idp 토큰", lane(c: Data(#"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":\#((anchor + 28_800) * 1000),"idpRefreshToken":"i"}}"#.utf8)),
            .homeUnproven(.laneNotLive))
        // 홈 사본 축.
        add("홈 사본 죽음", lane(p: Data(BorrowFixture.credential(access: "", refresh: "", expiresAt: 0).utf8)),
            .homeUnproven(.parkedNotLive))
        add("홈 사본 빈 객체", lane(p: Data(#"{"claudeAiOauth":{}}"#.utf8)), .homeUnproven(.parkedNotLive))
        // 이름 붙인 잔여 거짓 양성 — 기증자 계보 grant 가 홈 문서 뒤에 있고 기증자가 기준 뒤 여유 넘게 새로
        // 발급된 grant 를 쥐면, 로컬 판독으로는 홈과 가를 수 없어 회전된 홈으로 읽힌다. 이 칸이 나타내는 것은
        // 모델 밖 쓰기 주체가 남긴 grant 와, 갱신 잠금이 막지 못하는 남은 경로(잠금 인계, 옛 빌드의 재주입이
        // 남긴 묶인 기록)다. 재주입과 레인 CLI 갱신의 경합으로 이 칸에 들어오는 길은 재주입의 갱신 잠금이 막는다.
        add("잔여 거짓 양성 — 기증자 계보와 새로 발급된 기증자",
            lane(c: donorRotatedLive, s: live("donor-acc-N", "donor-ref-N", in: 28_800)), .home(.rotation))
        // 기증자 슬롯은 판정마다 새로 읽힌다. 기증자 레인이 cc 의 기증자 계보 grant 와 같은 리프레시 토큰으로
        // 갱신하면 새 기증자 슬롯은 그 grant 와 같은 grant 라 기증자 갈래가 잡는다.
        add("기증자 계보와 같은 리프레시로 갱신된 기증자",
            lane(c: donorRotatedLive, s: live("donor-acc-10", "donor-ref-9", in: 28_800)), .donor)
        return cells
    }()

    @Test(arguments: lineageCells)
    func lineageCell(_ cell: LineageCell) {
        #expect(BorrowRecovery.lineage(cell.reading) == cell.expected)
    }

    @Test func lineageCellsAreUnique() {
        #expect(Set(Self.lineageCells.map(\.name)).count == Self.lineageCells.count)
    }

    /// 기증자 정숙 단계는 레인 CLI 의 만기 갱신 창이 정숙 여유 안에 든다는 데 기댄다 — 기준 시각 전에
    /// 시작된 만기 갱신의 출발 세대는 기준 시각 뒤 그 창 안에 만료되므로 여유가 그것을 잡는다.
    @Test func cliRefreshWindowFitsInsideTheQuietMargin() {
        #expect(LoginJudgePolicy.cliRefreshWindow <= .seconds(BorrowRecovery.outgoingMarginSeconds))
    }

    // MARK: - 되쓰기 가드 (U5)

    @Test func writeBackAllowedTable() {
        let allowed = { (reading: BorrowRecovery.LaneReading) in BorrowRecovery.writeBackAllowed(reading) }
        // (가) 기증자 문서 뒤에서 홈 사본과 같은 grant 가 아니면 쓴다 — 갱신된 기증자 grant.
        #expect(allowed(Self.lane(c: Self.donorRotatedLive, s: Self.empty, docs: Self.donorDocs)))
        #expect(allowed(Self.lane(c: Self.donorRefreshed, p: Self.home, s: Self.empty, docs: Self.donorDocs)))
        // (가) 의 거절 — cc 가 홈 사본과 같은 grant.
        #expect(!allowed(Self.lane(c: Self.parkedLive, s: Self.empty, docs: Self.donorDocs)))
        // 홈 문서 뒤의 회전된 홈은 기증자 슬롯에 쓰지 않는다.
        #expect(!allowed(Self.lane(c: Self.rotatedLive, s: Self.empty)))
        #expect(!allowed(Self.lane(c: Self.rotatedLive, s: Self.donorQuiet)))
        // 다른 계정 문서와 낯선 grant.
        #expect(!allowed(Self.lane(c: Self.stranger, s: Self.empty, docs: ("uuid-other", "uuid-other"))))
        // (나) 정착이 부른 재시도 — 홈 문서 뒤에서 cc 가 기증자와 같은 grant.
        #expect(allowed(Self.lane(c: Self.donorQuiet, s: Self.donorQuiet)))
        #expect(allowed(Self.lane(c: Self.donorRefreshed, p: Self.home, s: Self.donor)))
        // (나) 의 거절 — 기증자 슬롯이 빈 봉투.
        #expect(!allowed(Self.lane(c: Self.empty, s: Self.empty)))
        // 두 문서 읽기 사이에 기증자에서 홈으로 바뀌면 (가) 가 아니다.
        #expect(!allowed(Self.lane(c: Self.donorRotatedLive, s: Self.empty, docs: ("uuid-donor", "uuid-home"))))
        // 빈 uuid 와 같은 계정.
        #expect(!allowed(Self.lane(c: Self.donorRotatedLive, s: Self.empty, docs: ("", ""), donor: "")))
        #expect(!allowed(Self.lane(c: Self.donorRotatedLive, s: Self.empty, docs: Self.donorDocs, home: "")))
        #expect(!allowed(Self.lane(c: Self.donorQuiet, s: Self.donorQuiet, home: "uuid-home", donor: "uuid-home")))
    }

    // MARK: - 정체 (U9)

    @Test(arguments: BorrowPhase.allPhases)
    func stalledByPhaseAndBoundary(phase: BorrowPhase) {
        var record = BorrowRecordTests.record(phase)
        record.writtenAtEpoch = Self.anchor
        record.notBeforeEpoch = nil
        let progressing: Bool
        switch phase {
        case .intent, .borrowed(.settle), .borrowed(.convert), .returning(.writeback), .returning(.reinject),
             .returning(.settle):
            progressing = true
        case .none, .borrowed(.steady), .borrowed(.shared), .returning(.publish):
            progressing = false
        }
        #expect(!BorrowRecovery.stalled(record, now: Self.anchor + 600))
        #expect(BorrowRecovery.stalled(record, now: Self.anchor + 601) == progressing)
        // 정착 기한이 있으면 그 뒤부터 잰다.
        record.notBeforeEpoch = Self.anchor + BorrowRecovery.settleSeconds
        #expect(!BorrowRecovery.stalled(record, now: Self.anchor + 660))
        #expect(BorrowRecovery.stalled(record, now: Self.anchor + 661) == progressing)
    }

    // MARK: - 지금 형식의 기록 (U2)

    /// 새 빌드 이전에 쓰인 `returning/settle` 기록이 형식 변경 없이 그대로 읽힌다.
    @Test func currentFormatRecordLiteralDecodes() {
        let literal = """
            {
              "schema": "cc-lane-borrow v1",
              "state": "returning",
              "lane_config_dir": "/fixture/.claude-cc",
              "donor": {"id": "u1", "config_dir": "/fixture/.claude-u1",
                        "group": [{"id": "u1", "config_dir": "/fixture/.claude-u1"}]},
              "trigger_window": "five_hour",
              "home_windows": {"five_hour": {"utilization_bp": 9800, "resets_at_epoch": 1790420000},
                               "seven_day": {"utilization_bp": null, "resets_at_epoch": null}},
              "since_epoch": 1790416800,
              "nonce": "7f3c9a1e5b2d4c6f8091a2b3c4d5e6f7",
              "written_at_epoch": 1790420000,
              "home": "work",
              "stage": "returning/settle",
              "not_before_epoch": 1790420060,
              "attempt": 0
            }
            """
        let expected = BorrowRecord(
            phase: .returning(.settle), laneConfigDir: "/fixture/.claude-cc",
            donor: BorrowRecordDonor(id: "u1", configDir: "/fixture/.claude-u1",
                                     group: [BorrowGroupMember(id: "u1", configDir: "/fixture/.claude-u1")]),
            triggerWindow: .fiveHour,
            homeWindows: BorrowHomeWindows(
                fiveHour: BorrowWindowReading(utilizationBP: 9_800, resetsAtEpoch: 1_790_420_000),
                sevenDay: .unknown),
            home: "work", sinceEpoch: 1_790_416_800, nonce: "7f3c9a1e5b2d4c6f8091a2b3c4d5e6f7",
            writtenAtEpoch: 1_790_420_000, notBeforeEpoch: 1_790_420_060, attempt: 0)
        #expect(BorrowRecordCodec.decode(Data(literal.utf8)) == .valid(expected))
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

    /// 반환 정착 뒤 cc 가 회전된 기증자 계보 grant 면 분쟁이고 기록은 남는다. 기증자 슬롯의 사본이 기록
    /// 시각 뒤 여유 안에 만료되므로 레인 CLI 가 기증자 grant 를 갱신했을 수 있다.
    @Test func rotatedGrantAfterReturnIsADispute() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        fx.clock.advance(3_300)
        _ = try await fx.run(.unborrow(lane: .cc))
        await fx.keychain.plant(Data(BorrowFixture.credential(
            access: "donor-acc-9", refresh: "donor-ref-9", expiresAt: (BorrowFixture.epoch + 28_800) * 1000).utf8),
                                in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.settleSeconds)
        await #expect(throws: MutationFault.self) { _ = try await fx.run(.reconcileBorrow(lane: .cc)) }
        #expect(fx.phase == .returning(.settle))
    }

    /// 반환 정착 뒤 cc 가 회전된 홈 grant 면 발행으로 간다.
    @Test func rotatedHomeGrantAfterReturnPublishes() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        _ = try await fx.run(.unborrow(lane: .cc))
        await fx.keychain.plant(Data(BorrowFixture.credential(
            access: "home-acc-3", refresh: "home-ref-3", expiresAt: (BorrowFixture.epoch + 28_800) * 1000).utf8),
                                in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.settleSeconds)
        #expect(try await fx.run(.reconcileBorrow(lane: .cc)).after == .returning(.publish))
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

/// 공유 판정 — 시작·종료 여유, 동기화 방향, 공유 반환의 되쓰기 허용. 만료는 가린 투영으로만 읽는다.
@Suite(.offPool) struct BorrowRecoveryShareTests {
    private static let now: Int64 = 1_800_000_000

    /// 지금에서 `seconds` 뒤 만료되는 grant.
    private static func grant(in seconds: Int64, _ tag: String = "g") -> Data {
        Data(BorrowFixture.credential(access: "acc-\(tag)", refresh: "ref-\(tag)",
                                      expiresAt: (now + seconds) * 1000).utf8)
    }

    private static let emptied = Data(#"{"mcpOAuth":{"donor":"stays"}}"#.utf8)
    private static let dead = Data(BorrowFixture.credential(access: "", refresh: "", expiresAt: 0).utf8)

    @Test func shareStartNeedsTheStartMargin() {
        let margin = BorrowPolicyConfig.shareStartMarginSeconds
        #expect(BorrowRecovery.shareStartAllowed(donor: Self.grant(in: margin), now: Self.now))
        #expect(!BorrowRecovery.shareStartAllowed(donor: Self.grant(in: margin - 1), now: Self.now))
        #expect(!BorrowRecovery.shareStartAllowed(donor: Self.emptied, now: Self.now))
        #expect(!BorrowRecovery.shareStartAllowed(donor: Self.dead, now: Self.now))
    }

    @Test func shareEndsBelowTheEndMargin() {
        let margin = BorrowPolicyConfig.shareEndMarginSeconds
        #expect(!BorrowRecovery.shareEnding(lane: Self.grant(in: margin), now: Self.now))
        #expect(BorrowRecovery.shareEnding(lane: Self.grant(in: margin - 1), now: Self.now))
        #expect(BorrowRecovery.shareEnding(lane: Self.emptied, now: Self.now))
        #expect(BorrowRecovery.shareEnding(lane: Self.dead, now: Self.now))
    }

    /// 더 새것은 두 사본이 모두 살아 있고 레인 문서가 두 번 읽어 모두 기증자일 때 엄격히 늦게 만료되는 쪽이다.
    @Test func syncDirectionNeedsTheDonorDocumentAndAStrictlyNewerCopy() {
        func sync(_ c: Data, _ s: Data, before: String = "uuid-donor", after: String = "uuid-donor",
                  donor: String = "uuid-donor") -> BorrowShareSync? {
            BorrowRecovery.shareSync(lane: c, donor: s, laneUuidBefore: before, laneUuidAfter: after, donorUuid: donor)
        }
        let older = Self.grant(in: 3_600, "o"), newer = Self.grant(in: 7_200, "n")
        #expect(sync(newer, older) == .laneToDonor)
        #expect(sync(older, newer) == .donorToLane)
        #expect(sync(older, Self.grant(in: 3_600, "x")) == nil)
        #expect(sync(newer, older, before: "uuid-home") == nil)
        #expect(sync(newer, older, after: "uuid-home") == nil)
        #expect(sync(newer, older, before: "", after: "", donor: "") == nil)
        #expect(sync(newer, Self.emptied) == nil)
        #expect(sync(Self.emptied, newer) == nil)
    }

    private static let unreadable = Data(#"{"claudeAiOauth":"not-a-grant"}"#.utf8)

    /// 공유 반환은 기증자 슬롯이 빈 봉투이거나 cc 사본이 엄격히 늦게 만료될 때만 되쓴다. 살아 있지 않은 기증자
    /// 사본은 cc 사본이 살아 있고 레인 문서가 두 번 모두 기증자일 때만 덮는다.
    @Test func writeBackOnlyOverAnEmptyOrOlderDonorCopy() {
        func allowed(_ c: Data, _ s: Data, before: String = "uuid-donor", after: String = "uuid-donor",
                     donor: String = "uuid-donor") -> Bool {
            BorrowRecovery.shareWriteBackAllowed(lane: c, donor: s, laneUuidBefore: before, laneUuidAfter: after,
                                                 donorUuid: donor)
        }
        let older = Self.grant(in: 3_600, "o"), newer = Self.grant(in: 7_200, "n")
        #expect(allowed(newer, Self.emptied))
        #expect(allowed(newer, older))
        #expect(!allowed(older, Self.grant(in: 3_600, "x")))
        #expect(!allowed(older, newer))
        #expect(!allowed(Self.dead, older))
        #expect(allowed(newer, Self.dead))
        #expect(allowed(newer, Self.unreadable))
        #expect(!allowed(newer, Self.dead, before: "uuid-home"))
        #expect(!allowed(newer, Self.dead, after: "uuid-home"))
        #expect(!allowed(newer, Self.dead, before: "", after: "", donor: ""))
        #expect(!allowed(Self.dead, Self.dead))
    }

    /// 전환의 비우기는 cc 가 기증자 grant 를 쥐었다는 양성 증명이 있을 때만이다 — 레인 문서가 두 번 모두
    /// 기증자이고, cc 가 살아 있으며, 같은 grant 이거나 기증자 사본보다 늦지 않게 만료된다.
    @Test func conversionEmptiesOnlyOnAPositiveProof() {
        func proven(_ c: Data, _ s: Data, before: String = "uuid-donor", after: String = "uuid-donor",
                    donor: String = "uuid-donor") -> Bool {
            BorrowRecovery.shareConvertProven(lane: c, donor: s, laneUuidBefore: before, laneUuidAfter: after,
                                              donorUuid: donor)
        }
        let older = Self.grant(in: 3_600, "o"), newer = Self.grant(in: 7_200, "n")
        #expect(proven(older, older))
        #expect(proven(newer, older))
        #expect(proven(older, Self.grant(in: 3_600, "x")))
        #expect(proven(newer, Self.dead))
        #expect(!proven(older, newer))
        #expect(!proven(Self.dead, newer))
        #expect(!proven(Self.unreadable, newer))
        #expect(!proven(Self.dead, Self.dead))
        #expect(!proven(older, older, before: "uuid-alt", after: "uuid-alt"))
        #expect(!proven(older, older, before: "uuid-home"))
        #expect(!proven(older, older, before: "", after: ""))
        #expect(!proven(older, older, donor: ""))
    }

    /// 전환은 기증자 사본이 살아 있고 더 새것이거나 cc 사본이 살아 있지 않을 때 먼저 기증자 사본을 cc 에 넣는다.
    @Test func conversionInjectsALiveDonorCopyOverAnOlderOrDeadLane() {
        func inject(_ c: Data, _ s: Data, before: String = "uuid-donor") -> Bool {
            BorrowRecovery.shareConvertInject(lane: c, donor: s, laneUuidBefore: before, laneUuidAfter: "uuid-donor",
                                              donorUuid: "uuid-donor")
        }
        let older = Self.grant(in: 3_600, "o"), newer = Self.grant(in: 7_200, "n")
        #expect(inject(older, newer))
        #expect(inject(Self.dead, older))
        #expect(inject(Self.unreadable, older))
        #expect(!inject(newer, older))
        #expect(!inject(older, Self.grant(in: 3_600, "x")))
        #expect(!inject(Self.dead, Self.dead))
        #expect(!inject(Self.dead, older, before: "uuid-alt"))
    }
}
