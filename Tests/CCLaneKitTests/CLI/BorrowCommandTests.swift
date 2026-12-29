import Foundation
import Testing
@testable import CCLaneKit

/// `cc-lane borrow` 동사의 판단과 결과 사상. 조정자·기록 판독기·스위치·인벤토리·사용량을 주입한다.
@Suite struct BorrowCommandTests {
    private typealias F = BorrowPolicyFixture

    // MARK: 대역

    /// 받은 요청을 남기고, 의도마다 시험이 정한 결과를 돌려준다.
    private final class ScriptedSubmitter: BorrowSubmitting, @unchecked Sendable {
        private let lock = NSLock()
        private var received: [MutationRequest] = []
        private let respond: @Sendable (MutationIntent) -> MutationOutcome

        init(_ respond: @escaping @Sendable (MutationIntent) -> MutationOutcome) {
            self.respond = respond
        }

        var intents: [MutationIntent] { lock.withLock { received.map(\.intent) } }
        var requests: [MutationRequest] { lock.withLock { received } }

        func submit(_ request: MutationRequest) async -> MutationOutcome {
            lock.withLock { received.append(request) }
            return respond(request.intent)
        }
    }

    private final class FakeFlag: BorrowSwitchControlling, @unchecked Sendable {
        private let lock = NSLock()
        private var enabled: Bool
        private var sets: [Bool] = []
        private let failing: Bool

        init(_ enabled: Bool, failing: Bool = false) {
            self.enabled = enabled
            self.failing = failing
        }

        var writes: [Bool] { lock.withLock { sets } }

        func isEnabled() -> Bool { lock.withLock { enabled } }

        func setEnabled(_ value: Bool) throws(BorrowSwitchError) {
            if failing { throw .writeFailed("fixture") }
            lock.withLock {
                sets.append(value)
                enabled = value
            }
        }
    }

    private struct FakeInventory: BorrowInventorySource {
        let rows: [InventoryAccount]?
        func accounts() -> [InventoryAccount]? { rows }
    }

    private struct FakeUsage: BorrowUsageSource {
        let data: Data?
        func read() -> Data? { data }
    }

    private struct FakePool: BorrowPoolSource {
        let pool: PoolFile?
        func read() -> PoolFile? { pool }
    }

    /// 정한 분류를 돌려주고, 받은 그룹과 경계를 남긴다.
    private final class FakeLeases: BorrowLeaseSource, @unchecked Sendable {
        private let lock = NSLock()
        private let answer: RouterLeaseClassification
        private var asked: [(group: [BorrowGroupMember], bound: Int64?)] = []

        init(_ answer: RouterLeaseClassification) {
            self.answer = answer
        }

        var calls: [(group: [BorrowGroupMember], bound: Int64?)] { lock.withLock { asked } }

        func classify(group: [BorrowGroupMember], toleratingGrantsWrittenBy bound: Int64?) -> RouterLeaseClassification {
            lock.withLock { asked.append((group, bound)) }
            return answer
        }

        func liveWaits() -> [BorrowLiveWait]? { [] }
    }

    /// 정한 생존 신호를 돌려준다.
    private struct FakeControllerSignal: BorrowControllerSignalSource {
        let value: BorrowControllerSignal
        func signal(now: Int64) -> BorrowControllerSignal { value }
    }

    /// 동의 기록 대역. 정한 고지에 현재 판 동의가 있고, 기록하면 그 고지가 더해진다.
    private final class FakeConsent: ConsentRecording, @unchecked Sendable {
        private let lock = NSLock()
        private var current: Set<RiskNoticeID>
        private var recorded: [RiskNoticeID] = []
        private let failure: FeatureConfigError?

        init(_ current: Set<RiskNoticeID>, failure: FeatureConfigError? = nil) {
            self.current = current
            self.failure = failure
        }

        var records: [RiskNoticeID] { lock.withLock { recorded } }

        func hasCurrent(_ id: RiskNoticeID) -> Bool { lock.withLock { current.contains(id) } }

        func record(_ id: RiskNoticeID, at date: Date) throws(FeatureConfigError) {
            if let failure { throw failure }
            lock.withLock {
                recorded.append(id)
                current.insert(id)
            }
        }
    }

    private struct Rig {
        let core: BorrowCommandCore
        let submitter: ScriptedSubmitter
        let flag: FakeFlag
        let records: InMemoryBorrowRecordStore
        let leases: FakeLeases
        let audit: InMemoryAuditLog
        let consent: FakeConsent
    }

    private static let inventory = [F.ccAccount, F.account("u3"), F.account("u4"), F.account("me", reserved: true)]

    private static var usage: Data {
        F.encode(F.snapshot(writtenAt: F.now - 10, [
            F.row("cc", org: "org-home-hash", five: F.window(0.95, observed: Double(F.now - 10)), seven: nil),
            F.row("u3", org: "org-donor-hash", five: F.window(0.2, observed: Double(F.now - 10)), seven: nil),
        ]))
    }

    /// 기본 응답: 차용은 `borrowed/settle` 로, 반환은 `returning/writeback` 으로, 복구는 할 일 없이, 결합은 성공.
    private static func defaultOutcome(_ intent: MutationIntent) -> MutationOutcome {
        switch intent {
        case .borrow(_, let donor):
            return .borrowTransitioned(BorrowTransition(lane: .cc, before: .none, after: .borrowed(.settle),
                                                        donorID: donor.id, notBeforeEpoch: F.now + 60))
        case .unborrow:
            return .borrowTransitioned(BorrowTransition(lane: .cc, before: .borrowed(.steady),
                                                        after: .returning(.writeback), donorID: "u3",
                                                        notBeforeEpoch: nil))
        case .reconcileBorrow:
            return .borrowTransitioned(BorrowTransition(lane: .cc, before: .intent(.park), after: .none,
                                                        donorID: nil, notBeforeEpoch: nil))
        case .migrate:
            return .applied(binding)
        default:
            return .fault(.borrowRefused(.wiringAbsent))
        }
    }

    private static let binding = LaneBinding(lane: .cc, slug: "cc", boundAccountUuid: "uuid-secret-home",
                                             generationAfter: 3)

    private static func rig(record: BorrowRecordRead = .absent, enabled: Bool = true, flagFails: Bool = false,
                            inventory: [InventoryAccount]? = inventory, usage: Data? = usage,
                            pool: PoolFile? = PoolFile(),
                            leases: RouterLeaseClassification = .free, signal: BorrowControllerSignal = .live,
                            pins: [BorrowVisualPin]? = [],
                            consented: Set<RiskNoticeID> = Set(RiskNoticeID.allCases),
                            consentFailure: FeatureConfigError? = nil,
                            respond: @escaping @Sendable (MutationIntent) -> MutationOutcome = defaultOutcome)
        -> Rig {
        let submitter = ScriptedSubmitter(respond)
        let flag = FakeFlag(enabled, failing: flagFails)
        let records = InMemoryBorrowRecordStore(record)
        let fakeLeases = FakeLeases(leases)
        let audit = InMemoryAuditLog()
        let consent = FakeConsent(consented, failure: consentFailure)
        let core = BorrowCommandCore(submitter: submitter, records: records, flag: flag,
                                     inventory: FakeInventory(rows: inventory), usage: FakeUsage(data: usage),
                                     pool: FakePool(pool: pool), leases: fakeLeases,
                                     controllerSignal: FakeControllerSignal(value: signal),
                                     visualPins: FixedVisualPins(pins: pins), audit: audit, consent: consent,
                                     clock: { F.now })
        return Rig(core: core, submitter: submitter, flag: flag, records: records, leases: fakeLeases, audit: audit,
                   consent: consent)
    }

    /// 결과 하나와 그 기대 토큰·종료 코드. `nil` 토큰은 성공이다.
    struct OutcomeCase: Sendable, CustomTestStringConvertible {
        let outcome: MutationOutcome
        let token: String?
        let exit: Int32

        init(_ outcome: MutationOutcome, _ token: String?, _ exit: Int32) {
            self.outcome = outcome
            self.token = token
            self.exit = exit
        }

        var testDescription: String { "\(token ?? "success") \(exit)" }
    }

    static func record(_ phase: BorrowPhase, trigger: BorrowTriggerWindow? = .fiveHour,
                               windows: BorrowHomeWindows = .unknown) -> BorrowRecordRead {
        let donor = phase == .none ? nil : BorrowRecordDonor(id: "u3", configDir: "/acct/u3",
                                                             group: [BorrowGroupMember(id: "u3", configDir: "/acct/u3")])
        return .valid(BorrowRecord(phase: phase, laneConfigDir: "/acct/cc", donor: donor,
                                   triggerWindow: phase == .none ? nil : trigger, homeWindows: windows,
                                   home: phase == .none ? nil : "cc", sinceEpoch: phase == .none ? 0 : F.now - 600,
                                   nonce: "0123456789abcdef0123456789abcdef", writtenAtEpoch: F.now - 600,
                                   notBeforeEpoch: nil, attempt: 0))
    }

    static let disputed = MutationOutcome.fault(.borrowSlotDisputed(
        BorrowDisputeReport(lane: .cc, phase: .intent(.park), slot: .parking)))

    private static func isReconcile(_ intent: MutationIntent) -> Bool {
        if case .reconcileBorrow(.cc) = intent { return true }
        return false
    }

    // MARK: status

    @Test func statusReadsWithoutSubmitting() {
        let windows = BorrowHomeWindows(fiveHour: BorrowWindowReading(utilizationBP: 9500, resetsAtEpoch: F.now + 3600),
                                        sevenDay: BorrowWindowReading(utilizationBP: 4000, resetsAtEpoch: F.now + 86_400))
        let rig = Self.rig(record: Self.record(.borrowed(.steady), trigger: .fiveHour, windows: windows))
        let status = rig.core.readStatus()
        #expect(status == BorrowStatus(stage: .phase(.borrowed(.steady)), donorID: "u3", sinceEpoch: F.now - 600,
                                       homeResetsAtEpoch: F.now + 3600, homeResetWindow: .fiveHour, enabled: true,
                                       interlockOpen: true))
        let report = rig.core.status()
        #expect(report.exit == 0)
        #expect(report.err.isEmpty)
        #expect(report.out == [
            "단계: borrowed/steady",
            "기증자: u3",
            "시작: \(BorrowCommandCore.timestamp(F.now - 600))",
            "홈 리셋: \(BorrowCommandCore.timestamp(F.now + 3600)) (five_hour)",
            "플래그: 켜짐",
            "인터록: 열림",
        ])
        #expect(rig.submitter.requests.isEmpty)
        #expect(rig.flag.writes.isEmpty)
        #expect(rig.records.writeAttempts == 0)
    }

    @Test func statusOfAbsentAndCorruptRecords() {
        let absent = Self.rig(record: .absent, enabled: false).core.readStatus()
        #expect(absent == BorrowStatus(stage: .phase(.none), donorID: nil, sinceEpoch: nil, homeResetsAtEpoch: nil,
                                       homeResetWindow: nil, enabled: false, interlockOpen: false))
        let corrupt = Self.rig(record: .corrupt, inventory: nil)
        #expect(corrupt.core.readStatus().stage == .corrupt)
        #expect(corrupt.core.readStatus().interlockOpen == false)
        #expect(corrupt.core.status().out.first == "단계: 손상")
        #expect(corrupt.submitter.requests.isEmpty)
    }

    @Test func statusOfNoneRecordShowsNoStartOrReset() {
        let report = Self.rig(record: Self.record(.none)).core.status()
        #expect(report.out.contains("시작: —"))
        #expect(report.out.contains("홈 리셋: —"))
        #expect(report.out.contains("기증자: 없음"))
    }

    /// 기록 시각만 바꾼 진행 단계 기록.
    private static func written(_ phase: BorrowPhase, at epoch: Int64, notBefore: Int64? = nil) -> BorrowRecordRead {
        guard case .valid(let record) = Self.record(phase) else { return .corrupt }
        return .valid(BorrowRecord(phase: record.phase, laneConfigDir: record.laneConfigDir, donor: record.donor,
                                   triggerWindow: record.triggerWindow, homeWindows: record.homeWindows,
                                   home: record.home, sinceEpoch: record.sinceEpoch, nonce: record.nonce,
                                   writtenAtEpoch: epoch, notBeforeEpoch: notBefore, attempt: 0))
    }

    /// 정체면 여섯 줄 뒤에 한 줄이 붙고, 분은 기록 시각에서 센다. 종료 코드는 0 이다.
    @Test func stalledRecordAppendsOneLine() {
        let report = Self.rig(record: Self.written(.returning(.settle), at: F.now - 1_500)).core.status()
        #expect(report.exit == 0)
        #expect(report.out.count == 7)
        #expect(report.out.last == "정체: returning/settle 에서 25분째 진행되지 않아 다음 차용이 막혀 있다")
        #expect(report.out.first == "단계: returning/settle")
    }

    /// 정체 경계는 600초를 넘을 때다. 정착 기한이 있으면 그 기한부터 센다. 발행 대기는 정체가 아니다.
    @Test func statusStaysSixLinesWhenNotStalled() {
        let cases: [BorrowRecordRead] = [
            Self.written(.returning(.settle), at: F.now - 600),
            Self.written(.borrowed(.settle), at: F.now - 1_000, notBefore: F.now - 500),
            Self.written(.returning(.publish), at: F.now - 9_000),
            Self.written(.borrowed(.steady), at: F.now - 9_000),
        ]
        for read in cases {
            #expect(Self.rig(record: read).core.status().out.count == 6)
        }
        #expect(Self.rig(record: Self.written(.returning(.settle), at: F.now - 601)).core.status().out.count == 7)
    }

    /// CLI 동사는 컨트롤러의 감속을 거치지 않고 부를 때마다 바로 판정한다. 분쟁 토큰과 종료 코드는 그대로다.
    @Test func verbsReconcileEveryCallDespiteDisputes() async {
        let rig = Self.rig(record: Self.record(.returning(.settle)), respond: { _ in Self.disputed })
        for _ in 0..<3 {
            let report = await rig.core.returnBorrow()
            #expect(report.exit == 3)
            #expect(report.err == [BorrowCommandCore.refusalLine("slot_disputed")])
        }
        #expect(rig.submitter.requests.count == 3)
        #expect(rig.submitter.requests.allSatisfy { Self.isReconcile($0.intent) })
    }

    // MARK: 복구 선행

    static let inProgress: [BorrowPhase] = BorrowPhase.Intent.allCases.map(BorrowPhase.intent)
        + [.borrowed(.settle)] + BorrowPhase.Returning.allCases.map(BorrowPhase.returning)

    @Test(arguments: inProgress)
    func mutatingVerbsReconcileFirstInProgress(_ phase: BorrowPhase) async {
        let start = Self.rig(record: Self.record(phase))
        _ = await start.core.start("u3")
        #expect(start.submitter.intents.count == 2)
        #expect(start.submitter.intents.first.map(Self.isReconcile) == true)

        let ret = Self.rig(record: Self.record(phase))
        _ = await ret.core.returnBorrow()
        #expect(ret.submitter.intents == [.reconcileBorrow(lane: .cc), .unborrow(lane: .cc)])

        let enable = Self.rig(record: Self.record(phase))
        _ = await enable.core.enable()
        #expect(enable.submitter.intents == [.reconcileBorrow(lane: .cc), .migrate(lane: .cc)])

        let disable = Self.rig(record: Self.record(phase))
        _ = await disable.core.disable()
        #expect(disable.submitter.intents == [.reconcileBorrow(lane: .cc)])
    }

    @Test(arguments: [BorrowRecordRead.absent, .corrupt, record(.none), record(.borrowed(.steady))])
    func settledRecordsAreNotReconciled(_ read: BorrowRecordRead) async {
        let rig = Self.rig(record: read)
        _ = await rig.core.returnBorrow()
        _ = await rig.core.disable()
        #expect(rig.submitter.intents == [.unborrow(lane: .cc)])
    }

    @Test func requestsComeFromTheCLIWithoutPrecondition() async {
        let rig = Self.rig(record: Self.record(.intent(.admit)))
        _ = await rig.core.start("u3")
        _ = await rig.core.enable()
        let requests = rig.submitter.requests
        #expect(requests.allSatisfy { $0.actor == .cli && $0.precondition == .none })
        #expect(requests.map(\.coalescingKey) == [.reconcileBorrow(.cc), .borrow(.cc), .reconcileBorrow(.cc),
                                                    .migrate(.cc)])
    }

    @Test func recoveryLinesPrecedeTheVerbResult() async {
        let report = await Self.rig(record: Self.record(.returning(.publish))).core.returnBorrow()
        #expect(report.exit == 0)
        #expect(report.out == ["단계 복구: intent/park → none", "borrowed/steady → returning/writeback (기증자 u3)"])
    }

    /// 복구가 잠금 경합으로 예산 안에 끝나지 않으면 미뤘다고 알리고 자기 의도를 낸다.
    @Test func lockBusyRecoveryIsDeferred() async {
        let rig = Self.rig(record: Self.record(.intent(.inject))) { intent in
            Self.isReconcile(intent) ? .fault(.lockHeldByOtherProcess(nil)) : Self.defaultOutcome(intent)
        }
        let report = await rig.core.returnBorrow()
        #expect(rig.submitter.intents == [.reconcileBorrow(lane: .cc), .unborrow(lane: .cc)])
        #expect(report.err == ["cc-lane: 단계 복구를 미뤘다: lock_busy"])
        #expect(report.exit == 0)
    }

    /// 복구가 실패나 롤백으로 끝나면 `start`·`return`·`enable` 은 자기 의도를 내지 않고 그 결과로 끝난다.
    static let failedRecoveries: [OutcomeCase] = [
        OutcomeCase(disputed, "slot_disputed", 3),
        OutcomeCase(.fault(.borrowStepFailed(.publishFailed)), "borrow_step_failed", 1),
        OutcomeCase(.fault(.rollbackFailedStateUnknown(RollbackFailure(lane: .cc, stage: "s", cause: .other("x")))),
                    "state_unknown", 4),
        OutcomeCase(.autoRolledBack(rollback), "auto_rolled_back", 1),
        OutcomeCase(.rolledBack(rollback), "rolled_back", 1),
    ]

    @Test(arguments: failedRecoveries)
    func failedRecoveryStopsTheVerb(_ row: OutcomeCase) async {
        let outcome = row.outcome
        let respond: @Sendable (MutationIntent) -> MutationOutcome = { intent in
            Self.isReconcile(intent) ? outcome : Self.defaultOutcome(intent)
        }
        for verb in [Verb.start, .return, .enable] {
            let rig = Self.rig(record: Self.record(.intent(.park)), respond: respond)
            let report = await verb.run(rig.core)
            #expect(rig.submitter.intents == [.reconcileBorrow(lane: .cc)], "\(verb)")
            #expect(report.exit == row.exit, "\(verb)")
            #expect(report.err == ["cc-lane: 거부: \(row.token ?? "")"], "\(verb)")
            #expect(rig.flag.writes.isEmpty, "\(verb)")
        }
    }

    /// `disable` 만 플래그를 끈 뒤 복구 결과의 토큰과 종료 코드를 낸다.
    @Test func disableTurnsTheFlagOffDespiteAFailedRecovery() async {
        let rig = Self.rig(record: Self.record(.intent(.park))) { intent in
            Self.isReconcile(intent) ? Self.disputed : Self.defaultOutcome(intent)
        }
        let report = await rig.core.disable()
        #expect(rig.flag.writes == [false])
        #expect(report.exit == 3)
        #expect(report.err == ["cc-lane: 거부: slot_disputed"])
        #expect(report.out == ["플래그: 꺼짐", BorrowCommandCore.returnGuidance])
    }

    private enum Verb: CustomStringConvertible {
        case start, `return`, enable

        func run(_ core: BorrowCommandCore) async -> BorrowCommandReport {
            switch self {
            case .start: return await core.start("u3")
            case .return: return await core.returnBorrow()
            case .enable: return await core.enable()
            }
        }

        var description: String {
            switch self {
            case .start: return "start"
            case .return: return "return"
            case .enable: return "enable"
            }
        }
    }

    // MARK: start

    @Test func startBorrowsFromTheNamedDonorWithManualTrigger() async throws {
        let rig = Self.rig(record: Self.record(.none))
        let report = await rig.core.start("u3")
        #expect(report == BorrowCommandReport(exit: 0, out: ["none → borrowed/settle (기증자 u3)"], err: []))
        guard case .borrow(let lane, let donor)? = rig.submitter.intents.first else {
            Issue.record("차용 의도가 아니다: \(rig.submitter.intents)")
            return
        }
        #expect(rig.submitter.intents.count == 1)
        #expect(lane == .cc)
        #expect(donor.id == "u3")
        #expect(donor.triggerWindow == .manual)
        let snapshot = try #require(BorrowUsageSnapshot.decode(Self.usage))
        #expect(donor == BorrowPolicy.donor(F.account("u3"), triggerWindow: .manual, snapshot: snapshot,
                                            laneRow: snapshot.row(id: "cc"), now: F.now))
    }

    /// 수동 차용 기록의 홈 사용률은 레인에 든 계정의 행에서 온다. 다른 계정이 묶였으면 그 계정의 행이고, 풀을
    /// 읽지 못하면 cc 행으로 대신하지 않고 모름이다.
    @Test func startTakesHomeWindowsFromTheAccountInTheLane() async throws {
        let usage = F.encode(F.snapshot(writtenAt: F.now - 10, [
            F.row("cc", org: "org-home-hash", five: F.window(0.95, observed: Double(F.now - 10)), seven: nil),
            F.row("me", org: "org-me-hash", five: F.window(0.4, observed: Double(F.now - 10)), seven: nil),
            F.row("u3", org: "org-donor-hash", five: F.window(0.2, observed: Double(F.now - 10)), seven: nil),
        ]))
        func homeWindows(_ pool: PoolFile?) async throws -> BorrowHomeWindows {
            let rig = Self.rig(record: Self.record(.none), usage: usage, pool: pool)
            #expect(await rig.core.start("u3").exit == 0)
            guard case .borrow(_, let donor)? = rig.submitter.intents.first else {
                throw FeatureConfigMissingIntent()
            }
            return donor.homeWindows
        }
        let bound = PoolFile(bindings: [PoolFile.Binding(lane: "cc", slug: "me", generation: 2)])
        #expect(try await homeWindows(bound).fiveHour.utilizationBP == 4000)
        #expect(try await homeWindows(PoolFile()).fiveHour.utilizationBP == 9500)
        #expect(try await homeWindows(nil) == .unknown)
    }

    private struct FeatureConfigMissingIntent: Error {}

    @Test func startRefusesWhenTheFlagIsOff() async {
        let rig = Self.rig(enabled: false)
        let report = await rig.core.start("u3")
        #expect(report == BorrowCommandReport(exit: 1, out: [], err: ["cc-lane: 거부: borrow_disabled"]))
        #expect(rig.submitter.intents.isEmpty)
    }

    @Test(arguments: [nil, Data("not json".utf8), usage(without: "u3")] as [Data?])
    func startRefusesUnusableUsage(_ usage: Data?) async {
        let rig = Self.rig(usage: usage)
        let report = await rig.core.start("u3")
        #expect(report == BorrowCommandReport(exit: 1, out: [], err: ["cc-lane: 거부: usage_unusable"]))
        #expect(rig.submitter.intents.isEmpty)
        #expect(rig.records.writeAttempts == 0)
    }

    static func usage(without id: String) -> Data {
        F.encode(F.snapshot(writtenAt: F.now - 10, [
            F.row("cc", org: "org-home-hash", five: F.window(0.95, observed: Double(F.now - 10)), seven: nil),
        ]))
    }

    /// `<id>` 의 문제는 잠금 없이, 복구보다 먼저 인자 오류다 — 진행 중 기록이 있어도 아무것도 내지 않는다.
    @Test(arguments: ["cc", "nobody", "me"])
    func startRejectsBadDonorIDsBeforeRecovery(_ id: String) async {
        let rig = Self.rig(record: Self.record(.intent(.park)))
        let report = await rig.core.start(id)
        #expect(report.exit == 2)
        #expect(report.out.isEmpty)
        #expect(report.err.count == 1)
        #expect(rig.submitter.intents.isEmpty)
        #expect(rig.flag.writes.isEmpty)
    }

    @Test func startRejectsWhenTheInventoryIsUnreadable() async {
        let rig = Self.rig(inventory: nil)
        let report = await rig.core.start("u3")
        #expect(report.exit == 2)
        #expect(rig.submitter.intents.isEmpty)
    }

    // MARK: return

    @Test func returnIgnoresTheFlag() async {
        let rig = Self.rig(record: Self.record(.borrowed(.steady)), enabled: false)
        let report = await rig.core.returnBorrow()
        #expect(rig.submitter.intents == [.unborrow(lane: .cc)])
        #expect(report.exit == 0)
        #expect(rig.flag.writes.isEmpty)
    }

    // MARK: enable

    @Test func enableMigratesOnceAndTurnsTheFlagOnOnlyWhenApplied() async {
        let rig = Self.rig(enabled: false)
        let report = await rig.core.enable()
        #expect(rig.submitter.intents == [.migrate(lane: .cc)])
        #expect(rig.flag.writes == [true])
        #expect(report == BorrowCommandReport(exit: 0, out: ["홈 결합: cc → cc", "플래그: 켜짐"], err: []))
    }

    static let failedMigrations: [OutcomeCase] = [
        OutcomeCase(.fault(.borrowRefused(.homeNotReserved)), "home_not_reserved", 1),
        OutcomeCase(.fault(.borrowRefused(.homeNotLoggedIn)), "home_not_logged_in", 1),
        OutcomeCase(.fault(.borrowRefused(.laneBoundElsewhere)), "lane_bound_elsewhere", 1),
        OutcomeCase(.autoRolledBack(rollback), "auto_rolled_back", 1),
    ]

    @Test(arguments: failedMigrations)
    func enableLeavesTheFlagWhenMigrationFails(_ row: OutcomeCase) async {
        let outcome = row.outcome
        let rig = Self.rig(enabled: false) { _ in outcome }
        let report = await rig.core.enable()
        #expect(rig.submitter.intents == [.migrate(lane: .cc)])
        #expect(rig.flag.writes.isEmpty)
        #expect(report == BorrowCommandReport(exit: row.exit, out: [], err: ["cc-lane: 거부: \(row.token ?? "")"]))
    }

    /// 차용 중에는 조정자의 배제가 `.migrate` 를 거부하고, 플래그는 그대로다.
    @Test(arguments: [record(.borrowed(.steady)), BorrowRecordRead.corrupt])
    func enableWhileBorrowedIsRefused(_ read: BorrowRecordRead) async {
        let rig = Self.rig(record: read, enabled: false) { intent in
            if case .migrate = intent { return .fault(.laneHeldByBorrow(nil)) }
            return Self.defaultOutcome(intent)
        }
        let report = await rig.core.enable()
        #expect(rig.submitter.intents == [.migrate(lane: .cc)])
        #expect(report == BorrowCommandReport(exit: 1, out: [], err: ["cc-lane: 거부: lane_held_by_borrow"]))
        #expect(rig.flag.writes.isEmpty)
        #expect(rig.flag.isEnabled() == false)
    }

    @Test func enableReportsAFailedFlagWrite() async {
        let rig = Self.rig(enabled: false, flagFails: true)
        let report = await rig.core.enable()
        #expect(report.exit == 1)
        #expect(report.err == ["cc-lane: 거부: flag_write_failed"])
    }

    // MARK: disable

    @Test func disableOnlyTurnsTheFlagOff() async {
        let rig = Self.rig(record: Self.record(.none))
        let report = await rig.core.disable()
        #expect(rig.submitter.intents.isEmpty)
        #expect(rig.flag.writes == [false])
        #expect(report == BorrowCommandReport(exit: 0, out: ["플래그: 꺼짐"], err: []))
    }

    @Test(arguments: [record(.borrowed(.steady)), BorrowRecordRead.corrupt])
    func disableGuidesToReturnWhileBorrowed(_ read: BorrowRecordRead) async {
        let rig = Self.rig(record: read)
        let report = await rig.core.disable()
        #expect(rig.submitter.intents.isEmpty)
        #expect(report.out == ["플래그: 꺼짐", BorrowCommandCore.returnGuidance])
        #expect(report.out.last?.contains("cc-lane borrow return") == true)
        #expect(report.exit == 0)
    }

    @Test func disableReportsAFailedFlagWrite() async {
        let report = await Self.rig(flagFails: true).core.disable()
        #expect(report == BorrowCommandReport(exit: 1, out: [], err: ["cc-lane: 거부: flag_write_failed"]))
    }

    // MARK: 결과 표

    static let rollback = RollbackReport(lane: .cc, restoredGeneration: 1, reason: .userRequested, cause: nil)

    /// 결과 표의 모든 사례.
    static let table: [OutcomeCase] = [
        OutcomeCase(.applied(binding), nil, 0),
        OutcomeCase(.refreshed(slug: "cc"), nil, 0),
        OutcomeCase(.droppedPreconditionMismatch(expected: .none, observed: LaneObservation(
            lane: .cc, boundSlug: "a", boundAccountUuid: "u", laneGeneration: 1)), nil, 0),
        OutcomeCase(.borrowTransitioned(BorrowTransition(lane: .cc, before: .none, after: .none, donorID: nil,
                                                         notBeforeEpoch: nil)), nil, 0),
        OutcomeCase(.autoRolledBack(rollback), "auto_rolled_back", 1),
        OutcomeCase(.rolledBack(rollback), "rolled_back", 1),
        OutcomeCase(.fault(.rollbackRefusedLaneDrifted(LaneDriftReport(
            lane: .cc, expectedPostAccountUuid: "e", liveAccountUuid: "l", expectedGenerationAfter: 2,
            liveLaneGeneration: 3))), "lane_drifted", 3),
        OutcomeCase(.fault(.rollbackFailedStateUnknown(RollbackFailure(lane: .cc, stage: "s", cause: .other("x")))),
                    "state_unknown", 4),
        OutcomeCase(.fault(.unreapableChildLockRetained(StuckHolderReport(
            lane: .cc, slug: "b", childPid: nil, heldSince: Date(timeIntervalSince1970: 1)))), "state_unknown", 4),
        OutcomeCase(.fault(.keychainLocked), "keychain_locked", 1),
        OutcomeCase(.fault(.lockHeldByStuckHolder), "lock_busy", 1),
        OutcomeCase(.fault(.lockHeldByOtherProcess(nil)), "lock_busy", 1),
        OutcomeCase(.fault(.lockHeldByOtherProcess(LaneLockContention(
            holderPid: 4242, heldSince: Date(timeIntervalSince1970: 1),
            waitedFor: .seconds(10)))), "lock_busy", 1),
        OutcomeCase(.fault(.laneLockUnavailable(.flockFailed(errno: 9))), "lane_lock_unavailable", 1),
        OutcomeCase(.fault(.configCorrupt), "config_corrupt", 1),
        OutcomeCase(.fault(.store(.writeFailed(errno: 5))), "store", 1),
        OutcomeCase(.fault(.refreshFailed(slug: "s", cause: .other("x"))), "refresh_failed", 1),
        OutcomeCase(.fault(.laneHeldByBorrow(.borrowed(.steady))), "lane_held_by_borrow", 1),
        OutcomeCase(.fault(.laneHeldByBorrow(nil)), "lane_held_by_borrow", 1),
        OutcomeCase(.fault(.borrowStepFailed(.publishFailed)), "borrow_step_failed", 1),
        OutcomeCase(disputed, "slot_disputed", 3),
    ]

    @Test(arguments: table)
    func outcomeTableMapsTokenAndExit(_ row: OutcomeCase) async {
        let outcome = row.outcome
        let failure = BorrowCommandCore.failure(of: outcome)
        #expect(failure?.token == row.token)
        #expect((failure?.exit ?? 0) == row.exit)
        // 동사 하나를 거쳐도 같은 줄과 종료 코드다.
        let report = await Self.rig(record: Self.record(.borrowed(.steady))) { _ in outcome }.core.returnBorrow()
        #expect(report.exit == row.exit)
        #expect(report.err == (row.token.map { ["cc-lane: 거부: \($0)"] } ?? []))
    }

    @Test func refusalTokensAreTheSnakeCaseOfEveryCase() {
        let expected: [(BorrowRefusal, String)] = [
            (.wiringAbsent, "wiring_absent"), (.recordBusy, "record_busy"), (.recordCorrupt, "record_corrupt"),
            (.recordWriteFailed, "record_write_failed"), (.usageUnusable, "usage_unusable"),
            (.donorGroupUnknown, "donor_group_unknown"), (.admitRefused, "admit_refused"),
            (.leaseTableUndecidable, "lease_table_undecidable"), (.borrowDisabled, "borrow_disabled"),
            (.homeNotReserved, "home_not_reserved"), (.laneUnbound, "lane_unbound"),
            (.donorIneligible, "donor_ineligible"), (.keychainAccessDenied, "keychain_access_denied"),
            (.outgoingTokenExpiring, "outgoing_token_expiring"), (.homeNotLoggedIn, "home_not_logged_in"),
            (.laneBoundElsewhere, "lane_bound_elsewhere"), (.shareGrantExpiring, "share_grant_expiring"),
            (.leaseGrantYoung, "lease_grant_young"), (.leaseWait, "lease_wait"), (.leaseRunner, "lease_runner"),
            (.controllerUnavailable, "controller_unavailable"), (.visualPin, "visual_pin"),
        ]
        for (refusal, token) in expected {
            #expect(BorrowCommandCore.token(refusal) == token)
            #expect(BorrowCommandCore.failure(of: .borrowRefused(refusal)) == .init(token: token, exit: 1))
        }
        #expect(Set(expected.map(\.1)).count == expected.count)
    }

    // MARK: 출력 비노출

    /// 결과와 `status` 의 줄에는 설정 디렉터리·조직 해시·계정 uuid 가 없다 — 계정 id 만 쓴다.
    @Test func outputCarriesAccountIDsOnly() async {
        let windows = BorrowHomeWindows(fiveHour: BorrowWindowReading(utilizationBP: 9500, resetsAtEpoch: F.now + 60),
                                        sevenDay: .unknown)
        var lines: [String] = []
        let rig = Self.rig(record: Self.record(.borrowed(.settle), windows: windows))
        lines += rig.core.status().out
        for report in [await rig.core.start("u3"), await rig.core.returnBorrow(), await rig.core.enable(),
                       await rig.core.disable()] {
            lines += report.out + report.err
        }
        for row in Self.table {
            let outcome = row.outcome
            let report = await Self.rig(record: Self.record(.intent(.park))) { _ in outcome }.core.returnBorrow()
            lines += report.out + report.err
        }
        let forbidden = ["/acct/", "org-home-hash", "org-donor-hash", "uuid-secret-home", "@"]
        for line in lines {
            for value in forbidden { #expect(!line.contains(value), "\(line)") }
        }
    }

    // MARK: 진입점 원문

    /// 인자 없음·`help`·모르는 명령의 세 도움말 자리가 모두 `BorrowCommands.usage` 를 낸다.
    @Test func entryPrintsBorrowUsageAtAllThreeHelpSites() throws {
        let url = packageRootDirectory().appendingPathComponent("Sources/cc-lane/CCLaneCLI.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        func block(after marker: String) throws -> Substring {
            let start = try #require(text.range(of: marker))
            let rest = text[start.upperBound...]
            let end = rest.range(of: "code = ")?.lowerBound ?? rest.endIndex
            return rest[..<end]
        }
        #expect(try block(after: "case nil:").contains("Console.err(BorrowCommands.usage)"))
        #expect(try block(after: "case \"help\", \"-h\", \"--help\":").contains("Console.out(BorrowCommands.usage)"))
        #expect(try block(after: "default:").contains("Console.err(BorrowCommands.usage)"))
        let borrow = try #require(text.range(of: "case \"borrow\":"))
        let publish = try #require(text.range(of: "case \"publish-agent\":"))
        #expect(borrow.lowerBound < publish.lowerBound)
        // 대여 명령도 같은 세 자리에 도움말을 내고, `publish-agent` 분기보다 앞에서 갈린다.
        #expect(try block(after: "case nil:").contains("Console.err(LendingCommands.usage)"))
        #expect(try block(after: "case \"help\", \"-h\", \"--help\":").contains("Console.out(LendingCommands.usage)"))
        #expect(try block(after: "default:").contains("Console.err(LendingCommands.usage)"))
        let lending = try #require(text.range(of: "case \"lending\":"))
        #expect(lending.lowerBound < publish.lowerBound)
    }

    // MARK: launchd 문맥 대조

    /// 같은 값, 둘 다 비었거나 없음, 끝 줄바꿈만 다른 값은 통과한다.
    @Test func launchdMatchPasses() {
        typealias C = BorrowCommandCore
        #expect(C.launchdMismatch(name: "XDG_STATE_HOME", shell: "/s", launchd: .value("/s\n")) == nil)
        #expect(C.launchdMismatch(name: "XDG_STATE_HOME", shell: nil, launchd: .value("")) == nil)
        #expect(C.launchdMismatch(name: "XDG_STATE_HOME", shell: "", launchd: .value("\n")) == nil)
        #expect(C.launchdMismatch(name: "XDG_CONFIG_HOME", shell: "/c", launchd: .value("/c")) == nil)
    }

    /// 한쪽만 있거나 값이 다르면 셸과 launchd 의 값을 함께 낸다.
    @Test func launchdMismatchRefuses() throws {
        typealias C = BorrowCommandCore
        let differ = try #require(C.launchdMismatch(name: "XDG_STATE_HOME", shell: "/shell", launchd: .value("/agent\n")))
        #expect(differ.first?.contains("셸의 XDG_STATE_HOME 이 launchd 사용자 문맥의 값과 다르다") == true)
        #expect(Array(differ.dropFirst()) == ["셸: /shell", "launchd: /agent"])
        let shellOnly = try #require(C.launchdMismatch(name: "XDG_CONFIG_HOME", shell: "/shell", launchd: .value("")))
        #expect(Array(shellOnly.dropFirst()) == ["셸: /shell", "launchd: 없음"])
        let launchdOnly = try #require(C.launchdMismatch(name: "XDG_STATE_HOME", shell: nil, launchd: .value("/agent")))
        #expect(Array(launchdOnly.dropFirst()) == ["셸: 없음", "launchd: /agent"])
    }

    /// launchd 값을 읽지 못하면 같다고 가정하지 않고 거부한다.
    @Test func launchdLookupFailureRefuses() throws {
        let lines = try #require(BorrowCommandCore.launchdMismatch(name: "XDG_STATE_HOME", shell: nil,
                                                                  launchd: .failed("exit 113")))
        #expect(lines.first?.contains("읽지 못했다 — exit 113") == true)
        #expect(lines.last == "셸: 없음")
    }

    /// CLI 합성 루트는 두 XDG 값을 사전 검사에 넘기고, 그 검사를 경로 조립보다 먼저 하며, 걸리면 멈춘다.
    @Test func compositionRootChecksBothXDGValuesBeforeResolving() throws {
        let url = packageRootDirectory().appendingPathComponent("Sources/cc-lane/BorrowCommands.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let check = try #require(text.range(of: "BorrowCommandCore.environmentPreflight("))
        let call = text[check.lowerBound...].prefix(400)
        #expect(call.contains("stateHome: inputs.xdgStateHome, configHome: inputs.xdgConfigHome, launchd: launchdValue"))
        #expect(call.contains("app: BorrowAppEnvironment.read(BorrowAppEnvironment.file(vaultRoot: vaultRoot))"))
        #expect(call.contains("return nil"))
        let resolve = try #require(text.range(of: "UsageEnvironment.resolve("))
        let engine = try #require(text.range(of: "EngineEnv("))
        #expect(check.lowerBound < resolve.lowerBound && check.lowerBound < engine.lowerBound)
        #expect(text.contains("vaultRoot: vaultRoot,"))
    }

    // MARK: 사전 검사

    private static func launchd(_ values: [String: String]) -> (String) -> BorrowCommandCore.LaunchdValue {
        { name in .value(values[name] ?? "") }
    }

    /// launchd 와 앱 기록이 모두 셸과 같으면 통과한다. 빈 값과 없음은 같다.
    @Test func preflightPassesWhenLaunchdAndAppAgree() {
        let app = BorrowAppEnvironmentRead.valid(BorrowAppEnvironment(xdgStateHome: "/s", xdgConfigHome: ""))
        #expect(BorrowCommandCore.environmentPreflight(
            stateHome: "/s", configHome: nil, launchd: Self.launchd(["XDG_STATE_HOME": "/s\n"]), app: app) == nil)
    }

    /// 두 이름을 모두 launchd 에 묻는다.
    @Test func preflightAsksLaunchdForBothNames() {
        var names: [String] = []
        let app = BorrowAppEnvironmentRead.valid(BorrowAppEnvironment(xdgStateHome: nil, xdgConfigHome: nil))
        _ = BorrowCommandCore.environmentPreflight(stateHome: nil, configHome: nil, launchd: { name in
            names.append(name)
            return .value("")
        }, app: app)
        #expect(names == ["XDG_STATE_HOME", "XDG_CONFIG_HOME"])
    }

    /// launchd 와 어긋나거나 launchd 를 읽지 못하면, 앱 기록이 맞아도 거부하고 launchd 처방을 낸다.
    @Test func preflightRefusesOnLaunchdMismatchOrFailure() throws {
        let app = BorrowAppEnvironmentRead.valid(BorrowAppEnvironment(xdgStateHome: nil, xdgConfigHome: "/c"))
        let differ = try #require(BorrowCommandCore.environmentPreflight(
            stateHome: nil, configHome: "/c", launchd: Self.launchd([:]), app: app))
        #expect(differ.first?.contains("셸의 XDG_CONFIG_HOME 이 launchd 사용자 문맥의 값과 다르다") == true)
        #expect(differ.last == BorrowCommandCore.launchdPrescription)
        let failed = try #require(BorrowCommandCore.environmentPreflight(
            stateHome: nil, configHome: nil, launchd: { _ in .failed("exit 113") },
            app: .valid(BorrowAppEnvironment(xdgStateHome: nil, xdgConfigHome: nil))))
        #expect(failed.first?.contains("읽지 못했다 — exit 113") == true)
    }

    /// launchd 는 맞지만 떠 있는 앱이 시작할 때 받은 값과 다르면 거부한다 — `launchctl setenv` 뒤 앱을 다시 띄우지
    /// 않은 상태다.
    @Test func preflightRefusesWhenRunningAppStartedWithOtherValue() throws {
        let launchd = Self.launchd(["XDG_STATE_HOME": "/new"])
        let stale = BorrowAppEnvironmentRead.valid(BorrowAppEnvironment(xdgStateHome: "/old", xdgConfigHome: nil))
        let lines = try #require(BorrowCommandCore.environmentPreflight(
            stateHome: "/new", configHome: nil, launchd: launchd, app: stale))
        #expect(lines.first?.contains("셸의 XDG_STATE_HOME 이 메뉴바 앱이 시작할 때 받은 값과 다르다") == true)
        #expect(Array(lines.dropFirst()) == ["셸: /new", "앱: /old", BorrowCommandCore.appPrescription])
        let unset = BorrowAppEnvironmentRead.valid(BorrowAppEnvironment(xdgStateHome: nil, xdgConfigHome: "/c"))
        let config = try #require(BorrowCommandCore.environmentPreflight(
            stateHome: nil, configHome: nil, launchd: Self.launchd([:]), app: unset))
        #expect(Array(config.dropFirst()) == ["셸: 없음", "앱: /c", BorrowCommandCore.appPrescription])
    }

    /// 앱 기록이 없거나 손상이면 같다고 가정하지 않고 거부한다.
    @Test(arguments: [BorrowAppEnvironmentRead.absent, .corrupt])
    func preflightRefusesWithoutAppRecord(_ app: BorrowAppEnvironmentRead) throws {
        let lines = try #require(BorrowCommandCore.environmentPreflight(
            stateHome: nil, configHome: nil, launchd: Self.launchd([:]), app: app))
        #expect(lines.first?.contains("메뉴바 앱이 시작할 때 남긴 환경 기록") == true)
        #expect(lines.last == BorrowCommandCore.appPrescription)
    }

    // MARK: 앱 환경 기록

    private let trash = FixtureTrash()

    private func directory() throws -> URL {
        let url = testTemporaryRoot
            .appendingPathComponent("cc-lane-borrow-app-env-\(UUID().uuidString)", isDirectory: true)
        trash.track(url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 쓴 값을 그대로 읽고, 빈 값은 없음으로 남는다. 파일은 볼트 루트 바로 아래 권한 600 이다.
    @Test func appEnvironmentRoundTrips() throws {
        let vault = try directory()
        let file = BorrowAppEnvironment.file(vaultRoot: vault)
        #expect(file.deletingLastPathComponent().standardizedFileURL == vault.standardizedFileURL)
        #expect(BorrowAppEnvironment.read(file) == .absent)
        try BorrowAppEnvironment(xdgStateHome: "/s", xdgConfigHome: "").write(to: file)
        #expect(BorrowAppEnvironment.read(file) == .valid(BorrowAppEnvironment(xdgStateHome: "/s", xdgConfigHome: nil)))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.int16Value == 0o600)
    }

    /// 계약에 맞지 않는 기록은 없음이 아니라 손상이다.
    @Test(arguments: [
        "not json",
        #"{"xdg_state_home":null,"xdg_config_home":null}"#,
        #"{"schema":2,"xdg_state_home":null,"xdg_config_home":null}"#,
        #"{"schema":1,"xdg_state_home":null}"#,
        #"{"schema":1,"xdg_state_home":3,"xdg_config_home":null}"#,
    ])
    func malformedAppEnvironmentIsCorrupt(_ text: String) throws {
        let file = try directory().appendingPathComponent("borrow-app-environment.json")
        try Data(text.utf8).write(to: file)
        #expect(BorrowAppEnvironment.read(file) == .corrupt)
    }

    /// 앱은 잠금을 얻은 뒤, 차용 컨트롤러를 만들기 전에 자기 환경의 두 값을 기록한다.
    @Test func appRecordsItsEnvironmentAfterTheLockBeforeBorrowing() throws {
        let url = packageRootDirectory().appendingPathComponent("Sources/CCLaneApp/AppDelegate.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let lock = try #require(text.range(of: "DaemonLock.acquireHeld("))
        let record = try #require(text.range(of: "        recordBorrowEnvironment()\n"))
        let borrow = try #require(text.range(of: "        startBorrow()\n"))
        #expect(lock.lowerBound < record.lowerBound && record.lowerBound < borrow.lowerBound)
        #expect(text.contains("BorrowAppEnvironment(xdgStateHome: environment[\"XDG_STATE_HOME\"],"))
        #expect(text.contains("xdgConfigHome: environment[\"XDG_CONFIG_HOME\"])"))
        #expect(text.contains("try? FileManager.default.removeItem(at: file)"))
    }
}

extension BorrowCommandTests {
    /// 수동 시작의 시각 고정 거부와 `status` 의 고정 줄.
    @Suite(.offPool) struct VisualPin {
        private typealias T = BorrowCommandTests
        private typealias F = BorrowPolicyFixture

        /// u3 와 u4 가 같은 조직인 사용량.
        private static var sharedOrgUsage: Data {
            F.encode(F.snapshot(writtenAt: F.now - 10, [
                F.row("cc", org: "org-home-hash", five: F.window(0.95, observed: Double(F.now - 10)), seven: nil),
                F.row("u3", org: "org-donor-hash", five: F.window(0.2, observed: Double(F.now - 10)), seven: nil),
                F.row("u4", org: "org-donor-hash", five: F.window(0.2, observed: Double(F.now - 10)), seven: nil),
            ]))
        }

        private static func refusedRow(allowShare: Bool, run: String) -> AuditEvent {
            AuditEvent(event: BorrowCommandCore.startRefusedEvent, actor: .cli,
                       fields: ["donor": .string("u3"), "allow_share": .bool(allowShare),
                                "reason": .string("visual_pin"), "pin_run_id": .string(run)])
        }

        /// 지정 계정이 고정되었으면 공유 허용 여부와 무관하게 제출 없이 거부하고, 다음 줄과 거절 행에 런 id 를 싣는다.
        @Test(arguments: [false, true])
        func pinnedAccountIsRefused(_ allowShare: Bool) async {
            let rig = T.rig(record: T.record(.none), leases: .agedGrants(members: []), signal: .absent,
                            pins: [BorrowVisualPin(account: "u3", runID: "20261022-5ac0f2a9")])
            let report = await rig.core.start("u3", allowShare: allowShare)
            #expect(report == BorrowCommandReport(exit: 1, out: [], err: [
                "cc-lane: 거부: visual_pin",
                "cc-lane: 시각 발행 고정: 런 20261022-5ac0f2a9 — 이 그룹을 빌리면 그 런의 발행 단계와 몫을 나눠 쓴다. 그래도 빌리려면 --allow-pinned 를 붙인다",
            ]))
            #expect(rig.submitter.intents.isEmpty)
            #expect(rig.leases.calls.isEmpty)
            #expect(rig.audit.recorded() == [Self.refusedRow(allowShare: allowShare, run: "20261022-5ac0f2a9")])
        }

        /// 고정 허용이 있으면 고정 계정을 제출하고, 제출 행에 `allow_pinned` 와 첫 런 id 를 싣고, 표준 오류에 빌림
        /// 안내 줄 하나를 더한다.
        @Test func allowPinnedBorrowsThePinnedAccount() async throws {
            let rig = T.rig(record: T.record(.none), usage: Self.sharedOrgUsage, pins: [
                BorrowVisualPin(account: "u4", runID: "20261119-00000002"),
                BorrowVisualPin(account: "u3", runID: "20261118-00000001"),
            ])
            let report = await rig.core.start("u3", allowPinned: true)
            #expect(report == BorrowCommandReport(exit: 0, out: ["none → borrowed/settle (기증자 u3)"],
                                                  err: [BorrowCommandCore.visualPinBorrowedLine("20261118-00000001")]))
            let intent = try #require(rig.submitter.intents.last)
            #expect(rig.submitter.intents.count == 1)
            var fields = BorrowController.submittedFields(intent: intent, key: .borrow(.cc),
                                                          outcome: T.defaultOutcome(intent))
            fields["allow_pinned"] = .bool(true)
            fields["pin_run_id"] = .string("20261118-00000001")
            #expect(rig.audit.recorded() == [AuditEvent(event: BorrowController.Event.submitted, actor: .cli,
                                                        fields: fields)])
        }

        /// 고정을 넘은 뒤 공유 허용의 임대 분류가 지금처럼 판정한다. 거절 행에는 `allow_pinned` 와 `pin_run_id` 가
        /// 실리고, 거부 사유가 임대라 고정 안내 줄은 없다.
        @Test func allowPinnedWithAllowShareStillClassifiesTheLease() async {
            let rig = T.rig(record: T.record(.none), leases: .youngGrant,
                            pins: [BorrowVisualPin(account: "u3", runID: "20261022-5ac0f2a9")])
            let report = await rig.core.start("u3", allowShare: true, allowPinned: true)
            #expect(report == BorrowCommandReport(exit: 1, out: [], err: ["cc-lane: 거부: lease_grant_young"]))
            #expect(rig.submitter.intents.isEmpty)
            #expect(rig.leases.calls.count == 1)
            #expect(rig.audit.recorded() == [AuditEvent(
                event: BorrowCommandCore.startRefusedEvent, actor: .cli,
                fields: ["donor": .string("u3"), "allow_share": .bool(true), "reason": .string("lease_grant_young"),
                         "allow_pinned": .bool(true), "pin_run_id": .string("20261022-5ac0f2a9")])])
        }

        /// 고정이 아닌 계정에 고정 허용을 붙이면 `pin_run_id` 없이 `allow_pinned` 만 싣고 안내 줄도 없다.
        @Test func allowPinnedOnAnUnpinnedAccountCarriesOnlyTheFlag() async throws {
            let rig = T.rig(record: T.record(.none), pins: [BorrowVisualPin(account: "u4", runID: "20261118-ba495848")])
            let report = await rig.core.start("u3", allowPinned: true)
            #expect(report == BorrowCommandReport(exit: 0, out: ["none → borrowed/settle (기증자 u3)"], err: []))
            let intent = try #require(rig.submitter.intents.last)
            var fields = BorrowController.submittedFields(intent: intent, key: .borrow(.cc),
                                                          outcome: T.defaultOutcome(intent))
            fields["allow_pinned"] = .bool(true)
            #expect(rig.audit.recorded() == [AuditEvent(event: BorrowController.Event.submitted, actor: .cli,
                                                        fields: fields)])
        }

        /// 고정 허용의 거절 행도 `allow_pinned` 를 싣는다 — 고정 판정 전의 플래그 거부라 `pin_run_id` 는 없다.
        @Test func allowPinnedFlagRefusalCarriesTheFlag() async {
            let rig = T.rig(enabled: false, pins: [BorrowVisualPin(account: "u3", runID: "20261022-5ac0f2a9")])
            _ = await rig.core.start("u3", allowPinned: true)
            #expect(rig.audit.recorded() == [AuditEvent(
                event: BorrowCommandCore.startRefusedEvent, actor: .cli,
                fields: ["donor": .string("u3"), "allow_share": .bool(false), "reason": .string("borrow_disabled"),
                         "allow_pinned": .bool(true)])])
        }

        /// 같은 조직의 다른 계정을 겨냥한 고정도 그룹으로 덮는다.
        @Test func sameOrganizationAccountIsRefused() async {
            let rig = T.rig(record: T.record(.none), usage: Self.sharedOrgUsage,
                            pins: [BorrowVisualPin(account: "u4", runID: "20261118-ba495848")])
            let report = await rig.core.start("u3")
            #expect(report.exit == 1)
            #expect(report.err.first == "cc-lane: 거부: visual_pin")
            #expect(report.err.last == BorrowCommandCore.visualPinLine("20261118-ba495848"))
            #expect(rig.submitter.intents.isEmpty)
            #expect(rig.audit.recorded() == [Self.refusedRow(allowShare: false, run: "20261118-ba495848")])
        }

        /// 같은 그룹을 겨냥한 고정이 둘이면 사전순 첫째 런 id 를 싣는다.
        @Test func twoPinsOfOneGroupCarryTheFirstRun() async {
            let rig = T.rig(record: T.record(.none), usage: Self.sharedOrgUsage, pins: [
                BorrowVisualPin(account: "u3", runID: "20261119-00000002"),
                BorrowVisualPin(account: "u4", runID: "20261118-00000001"),
            ])
            let report = await rig.core.start("u3")
            #expect(report.err == ["cc-lane: 거부: visual_pin", BorrowCommandCore.visualPinLine("20261118-00000001")])
            #expect(rig.audit.recorded() == [Self.refusedRow(allowShare: false, run: "20261118-00000001")])
        }

        /// 다른 그룹의 고정과 읽지 못한 표는 거부하지 않는다.
        @Test(arguments: [[BorrowVisualPin(account: "u4", runID: "20261118-ba495848")], nil] as [[BorrowVisualPin]?])
        func otherGroupOrUnreadableTableDoesNotRefuse(_ pins: [BorrowVisualPin]?) async {
            let rig = T.rig(record: T.record(.none), pins: pins)
            let report = await rig.core.start("u3")
            #expect(report == BorrowCommandReport(exit: 0, out: ["none → borrowed/settle (기증자 u3)"], err: []))
            #expect(rig.submitter.intents.count == 1)
            #expect(rig.audit.last(event: BorrowCommandCore.startRefusedEvent) == nil)
        }

        /// `status` 는 `인터록:` 줄 다음, 정체 줄 앞에 살아 있는 고정마다 한 줄을 런 id 사전순으로 낸다.
        @Test func statusListsLivePinsAfterTheInterlockLine() {
            let pins = [BorrowVisualPin(account: "u7", runID: "20261119-00000002"),
                        BorrowVisualPin(account: "u3", runID: "20261118-00000001")]
            let report = T.rig(record: T.written(.returning(.settle), at: F.now - 1_500), pins: pins).core.status()
            #expect(report.out.count == 9)
            #expect(report.out[5] == "인터록: 열림")
            #expect(Array(report.out[6...7]) == ["시각 고정: u3 — 런 20261118-00000001",
                                                 "시각 고정: u7 — 런 20261119-00000002"])
            #expect(report.out[8].hasPrefix("정체: "))
        }

        /// 고정이 없으면 줄을 더하지 않고, 표를 읽지 못하면 그 사실 한 줄을 더한다.
        @Test func statusWithoutPinsKeepsSixLinesAndUnreadableAddsOne() {
            #expect(T.rig(record: T.record(.none), pins: []).core.status().out.count == 6)
            let unreadable = T.rig(record: T.record(.none), pins: nil).core.status()
            #expect(unreadable.out.count == 7)
            #expect(unreadable.out.last == "시각 고정: 표를 읽지 못함")
        }
    }

    /// 공유 차용의 두 단계와 CLI 동사. CLI 경로는 센서스가 없어 공유하지 않는다.
    @Suite(.offPool) struct Share {
        private typealias T = BorrowCommandTests

        /// 전환 중인 기록은 진행 중이라 동사 앞에 복구를 낸다. 공유 중인 기록은 정상 단계처럼 남는다.
        @Test func conversionIsReconciledFirstAndSharingIsNot() async {
            #expect(BorrowCommandCore.needsRecovery(.borrowed(.convert)))
            #expect(!BorrowCommandCore.needsRecovery(.borrowed(.shared)))
            let converting = T.rig(record: T.record(.borrowed(.convert)))
            _ = await converting.core.returnBorrow()
            #expect(converting.submitter.intents == [.reconcileBorrow(lane: .cc), .unborrow(lane: .cc)])
            let sharing = T.rig(record: T.record(.borrowed(.shared)))
            _ = await sharing.core.returnBorrow()
            #expect(sharing.submitter.intents == [.unborrow(lane: .cc)])
        }

        @Test func startNeverShares() async throws {
            let rig = T.rig()
            _ = await rig.core.start("u3")
            guard case .borrow(_, let donor)? = rig.submitter.intents.last else {
                Issue.record("차용 의도 기대"); return
            }
            #expect(!donor.share)
        }

        @Test func shareGrantExpiringRefusalMapsToItsToken() {
            #expect(BorrowCommandCore.failure(of: .borrowRefused(.shareGrantExpiring))
                    == .init(token: "share_grant_expiring", exit: 1))
        }
    }

    /// `start --allow-share` 의 임대 분류별 분기와 감사 행.
    @Suite(.offPool) struct AllowShare {
        private typealias T = BorrowCommandTests
        private typealias F = BorrowPolicyFixture

        private static let holder = BorrowGroupMember(id: "u3", configDir: F.account("u3").configDir)

        private static func donor(of rig: Rig) -> BorrowDonor? {
            guard case .borrow(_, let donor)? = rig.submitter.intents.last else { return nil }
            return donor
        }

        /// 공유를 허용하지 않으면 임대 원천을 묻지 않고 옮김으로 낸다.
        @Test func withoutTheFlagTheLeasesAreNotConsulted() async throws {
            let rig = T.rig(leases: .agedGrants(members: [Self.holder]), signal: .absent)
            let report = await rig.core.start("u3")
            #expect(report.exit == 0)
            #expect(rig.leases.calls.isEmpty)
            let donor = try #require(Self.donor(of: rig))
            #expect(!donor.share)
            #expect(donor.toleratedGrantsWrittenBy == nil)
        }

        /// 묵은 `grant` 만 있고 컨트롤러가 살아 있으면, 경계와 보유자를 실은 공유 기증자를 낸다.
        @Test func agedGrantsWithALiveControllerShare() async throws {
            let rig = T.rig(record: T.record(.none), leases: .agedGrants(members: [Self.holder]), signal: .live)
            let report = await rig.core.start("u3", allowShare: true)
            #expect(report.exit == 0)
            let snapshot = try #require(BorrowUsageSnapshot.decode(T.usage))
            let call = try #require(rig.leases.calls.first)
            #expect(rig.leases.calls.count == 1)
            #expect(call.bound == F.now - BorrowPolicyConfig.leaseGrantMinAgeSeconds)
            #expect(call.group == BorrowController.group(of: F.account("u3"), usage: snapshot, inventory: T.inventory))
            let donor = try #require(Self.donor(of: rig))
            #expect(donor == BorrowPolicy.donor(F.account("u3"), triggerWindow: .manual, snapshot: snapshot,
                                                laneRow: snapshot.row(id: "cc"), now: F.now,
                                                toleratingGrantsWrittenBy: F.now - 300,
                                                toleratedGrantHolders: [Self.holder], share: true))
            #expect(donor.share)
            #expect(rig.audit.last(event: BorrowCommandCore.startRefusedEvent) == nil)
        }

        /// 임대가 없으면 공유를 허용해도 옮김이다.
        @Test func freeGroupMovesEvenWhenSharingIsAllowed() async throws {
            let rig = T.rig(leases: .free, signal: .absent)
            let report = await rig.core.start("u3", allowShare: true)
            #expect(report.exit == 0)
            let donor = try #require(Self.donor(of: rig))
            #expect(!donor.share)
            #expect(donor.toleratedGrantsWrittenBy == nil)
        }

        /// 공유할 수 없는 임대는 제출 없이 그 토큰으로 거부하고, 생존 신호 칸 없는 거절 행을 남긴다.
        @Test(arguments: [
            (RouterLeaseClassification.youngGrant, "lease_grant_young"),
            (.liveWait, "lease_wait"),
            (.runnerHeld, "lease_runner"),
            (.undecidable, "lease_table_undecidable"),
        ])
        func unshareableLeasesRefuseWithoutSubmitting(_ leases: RouterLeaseClassification, _ token: String) async {
            let rig = T.rig(leases: leases)
            let report = await rig.core.start("u3", allowShare: true)
            #expect(report == BorrowCommandReport(exit: 1, out: [], err: ["cc-lane: 거부: \(token)"]))
            #expect(rig.submitter.intents.isEmpty)
            #expect(rig.audit.recorded() == [AuditEvent(
                event: BorrowCommandCore.startRefusedEvent, actor: .cli,
                fields: ["donor": .string("u3"), "allow_share": .bool(true), "reason": .string(token)])])
        }

        /// 묵은 `grant` 뿐이어도 컨트롤러 생존 신호가 없으면 공유를 시작하지 않고, 그 상태를 줄과 행에 싣는다.
        @Test(arguments: [
            (BorrowControllerSignal.absent, "absent"),
            (.corrupt, "corrupt"),
            (.stale(seconds: 600), "stale:600"),
        ])
        func agedGrantsWithoutAControllerRefuse(_ signal: BorrowControllerSignal, _ state: String) async {
            let rig = T.rig(leases: .agedGrants(members: [Self.holder]), signal: signal)
            let report = await rig.core.start("u3", allowShare: true)
            #expect(report == BorrowCommandReport(exit: 1, out: [], err: [
                "cc-lane: 거부: controller_unavailable", BorrowCommandCore.controllerSignalLine(state),
            ]))
            #expect(rig.submitter.intents.isEmpty)
            #expect(rig.audit.recorded() == [AuditEvent(
                event: BorrowCommandCore.startRefusedEvent, actor: .cli,
                fields: ["donor": .string("u3"), "allow_share": .bool(true),
                         "reason": .string("controller_unavailable"), "controller_signal": .string(state)])])
        }

        /// 플래그 거부도 제출 전 거절 행을 남기고, 공유 허용 여부를 그대로 싣는다.
        @Test(arguments: [false, true])
        func flagRefusalWritesARefusedRow(_ allowShare: Bool) async {
            let rig = T.rig(enabled: false)
            _ = await rig.core.start("u3", allowShare: allowShare)
            #expect(rig.audit.recorded() == [AuditEvent(
                event: BorrowCommandCore.startRefusedEvent, actor: .cli,
                fields: ["donor": .string("u3"), "allow_share": .bool(allowShare),
                         "reason": .string("borrow_disabled")])])
        }

        /// 제출하면 자동 경로와 같은 필드의 `borrow_submitted` 행을 행위자 `cli` 로 남긴다.
        @Test func submissionWritesASubmittedRow() async throws {
            let rig = T.rig(record: T.record(.none))
            _ = await rig.core.start("u3")
            let intent = try #require(rig.submitter.intents.last)
            #expect(rig.audit.recorded() == [AuditEvent(
                event: BorrowController.Event.submitted, actor: .cli,
                fields: BorrowController.submittedFields(intent: intent, key: .borrow(.cc),
                                                         outcome: T.defaultOutcome(intent)))])
        }

        /// 사용법 오류는 행을 남기지 않는다.
        @Test(arguments: ["cc", "nobody", "me"])
        func usageErrorsWriteNoRow(_ id: String) async {
            let rig = T.rig()
            let report = await rig.core.start(id, allowShare: true)
            #expect(report.exit == 2)
            #expect(rig.audit.recorded().isEmpty)
        }

        /// CLI 는 `--allow-share`·`--allow-pinned`·`--accept-risk` 를 플래그로 받아 계정 id 하나와 함께 코어에 넘긴다.
        @Test func cliParsesTheAllowShareFlag() throws {
            let url = packageRootDirectory().appendingPathComponent("Sources/cc-lane/BorrowCommands.swift")
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(text.contains(
                "CommandLineParsing.parse(rest, valued: [], flags: [\"--allow-share\", \"--allow-pinned\", \"--accept-risk\"])"))
            #expect(text.contains("startID = try parsed.single(\"계정 id\")"))
            #expect(text.contains("allowPinned = parsed.flags.contains(\"--allow-pinned\")"))
            #expect(text.contains(
                "core.start(startID, allowShare: allowShare, allowPinned: allowPinned, input: input)"))
            #expect(text.contains("cc-lane borrow start <계정 id> [--allow-share] [--allow-pinned] [--accept-risk]"))
        }
    }

    /// `borrow enable`·`borrow start` 앞의 위험 고지 흐름.
    @Suite(.offPool) struct Consent {
        private typealias T = BorrowCommandTests

        @Test func enableFirstUseShowsTheNoticeAndRefusesNonInteractive() async {
            let rig = T.rig(enabled: false, consented: [])
            let transcript = ConfirmationTranscript(answers: ["yes"])
            let report = await rig.core.enable(input: transcript.input())
            #expect(report == BorrowCommandReport(exit: 1, out: [], err: ["cc-lane: 거부: consent_required"]))
            #expect(transcript.shown == RiskNotices.notice(.borrowEnable).lines)
            #expect(transcript.reads == 0)
            #expect(rig.submitter.intents.isEmpty)
            #expect(rig.flag.writes.isEmpty)
            #expect(rig.consent.records.isEmpty)
        }

        @Test func startFirstUseShowsTheNoticeAndRefusesNonInteractive() async {
            let rig = T.rig(record: T.record(.none), consented: [])
            let transcript = ConfirmationTranscript()
            let report = await rig.core.start("u3", allowShare: true, input: transcript.input())
            #expect(report == BorrowCommandReport(exit: 1, out: [], err: ["cc-lane: 거부: consent_required"]))
            #expect(transcript.shown == RiskNotices.notice(.borrowStart).lines)
            #expect(rig.submitter.intents.isEmpty)
            #expect(rig.audit.recorded().isEmpty)
            #expect(rig.consent.records.isEmpty)
        }

        /// `--accept-risk` 는 고지를 보인 뒤 동의를 기록하고 기존 흐름을 그대로 탄다.
        @Test func acceptRiskRecordsConsentThenEnables() async {
            let rig = T.rig(enabled: false, consented: [])
            let transcript = ConfirmationTranscript()
            let report = await rig.core.enable(input: transcript.input(flag: true))
            #expect(report == BorrowCommandReport(exit: 0, out: ["홈 결합: cc → cc", "플래그: 켜짐"], err: []))
            #expect(transcript.shown == RiskNotices.notice(.borrowEnable).lines)
            #expect(rig.consent.records == [.borrowEnable])
            #expect(rig.submitter.intents == [.migrate(lane: .cc)])
            #expect(rig.flag.writes == [true])
        }

        /// 대화형 `yes` 로 동의를 기록하면 두 번째 `start` 는 고지만 보이고 묻지 않는다.
        @Test func consentIsAskedOnlyOnFirstStart() async {
            let rig = T.rig(record: T.record(.none), consented: [])
            let transcript = ConfirmationTranscript(answers: ["yes", "yes"])
            let first = await rig.core.start("u3", input: transcript.input(interactive: true))
            #expect(first.exit == 0)
            #expect(transcript.reads == 1)
            #expect(rig.consent.records == [.borrowStart])
            _ = await rig.core.start("u3", input: transcript.input(interactive: true))
            #expect(transcript.reads == 1)
            #expect(rig.consent.records == [.borrowStart])
            let round = RiskNotices.notice(.borrowStart).lines
            #expect(transcript.shown == round + [RiskConsentGate.question] + round)
        }

        @Test func interactiveOtherAnswerIsRefused() async {
            let rig = T.rig(enabled: false, consented: [.borrowStart])
            let transcript = ConfirmationTranscript(answers: ["no"])
            let report = await rig.core.enable(input: transcript.input(interactive: true))
            #expect(report.err == ["cc-lane: 거부: consent_required"])
            #expect(rig.submitter.intents.isEmpty)
            #expect(rig.consent.records.isEmpty)
        }

        /// 동의를 기록하지 못하면 아무 의도도 내지 않고 거절 꼴로 끝난다.
        @Test func aConsentWriteFailureRefusesBeforeAnyIntent() async {
            let rig = T.rig(enabled: false, consented: [], consentFailure: .notAnObject("consent"))
            let report = await rig.core.enable(input: ConfirmationTranscript().input(flag: true))
            #expect(report.exit == 1)
            #expect(report.err.first == "cc-lane: 거부: config_key_not_object")
            #expect(report.err.contains { $0.contains("consent") })
            #expect(rig.submitter.intents.isEmpty)
            #expect(rig.flag.writes.isEmpty)
        }

        /// 사용법 오류는 고지보다 먼저 끝난다.
        @Test func usageErrorsComeBeforeTheNotice() async {
            let rig = T.rig(consented: [])
            let transcript = ConfirmationTranscript()
            let report = await rig.core.start("cc", input: transcript.input(flag: true))
            #expect(report.exit == 2)
            #expect(transcript.shown.isEmpty)
            #expect(rig.consent.records.isEmpty)
        }

        /// 차용의 실행 시점 판정은 동의 기록을 보지 않는다 — 동의가 없어도 켜진 스위치는 그대로 켜짐이다.
        @Test func statusFollowsTheSwitchAlone() {
            let rig = T.rig(enabled: true, consented: [])
            #expect(rig.core.readStatus().enabled)
        }
    }
}
