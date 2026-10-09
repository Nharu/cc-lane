import Testing
import Foundation
@testable import CCLaneKit

/// 제출 관문. 가짜 조정자 제출 횟수와 봉투 쓰기 순서를 잰다.
@Suite struct GatedRebindSubmitterTests {
    private let trash = FixtureTrash()
    /// 레거시 필드 이름은 조각으로 조립한다. 문면 그대로의 이름은 레거시 오라클 시험이 소유한다.
    private static let legacyName = "ccSwap" + "Generation"
    private static let legacyField = LegacyGenerationField(legacyName)!

    /// 봉투 쓰기를 기록하고, 쓰는 동안 훅을 돌리고, 실패를 주입한다.
    private final class EnvelopeWrites: @unchecked Sendable {
        private let lock = NSLock()
        private var written: [TimingEnvelope] = []
        private var hook: (() -> Void)?
        private var failing: Set<Int> = []
        private var attempts = 0
        private var log: [String] = []

        func onWrite(_ body: (() -> Void)?) { lock.lock(); hook = body; lock.unlock() }
        func failWrite(attempt: Int) { lock.lock(); failing.insert(attempt); lock.unlock() }
        func note(_ entry: String) { lock.lock(); log.append(entry); lock.unlock() }

        func write(_ data: Data, _ url: URL) throws {
            lock.lock()
            attempts += 1
            let attempt = attempts
            let body = hook
            log.append("write")
            lock.unlock()
            body?()
            if failingContains(attempt) { throw StoreError.writeFailed(errno: 5) }
            try data.write(to: url, options: .atomic)
            if case .valid(let envelope) = SchedulerEnvelopeStore.decode(data) {
                lock.lock(); written.append(envelope); lock.unlock()
            }
        }

        private func failingContains(_ attempt: Int) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return failing.contains(attempt)
        }

        var envelopes: [TimingEnvelope] { lock.lock(); defer { lock.unlock() }; return written }
        var events: [String] { lock.lock(); defer { lock.unlock() }; return log }
    }

    /// 제출 요청을 세고 실제 조정자로 넘긴다.
    private final class Submissions: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [MutationRequest] = []

        func record(_ request: MutationRequest) { lock.lock(); requests.append(request); lock.unlock() }
        var all: [MutationRequest] { lock.lock(); defer { lock.unlock() }; return requests }
    }

    private struct Harness {
        let documentFile: URL
        let clocks: SteppedSchedulerClocks
        let writes: EnvelopeWrites
        let submissions: Submissions
        let audit: InMemoryAuditLog
        let gate: SafeIdleGate
        let io: ManualLatchIO
        let store: SchedulerEnvelopeStore
        let wakeHint: WakeHint
        let submitter: GatedRebindSubmitter
        let mechanism: FakeMutationMechanism

        func setLegacy(_ value: Int) throws {
            let document = #"{"userID":"u","\#(LaneGenerationWriter.laneKey)":3,"#
                + #""\#(GatedRebindSubmitterTests.legacyName)":\#(value)}"#
            try Data(document.utf8).write(to: documentFile)
        }

        func submit(_ plan: SwapPlan = GatedRebindSubmitterTests.plan, envelope: inout TimingEnvelope,
                    inputsAt mark: ClockMark? = nil) -> SubmitResult {
            submitter.submit(plan, documentFile: documentFile, legacy: .value(7),
                             inputsAt: mark ?? ClockMark.read(clocks), envelope: &envelope, now: 1_700_000_000)
        }
    }

    private static let plan = SwapPlan(target: "b", targetConfigDir: "/fixture/.claude-b", fromSlug: "a",
                                       laneGeneration: 3, trigger: .hard)

    private func makeHarness() throws -> Harness {
        let fm = FileManager.default
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-submitter-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        let documentFile = root.appendingPathComponent(".claude.json")
        let lockDir = root.appendingPathComponent("lock", isDirectory: true)
        try fm.createDirectory(at: lockDir, withIntermediateDirectories: true)

        let paths = SchedulerPaths(vaultRoot: root.appendingPathComponent("vault", isDirectory: true))
        let writes = EnvelopeWrites()
        let store = SchedulerEnvelopeStore(paths: paths, writeData: { data, url in try writes.write(data, url) })
        let audit = InMemoryAuditLog()
        let io = ManualLatchIO()
        let gate = SafeIdleGate.load(
            store: SafeIdleLatchStore(paths: paths, writeData: { data, url in try data.write(to: url, options: .atomic) }),
            audit: audit, notices: NoticeGate(sink: RecordingNoticeSink()),
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, io: io)
        let clocks = SteppedSchedulerClocks()
        let mechanism = FakeMutationMechanism()
        mechanism.configure {
            $0.observation = LaneObservation(lane: .cc, boundSlug: "a", boundAccountUuid: "uuid-a", laneGeneration: 3)
            $0.applyResult = .rebound(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "uuid-b", generationAfter: 4))
        }
        let coordinator = MutationCoordinator(vaultDirectory: lockDir, laneLock: try LaneLock(vaultDirectory: lockDir),
                                              mechanism: mechanism, childSpawner: NoopChildSpawner(),
                                              audit: InMemoryAuditLog(), sidecarWriter: InMemoryAtomicWriter(),
                                              config: CoordinatorConfig(debounceWindow: .zero))
        let submissions = Submissions()
        let wakeHint = WakeHint()
        let submitter = GatedRebindSubmitter(
            gate: gate, interlock: LegacyCoexistenceInterlock(field: Self.legacyField), store: store, clocks: clocks,
            audit: audit, wakeHint: wakeHint,
            submitRequest: { request in
                writes.note("submit")
                submissions.record(request)
                return coordinator.submit(request)
            })
        let harness = Harness(documentFile: documentFile, clocks: clocks, writes: writes, submissions: submissions,
                              audit: audit, gate: gate, io: io, store: store, wakeHint: wakeHint,
                              submitter: submitter, mechanism: mechanism)
        try harness.setLegacy(7)
        return harness
    }

    private func reason(_ audit: InMemoryAuditLog) -> AuditValue? {
        audit.last(event: "scheduler_submit_aborted")?.fields["reason"]
    }

    // MARK: - 신선도 가드

    @Test func continuousJumpDuringPrewriteAbortsAsStaleAndClearsAttempting() throws {
        let harness = try makeHarness()
        let start = ClockMark.read(harness.clocks)
        harness.writes.onWrite { harness.clocks.awake(600) }
        var envelope = TimingEnvelope.empty

        let result = harness.submit(envelope: &envelope, inputsAt: start)

        guard case .aborted(.stale) = result else {
            Issue.record("신선도 가드가 막아야 한다: \(result)")
            return
        }
        #expect(harness.submissions.all.isEmpty)
        #expect(envelope.attempting == nil)
        #expect(harness.writes.envelopes.count == 2)
        #expect(harness.writes.envelopes.first?.attempting != nil)
        #expect(harness.writes.envelopes.last?.attempting == nil)
        #expect(reason(harness.audit) == .string("stale"))
    }

    @Test func sleepDuringPrewriteAbortsAsWoke() throws {
        let harness = try makeHarness()
        let start = ClockMark.read(harness.clocks)
        harness.writes.onWrite { harness.clocks.advance(wall: 600, suspending: 0, continuous: 600) }
        var envelope = TimingEnvelope.empty

        let result = harness.submit(envelope: &envelope, inputsAt: start)

        guard case .aborted(.woke) = result else {
            Issue.record("깨어남이 막아야 한다: \(result)")
            return
        }
        #expect(harness.submissions.all.isEmpty)
        #expect(envelope.attempting == nil)
        #expect(reason(harness.audit) == .string("woke"))
    }

    @Test func wakeHintAbortsAsWoke() throws {
        let harness = try makeHarness()
        harness.wakeHint.raise()
        var envelope = TimingEnvelope.empty

        guard case .aborted(.woke) = harness.submit(envelope: &envelope) else {
            Issue.record("깨어남 힌트가 막아야 한다")
            return
        }
        #expect(harness.submissions.all.isEmpty)
    }

    @Test func fiveSecondsIsStillFresh() async throws {
        let harness = try makeHarness()
        let start = ClockMark.read(harness.clocks)
        harness.writes.onWrite { harness.clocks.awake(5) }
        var envelope = TimingEnvelope.empty

        guard case .submitted(let handle, _, _) = harness.submit(envelope: &envelope, inputsAt: start) else {
            Issue.record("5초는 신선하다")
            return
        }
        _ = await handle.outcome
        #expect(harness.submissions.all.count == 1)
    }

    // MARK: - 순서

    @Test func orderIsInterlockThenPrewriteThenGateThenSubmit() async throws {
        let harness = try makeHarness()
        // 선기록 중에 레거시가 움직여도 연동 판정은 이미 끝났다 — 연동은 선기록보다 앞선다.
        harness.writes.onWrite { try? harness.setLegacy(8) }
        var envelope = TimingEnvelope.empty

        guard case .submitted(let handle, let id, _) = harness.submit(envelope: &envelope) else {
            Issue.record("제출돼야 한다")
            return
        }
        #expect(harness.writes.events == ["write", "submit"])
        #expect(harness.gate.pendingSubmission()?.id == id)
        let row = try #require(envelope.attempting)
        #expect(row == AttemptingRow(target: "b", fromSlug: "a", laneGeneration: 3, atEpoch: 1_700_000_000))
        #expect(harness.writes.envelopes.first?.attempting == row)
        _ = await handle.outcome
    }

    @Test func requestIsExpectReboundByScheduler() async throws {
        let harness = try makeHarness()
        var envelope = TimingEnvelope.empty
        guard case .submitted(let handle, _, _) = harness.submit(envelope: &envelope) else {
            Issue.record("제출돼야 한다")
            return
        }
        _ = await handle.outcome
        let request = try #require(harness.submissions.all.first)
        #expect(request.intent == .rebind(lane: .cc, targetSlug: "b"))
        #expect(request.precondition == .expect(slug: "a", generation: 3))
        #expect(request.actor == .scheduler)
        #expect(request.coalescingKey == GatedRebindSubmitter.request(for: Self.plan).coalescingKey)
    }

    // MARK: - 게이트

    @Test func latchedGateHoldsAndClearsAttempting() throws {
        let harness = try makeHarness()
        harness.gate.engage(.stuckMutation, evidenceKey: "stuck_mutation:1", detail: LatchDetail())
        harness.io.drain()
        var envelope = TimingEnvelope.empty

        guard case .held = harness.submit(envelope: &envelope) else {
            Issue.record("래치 중에는 보류다")
            return
        }
        #expect(harness.submissions.all.isEmpty)
        #expect(envelope.attempting == nil)
        #expect(reason(harness.audit) == .string("latched"))
    }

    @Test func pendingSubmissionReturnsInFlight() async throws {
        let harness = try makeHarness()
        var first = TimingEnvelope.empty
        guard case .submitted(let handle, _, _) = harness.submit(envelope: &first) else {
            Issue.record("첫 제출은 통과한다")
            return
        }
        var second = TimingEnvelope.empty
        guard case .inFlight = harness.submit(envelope: &second) else {
            Issue.record("결과를 기다리는 제출이 있으면 inFlight 다")
            return
        }
        #expect(harness.submissions.all.count == 1)
        #expect(second.attempting == nil)
        _ = await handle.outcome
    }

    // MARK: - 레거시

    @Test func legacyMoveRefusesBeforePrewrite() throws {
        let harness = try makeHarness()
        try harness.setLegacy(8)
        var envelope = TimingEnvelope.empty

        let result = harness.submit(envelope: &envelope)

        guard case .refusedLegacy(let verdict) = result else {
            Issue.record("레거시 이동은 거부다: \(result)")
            return
        }
        #expect(verdict == .refusedLegacyMoved(from: .value(7), to: .value(8)))
        #expect(harness.writes.events.isEmpty)
        #expect(harness.submissions.all.isEmpty)
        #expect(envelope.attempting == nil)
    }

    /// 대화형 정문과 같은 연동이 같은 문서에 대해 같은 판정을 낸다.
    @Test func legacyRefusalMatchesInteractiveFront() async throws {
        let harness = try makeHarness()
        let laneRoot = harness.documentFile.deletingLastPathComponent()
        let leases = laneRoot.appendingPathComponent("leases", isDirectory: true)
        try FileManager.default.createDirectory(at: leases, withIntermediateDirectories: true)
        let lockDir = laneRoot.appendingPathComponent("front-lock", isDirectory: true)
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        let front = InteractiveRebind(
            env: EngineEnv(vaultRoot: laneRoot.appendingPathComponent("front-vault"),
                           runStateRoot: laneRoot.appendingPathComponent("run"), laneConfigRoots: ["cc": laneRoot]),
            directoryGuard: DirectoryMutationGuard(reader: LeaseTableReader(leasesDirectory: leases),
                                                   probe: FakeProcessProbe()),
            interlock: LegacyCoexistenceInterlock(field: Self.legacyField),
            coordinator: MutationCoordinator(vaultDirectory: lockDir, laneLock: try LaneLock(vaultDirectory: lockDir),
                                             mechanism: FakeMutationMechanism(), childSpawner: NoopChildSpawner(),
                                             audit: InMemoryAuditLog(), sidecarWriter: InMemoryAtomicWriter()))
        let ticket = try front.prepare(lane: .cc).get()
        try harness.setLegacy(8)

        let frontResult = await front.rebind(ticket, targetSlug: "b")
        var envelope = TimingEnvelope.empty
        let gated = harness.submit(envelope: &envelope)

        guard case .refusedLegacy(let verdict) = gated else {
            Issue.record("관문도 거부해야 한다: \(gated)")
            return
        }
        #expect(frontResult == .refused(.legacy(verdict)))
    }

    // MARK: - 선기록 실패

    @Test func prewriteFailureKeepsRowInMemoryAndSubmitsNothing() throws {
        let harness = try makeHarness()
        harness.writes.failWrite(attempt: 1)
        var envelope = TimingEnvelope.empty

        guard case .preWriteFailed = harness.submit(envelope: &envelope) else {
            Issue.record("선기록 실패는 제출하지 않는다")
            return
        }
        #expect(harness.submissions.all.isEmpty)
        #expect(envelope.attempting != nil)
        #expect(harness.audit.last(event: "scheduler_prewrite_failed") != nil)
    }

    @Test func clearFailureAfterAbortKeepsRowAndAudits() throws {
        let harness = try makeHarness()
        harness.writes.onWrite { harness.clocks.awake(600) }
        harness.writes.failWrite(attempt: 2)
        var envelope = TimingEnvelope.empty

        guard case .aborted(.stale) = harness.submit(envelope: &envelope) else {
            Issue.record("신선도 가드가 막아야 한다")
            return
        }
        #expect(envelope.attempting != nil)
        let row = try #require(harness.audit.last(event: "scheduler_submit_aborted"))
        #expect(row.fields["clear_failed"] != nil)
    }
}
