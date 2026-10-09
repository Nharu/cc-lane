import Testing
import Foundation
@testable import CCLaneKit

/// 타이밍 봉투 파일. 왕복, 손상 규칙, 미래 epoch, 선기록의 세 규칙을 본다.
@Suite struct SchedulerEnvelopeStoreTests {
    private let trash = FixtureTrash()
    /// 레거시 필드 이름은 조각으로 조립한다. 문면 그대로의 이름은 레거시 오라클 시험이 소유한다.
    private static let legacyName = "ccSwap" + "Generation"
    private static let now: Int64 = 1_700_000_000

    private func makeRoot() throws -> URL {
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-envelope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        return root
    }

    private func makeStore(_ root: URL,
                           writeData: (@Sendable (Data, URL) throws -> Void)? = nil) -> SchedulerEnvelopeStore {
        let paths = SchedulerPaths(vaultRoot: root.appendingPathComponent("vault", isDirectory: true))
        if let writeData { return SchedulerEnvelopeStore(paths: paths, writeData: writeData) }
        return SchedulerEnvelopeStore(paths: paths)
    }

    private func put(_ text: String, in store: SchedulerEnvelopeStore) throws {
        try store.paths.ensureDirectory()
        try Data(text.utf8).write(to: store.paths.envelopeFile)
    }

    private static let full = TimingEnvelope(
        lastSchedulerSwap: SchedulerSwapRecord(epoch: now - 100, from: "a", to: "b"),
        cooldownFromEpoch: now - 100,
        bindingSeen: BindingSeen(slug: "b", generation: 4, sinceEpoch: now - 100),
        targetBackoff: ["c": Backoff(steps: 2, untilEpoch: now + 1800)],
        submitBackoff: Backoff(steps: 1, untilEpoch: now + 30),
        attempting: AttemptingRow(target: "c", fromSlug: "b", laneGeneration: 4, atEpoch: now - 5),
        noticeLedger: ["no_candidate|a|five_hour|slide": now - 50])

    // MARK: - 왕복

    @Test func writtenEnvelopeReadsBackEqual() throws {
        let store = makeStore(try makeRoot())
        try store.write(Self.full)
        #expect(store.read() == .valid(Self.full))
    }

    @Test func fileCarriesSchemaAndSnakeCaseKeys() throws {
        let data = try SchedulerEnvelopeStore.encode(Self.full)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["schema"] as? String == "cc-lane-scheduler-envelope v1")
        for key in ["last_scheduler_swap", "cooldown_from_epoch", "binding_seen", "target_backoff",
                    "submit_backoff", "attempting", "notice_ledger"] {
            #expect(root[key] != nil, "키 \(key)")
        }
        let attempting = try #require(root["attempting"] as? [String: Any])
        #expect(Set(attempting.keys) == ["target", "from_slug", "lane_generation", "at_epoch"])
    }

    @Test func emptyEnvelopeRoundTrips() throws {
        let store = makeStore(try makeRoot())
        try store.write(.empty)
        #expect(store.read() == .valid(.empty))
    }

    @Test func absentFileLoadsEmptyWithoutWrite() throws {
        let store = makeStore(try makeRoot())
        #expect(store.read() == .absent)
        #expect(store.load(now: Self.now, inventoryIDs: ["a", "b"])
                == EnvelopeLoad(envelope: .empty, corrupted: false, needsWrite: false))
    }

    // MARK: - 손상

    @Test(arguments: [
        ("not json", "not_json"),
        (#"{"schema":"cc-lane-scheduler-envelope v2","target_backoff":{},"notice_ledger":{}}"#, "schema_mismatch"),
        (#"{"target_backoff":{},"notice_ledger":{}}"#, "schema_mismatch"),
        (#"{"schema":"cc-lane-scheduler-envelope v1","target_backoff":[],"notice_ledger":{}}"#, "malformed"),
        (#"{"schema":"cc-lane-scheduler-envelope v1"}"#, "malformed"),
    ])
    func corruptFileIsReportedWithReason(_ text: String, _ reason: String) throws {
        let store = makeStore(try makeRoot())
        try put(text, in: store)
        #expect(store.read() == .corrupt(reason))
    }

    @Test func oversizeFileIsCorrupt() throws {
        let store = makeStore(try makeRoot())
        try put(String(repeating: " ", count: SchedulerEnvelopeStore.readLimit + 1), in: store)
        #expect(store.read() == .corrupt("oversize"))
    }

    /// 손상되면 쿨다운과 체류를 지금부터 다시 시작하고, 모든 인벤토리 id 에 백오프 한 단계를 주고,
    /// 알림 원장을 비우고, 다시 쓰라고 알린다.
    @Test func corruptFileLoadsTheCorruptionRule() throws {
        let store = makeStore(try makeRoot())
        try put(#"{"schema":"cc-lane-scheduler-envelope v9"}"#, in: store)

        let load = store.load(now: Self.now, inventoryIDs: ["a", "b", "c"])

        #expect(load.corrupted)
        #expect(load.needsWrite)
        let envelope = load.envelope
        #expect(envelope.cooldownFromEpoch == Self.now)
        #expect(envelope.bindingSeen == nil)
        #expect(envelope.dwellBlocks(slug: "a", generation: 3, now: Self.now + 1799))
        #expect(envelope.lastSchedulerSwap == nil)
        #expect(envelope.attempting == nil)
        #expect(envelope.submitBackoff == nil)
        #expect(envelope.noticeLedger.isEmpty)
        for id in ["a", "b", "c"] {
            #expect(envelope.targetBackoff[id] == Backoff(steps: 1, untilEpoch: Self.now + 900), "id \(id)")
        }
        #expect(envelope.cooldownBlocks(.soft, now: Self.now + 899))
        #expect(!envelope.cooldownBlocks(.soft, now: Self.now + 900))
    }

    // MARK: - 미래 epoch

    @Test func futureEpochsReadAsNow() throws {
        let store = makeStore(try makeRoot())
        let future = Self.now + 86400
        let envelope = TimingEnvelope(
            lastSchedulerSwap: SchedulerSwapRecord(epoch: future, from: "a", to: "b"),
            cooldownFromEpoch: future,
            bindingSeen: BindingSeen(slug: "b", generation: 4, sinceEpoch: future),
            targetBackoff: ["c": Backoff(steps: 1, untilEpoch: future)],
            attempting: AttemptingRow(target: "c", fromSlug: "b", laneGeneration: 4, atEpoch: future),
            noticeLedger: ["k": future, "past": Self.now - 10])
        try store.write(envelope)

        let load = store.load(now: Self.now, inventoryIDs: ["a", "b", "c"])

        #expect(!load.corrupted)
        #expect(load.needsWrite)
        #expect(load.envelope.lastSchedulerSwap?.epoch == Self.now)
        #expect(load.envelope.cooldownFromEpoch == Self.now)
        #expect(load.envelope.bindingSeen?.sinceEpoch == Self.now)
        #expect(load.envelope.attempting?.atEpoch == Self.now)
        #expect(load.envelope.noticeLedger == ["k": Self.now, "past": Self.now - 10])
        // 백오프의 끝은 기준 시각이 아니라 기한이므로 그대로 둔다.
        #expect(load.envelope.targetBackoff["c"]?.untilEpoch == future)
    }

    @Test func pastEpochsLoadUnchangedWithoutWrite() throws {
        let store = makeStore(try makeRoot())
        try store.write(Self.full)
        let load = store.load(now: Self.now, inventoryIDs: ["a"])
        #expect(load == EnvelopeLoad(envelope: Self.full, corrupted: false, needsWrite: false))
    }

    // MARK: - 선기록

    /// 시험용 제출 관문. 래치를 걸 수 있고, 제출은 세기만 한다.
    private struct Gated {
        let submitter: GatedRebindSubmitter
        let gate: SafeIdleGate
        let io: ManualLatchIO
        let documentFile: URL
        let submissions: Submissions
        let audit: InMemoryAuditLog

        func submit(_ envelope: inout TimingEnvelope) -> SubmitResult {
            submitter.submit(SwapPlan(target: "b", targetConfigDir: "/acct/b", fromSlug: "a", laneGeneration: 3,
                                      trigger: .hard),
                             documentFile: documentFile, legacy: .value(7),
                             inputsAt: ClockMark(continuous: .zero, suspending: .zero), envelope: &envelope,
                             now: SchedulerEnvelopeStoreTests.now)
        }
    }

    private final class Submissions: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func record() { lock.lock(); count += 1; lock.unlock() }
        var total: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    private func makeGated(_ root: URL, store: SchedulerEnvelopeStore) throws -> Gated {
        let documentFile = root.appendingPathComponent(".claude.json")
        let document = #"{"userID":"u","\#(LaneGenerationWriter.laneKey)":3,"\#(Self.legacyName)":7}"#
        try Data(document.utf8).write(to: documentFile)
        let audit = InMemoryAuditLog()
        let io = ManualLatchIO()
        let gate = SafeIdleGate.load(
            store: SafeIdleLatchStore(paths: store.paths,
                                      writeData: { data, url in try data.write(to: url, options: .atomic) }),
            audit: audit, notices: NoticeGate(sink: RecordingNoticeSink()),
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, io: io)
        let submissions = Submissions()
        let submitter = GatedRebindSubmitter(
            gate: gate, interlock: LegacyCoexistenceInterlock(field: LegacyGenerationField(Self.legacyName)!),
            store: store, clocks: SteppedSchedulerClocks(), audit: audit, wakeHint: WakeHint(),
            submitRequest: { _ in
                submissions.record()
                let box = OutcomeBox()
                box.fulfill(.fault(.configCorrupt))
                return MutationHandle(id: UUID(), box: box)
            })
        return Gated(submitter: submitter, gate: gate, io: io, documentFile: documentFile, submissions: submissions,
                     audit: audit)
    }

    /// `.full` 의 throw 는 rename 뒤에 날 수 있다. 행이 디스크에 남았어도 제출하지 않고, 메모리에도 남긴다.
    @Test func prewriteThrowAfterCommitIsTreatedAsPossiblyCommitted() throws {
        let root = try makeRoot()
        let store = makeStore(root, writeData: { data, url in
            try data.write(to: url, options: .atomic)
            throw StoreError.writeFailed(errno: 5)
        })
        let gated = try makeGated(root, store: store)
        var envelope = TimingEnvelope.empty

        guard case .preWriteFailed = gated.submit(&envelope) else {
            Issue.record("선기록 throw 는 제출하지 않는다")
            return
        }
        #expect(gated.submissions.total == 0)
        let row = try #require(envelope.attempting)
        guard case .valid(let onDisk) = store.read() else {
            Issue.record("rename 은 끝났다")
            return
        }
        #expect(onDisk.attempting == row)
        #expect(gated.audit.last(event: "scheduler_prewrite_failed") != nil)
    }

    /// 래치 중 `.held` 로 돌아오면 같은 패스에서 행을 지운 봉투를 디스크에 쓴다.
    @Test func returnWithoutSubmissionClearsAttemptingInTheSamePass() throws {
        let root = try makeRoot()
        let store = makeStore(root)
        let gated = try makeGated(root, store: store)
        gated.gate.engage(.stuckMutation, evidenceKey: "stuck_mutation:fixture", detail: LatchDetail())
        gated.io.drain()
        var envelope = TimingEnvelope.empty

        guard case .held = gated.submit(&envelope) else {
            Issue.record("래치 중에는 보류다")
            return
        }
        #expect(gated.submissions.total == 0)
        #expect(envelope.attempting == nil)
        #expect(store.read() == .valid(envelope))
        #expect(gated.audit.last(event: "scheduler_submit_aborted")?.fields["reason"] == .string("latched"))
    }

    /// 실행 중인 프로세스에 남은 자기 행은 다음 틱이 지우기만 한다 — 쿨다운도 백오프도 스왑 기록도 없다.
    /// 행이 스왑으로 세어지는 것은 시작할 때의 분류뿐이다.
    @Test func runningProcessDoesNotCountItsOwnRowAsSwap() throws {
        let root = try makeRoot()
        let store = makeStore(root)
        let row = AttemptingRow(target: "b", fromSlug: "a", laneGeneration: 3, atEpoch: Self.now - 10)
        let envelope = TimingEnvelope(attempting: row)
        try store.write(envelope)

        let audit = InMemoryAuditLog()
        let notices = NoticeGate(sink: RecordingNoticeSink())
        let gate = SafeIdleGate.load(
            store: SafeIdleLatchStore(paths: store.paths,
                                      writeData: { data, url in try data.write(to: url, options: .atomic) }),
            audit: audit, notices: notices, now: { Date(timeIntervalSince1970: 1_700_000_000) }, io: ManualLatchIO())
        let clocks = SteppedSchedulerClocks()
        let wakeHint = WakeHint()
        let gated = try makeGated(root, store: store)
        let scheduler = InteractiveScheduler(
            gate: gate, facts: UnusableFacts(), submitter: gated.submitter, store: store, notices: notices,
            audit: audit, heartbeat: TickHeartbeat(), clocks: clocks, mutationClock: MutationClock(),
            wakeHint: wakeHint, config: .init(), laneRoot: "/lanes/cc", envelope: envelope, envelopeOnDisk: true)

        scheduler.runTick()

        let after = scheduler.envelope
        #expect(after.attempting == nil)
        #expect(after.lastSchedulerSwap == nil)
        #expect(after.cooldownFromEpoch == nil)
        #expect(after.targetBackoff.isEmpty)
        #expect(after.bindingSeen == nil)
        #expect(store.read() == .valid(after))

        // 같은 행을 시작할 때 분류하면 그때는 센다.
        var started = envelope
        InterruptedAttemptClassifier.apply(.landed(generationAfter: 4), of: row, to: &started)
        #expect(started.lastSchedulerSwap == SchedulerSwapRecord(epoch: Self.now - 10, from: "a", to: "b"))
        var unwritten = envelope
        InterruptedAttemptClassifier.apply(.unwritten, of: row, to: &unwritten)
        #expect(unwritten.cooldownFromEpoch == Self.now - 10)
        #expect(unwritten.targetBackoff["b"]?.steps == 1)
    }

    /// 인벤토리를 읽을 수 없다 — 정책이 보류하므로 제출도 B단계도 없다.
    private struct UnusableFacts: SchedulerFactSource {
        func gather(now: Double, wakeEpoch: Double) -> GatheredFacts {
            GatheredFacts(policy: PolicyFacts(now: now, wakeEpoch: wakeEpoch, laneRoot: "/lanes/cc",
                                              inventory: .unusable("fixture"), usage: .unusable(.fileUnavailable),
                                              pool: .unreadable, cc: .unreadable("fixture"), cci: .unreadable("fixture")),
                          lanes: LaneBindingPass(pool: .unreadable, cc: .unreadable("fixture"),
                                                 cci: .unreadable("fixture"),
                                                 legacy: .failure(.documentUnreadable(path: "")), ccDocumentFile: nil))
        }

        func safety(laneRoot: BorrowGroupMember, candidates: [BorrowGroupMember]) -> SafetyFacts {
            SafetyFacts(laneRoot: .undecidable, candidates: [:])
        }
    }
}
