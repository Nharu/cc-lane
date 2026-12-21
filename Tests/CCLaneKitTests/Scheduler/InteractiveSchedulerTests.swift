import Testing
import Foundation
@testable import CCLaneKit

/// 대화형 스케줄러. 사실 출처와 조정자 결과를 가짜로 바꾸고, 래치·봉투·알림은 실제 타입을 쓴다.
///
/// 레인 `cc` 는 `a` 에 generation 3 으로 묶여 있고 하드 트리거가 서 있다. 후보는 `b` 하나다.
@Suite struct InteractiveSchedulerTests {
    private let trash = FixtureTrash()
    /// 레거시 필드 이름은 조각으로 조립한다. 문면 그대로의 이름은 레거시 오라클 시험이 소유한다.
    private static let legacyName = "ccSwap" + "Generation"
    private static let laneRoot = "/lanes/cc"
    private static let wall0: Int64 = 1_700_000_000

    // MARK: - 가짜

    /// 사실 출처. 읽기 횟수와 겹친 진입을 세고, 안전 판정을 순서대로 돌려준다.
    private final class ScriptedFacts: SchedulerFactSource, @unchecked Sendable {
        private let lock = NSLock()
        private var peak = 0.98
        /// 값이 있으면 레인 루트에 파킹된 계정의 행을 이 사용률로 함께 싣는다.
        private var laneRootPeak: Double?
        private var safetyScript: [SafetyFacts] = []
        private var gathers = 0
        private var safeties = 0
        private var inside = 0
        private var maxInside = 0
        private var gatherDelay: TimeInterval = 0
        let documentFile: URL

        init(documentFile: URL) {
            self.documentFile = documentFile
        }

        func setPeak(_ value: Double) { lock.lock(); peak = value; lock.unlock() }
        func parkAtLaneRoot(peak: Double) { lock.lock(); laneRootPeak = peak; lock.unlock() }
        func script(_ results: [SafetyFacts]) { lock.lock(); safetyScript = results; lock.unlock() }
        func slowGather(_ seconds: TimeInterval) { lock.lock(); gatherDelay = seconds; lock.unlock() }

        var gatherCount: Int { lock.lock(); defer { lock.unlock() }; return gathers }
        var safetyCount: Int { lock.lock(); defer { lock.unlock() }; return safeties }
        var maxConcurrentGathers: Int { lock.lock(); defer { lock.unlock() }; return maxInside }

        static func window(_ utilization: Double, now: Double) -> WindowFacts {
            .observed(WindowObservation(utilization: utilization, resetsAtEpoch: now + 3600,
                                        observedAtEpoch: now - 30, source: "oauth-usage"))
        }

        func gather(now: Double, wakeEpoch: Double) -> GatheredFacts {
            lock.lock()
            gathers += 1
            inside += 1
            maxInside = max(maxInside, inside)
            let lanePeak = peak
            let parkedPeak = laneRootPeak
            let delay = gatherDelay
            lock.unlock()
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            defer { lock.lock(); inside -= 1; lock.unlock() }

            let parked = parkedPeak.map {
                AccountUsageFacts(id: "cc", configDir: InteractiveSchedulerTests.laneRoot, orgHash: "g0", login: nil,
                                  status: nil, exhaustedUntilEpoch: nil, fiveHour: Self.window($0, now: now),
                                  sevenDay: Self.window($0 / 2, now: now))
            }
            let rows = (parked.map { [$0] } ?? []) + [
                AccountUsageFacts(id: "a", configDir: parked == nil ? InteractiveSchedulerTests.laneRoot : "/acct/a",
                                  orgHash: "g1", login: "ok", status: nil, exhaustedUntilEpoch: nil, fiveHour: Self.window(lanePeak, now: now),
                                  sevenDay: Self.window(lanePeak / 2, now: now)),
                AccountUsageFacts(id: "b", configDir: "/acct/b", orgHash: "g2", login: "ok", status: nil,
                                  exhaustedUntilEpoch: nil, fiveHour: Self.window(0.3, now: now),
                                  sevenDay: Self.window(0.15, now: now)),
            ]
            let cc = LaneBindingFacts.bound(LaneBound(slug: "a", laneGeneration: 3, documentAccountUuid: "u-a",
                                                      snapshotAccountUuid: "u-a"))
            let inventory: [ReservedAccountFacts] = [
                ReservedAccountFacts(id: "a", configDir: "/acct/a", interactiveReserved: true, unattended: .disabled),
                ReservedAccountFacts(id: "b", configDir: "/acct/b", interactiveReserved: true, unattended: .disabled),
            ]
            // 시작은 깨어남이다 — 사용량 파일은 깨어남보다 늦게 쓰였어야 쓸 수 있다.
            let writtenAt = max(now - 5, wakeEpoch + 1)
            let policy = PolicyFacts(now: now, wakeEpoch: wakeEpoch, laneRoot: InteractiveSchedulerTests.laneRoot,
                                     inventory: .valid(inventory),
                                     usage: .present(writtenAtEpoch: writtenAt, publishIntervalSeconds: 60, accounts: rows),
                                     pool: .present(slugs: ["a", "b"]), cc: cc, cci: .unbound)
            let lanes = LaneBindingPass(pool: .present(slugs: ["a", "b"]), cc: cc, cci: .unbound,
                                        legacy: .success(.value(7)), ccDocumentFile: documentFile)
            return GatheredFacts(policy: policy, lanes: lanes)
        }

        func safety(laneRoot: BorrowGroupMember, candidates: [BorrowGroupMember]) -> SafetyFacts {
            lock.lock(); defer { lock.unlock() }
            safeties += 1
            if !safetyScript.isEmpty { return safetyScript.removeFirst() }
            return SafetyFacts(laneRoot: .idle,
                               candidates: Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, DirSafety.idle) }))
        }
    }

    /// 조정자 대신 결과 상자를 돌려주고, 시험이 결과를 손으로 채운다.
    private final class ScriptedCoordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [MutationRequest] = []
        private var boxes: [OutcomeBox] = []

        func submit(_ request: MutationRequest) -> MutationHandle {
            let box = OutcomeBox()
            lock.lock()
            requests.append(request)
            boxes.append(box)
            lock.unlock()
            return MutationHandle(id: UUID(), box: box)
        }

        func fulfillLast(_ outcome: MutationOutcome) {
            lock.lock()
            let box = boxes.last
            lock.unlock()
            box?.fulfill(outcome)
        }

        var submitted: [MutationRequest] { lock.lock(); defer { lock.unlock() }; return requests }
    }

    /// 봉투 쓰기를 센다.
    private final class EnvelopeWrites: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var failing = false

        func fail(_ value: Bool) { lock.lock(); failing = value; lock.unlock() }

        func write(_ data: Data, _ url: URL) throws {
            lock.lock(); count += 1; let fails = failing; lock.unlock()
            if fails { throw CocoaError(.fileWriteNoPermission) }
            try data.write(to: url, options: .atomic)
        }

        var total: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    private struct Harness {
        let scheduler: InteractiveScheduler
        let facts: ScriptedFacts
        let coordinator: ScriptedCoordinator
        let writes: EnvelopeWrites
        let clocks: SteppedSchedulerClocks
        let gate: SafeIdleGate
        let io: ManualLatchIO
        let audit: InMemoryAuditLog
        let sink: RecordingNoticeSink
        let store: SchedulerEnvelopeStore
        let heartbeat: TickHeartbeat
        /// 자동 스왑 스위치가 읽는 정책 설정 파일. 처음에는 스위치 `true` 와 현재 판 `auto-swap` 동의가 들어 있다.
        let configFile: URL

        func setAutoSwap(_ text: String) throws {
            try Data(text.utf8).write(to: configFile, options: .atomic)
        }

        /// 틱 하나를 돌려 제출까지 가고, 결과를 채운 뒤 처리될 때까지 기다린다.
        func drive(_ outcome: MutationOutcome, before: (() -> Void)? = nil) async {
            scheduler.runTick()
            before?()
            coordinator.fulfillLast(outcome)
            await scheduler.waitForOutcome()
            io.drain()
        }

        func events(_ name: String) -> [AuditEvent] { audit.recorded().filter { $0.event == name } }

        var lastDisposition: AuditValue? { audit.last(event: "scheduler_outcome")?.fields["disposition"] }

        var now: Int64 { Int64(clocks.wall().timeIntervalSince1970.rounded(.down)) }
    }

    /// 자동 스왑을 켜는 설정: 스위치 `true` 와 현재 판 `auto-swap` 동의.
    private static let autoSwapOn =
        #"{"autoSwap":{"enabled":true},"consent":{"auto-swap":{"version":1,"acceptedAt":"2026-01-01T00:00:00Z"}}}"#

    /// `autoSwapConfig` 가 `nil` 이면 설정 파일을 만들지 않는다.
    private func makeHarness(envelope: TimingEnvelope = .empty, envelopeOnDisk: Bool = true,
                             config: CoordinatorConfig = .init(),
                             autoSwapConfig: String? = autoSwapOn) throws -> Harness {
        let fm = FileManager.default
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-scheduler-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        let documentFile = root.appendingPathComponent(".claude.json")
        let document = #"{"userID":"u","\#(LaneGenerationWriter.laneKey)":3,"\#(Self.legacyName)":7}"#
        try Data(document.utf8).write(to: documentFile)

        let paths = SchedulerPaths(vaultRoot: root.appendingPathComponent("vault", isDirectory: true))
        let writes = EnvelopeWrites()
        let store = SchedulerEnvelopeStore(paths: paths, writeData: { data, url in try writes.write(data, url) })
        let audit = InMemoryAuditLog()
        let sink = RecordingNoticeSink()
        let notices = NoticeGate(sink: sink)
        let io = ManualLatchIO()
        let gate = SafeIdleGate.load(
            store: SafeIdleLatchStore(paths: paths, writeData: { data, url in try data.write(to: url, options: .atomic) }),
            audit: audit, notices: notices, now: { Date(timeIntervalSince1970: 1_700_000_000) }, io: io)
        let clocks = SteppedSchedulerClocks()
        let wakeHint = WakeHint()
        let coordinator = ScriptedCoordinator()
        let submitter = GatedRebindSubmitter(
            gate: gate, interlock: LegacyCoexistenceInterlock(field: LegacyGenerationField(Self.legacyName)!),
            store: store, clocks: clocks, audit: audit, wakeHint: wakeHint,
            submitRequest: { coordinator.submit($0) })
        let facts = ScriptedFacts(documentFile: documentFile)
        let heartbeat = TickHeartbeat()
        let configFile = root.appendingPathComponent("cc-swap.config.json")
        if let autoSwapConfig { try Data(autoSwapConfig.utf8).write(to: configFile) }
        let scheduler = InteractiveScheduler(
            gate: gate, facts: facts, submitter: submitter, store: store, notices: notices, audit: audit,
            heartbeat: heartbeat, clocks: clocks, mutationClock: MutationClock(), wakeHint: wakeHint,
            config: config, laneRoot: Self.laneRoot, envelope: envelope, envelopeOnDisk: envelopeOnDisk,
            autoSwap: AutoSwapSwitch(file: configFile))
        return Harness(scheduler: scheduler, facts: facts, coordinator: coordinator, writes: writes, clocks: clocks,
                       gate: gate, io: io, audit: audit, sink: sink, store: store, heartbeat: heartbeat,
                       configFile: configFile)
    }

    // MARK: - 제출

    @Test func hardTriggerSubmitsExpectRebindToTheBestCandidate() async throws {
        let harness = try makeHarness()
        harness.scheduler.runTick()

        let request = try #require(harness.coordinator.submitted.first)
        #expect(request.intent == .rebind(lane: .cc, targetSlug: "b"))
        #expect(request.precondition == .expect(slug: "a", generation: 3))
        #expect(request.actor == .scheduler)
        #expect(harness.scheduler.envelope.attempting?.target == "b")
        #expect(harness.events("scheduler_submitted").count == 1)

        harness.coordinator.fulfillLast(.applied(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u-b",
                                                             generationAfter: 4)))
        await harness.scheduler.waitForOutcome()
    }

    // MARK: - 결과 표

    @Test func appliedRecordsSwapAndRechecks() async throws {
        let harness = try makeHarness(envelope: TimingEnvelope(targetBackoff: ["b": Backoff(steps: 2, untilEpoch: 0)]))
        await harness.drive(.applied(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u-b", generationAfter: 4)))

        let envelope = harness.scheduler.envelope
        #expect(harness.lastDisposition == .string("swapped"))
        #expect(envelope.lastSchedulerSwap == SchedulerSwapRecord(epoch: Self.wall0, from: "a", to: "b"))
        #expect(envelope.bindingSeen == BindingSeen(slug: "b", generation: 4, sinceEpoch: Self.wall0))
        #expect(envelope.targetBackoff["b"] == nil)
        #expect(envelope.attempting == nil)
        #expect(harness.sink.recorded().contains(.swapApplied(from: "a", to: "b")))
        // B단계 한 번과 사후 재확인 한 번.
        #expect(harness.facts.safetyCount == 2)
        #expect(harness.events("scheduler_post_swap_violation").isEmpty)
        #expect(harness.gate.state == .clear)
        // 디스크도 같은 봉투다.
        #expect(harness.store.read() == .valid(envelope))
    }

    @Test func droppedPreconditionMismatchIsQuiet() async throws {
        let harness = try makeHarness()
        await harness.drive(.droppedPreconditionMismatch(
            expected: .expect(slug: "a", generation: 3),
            observed: LaneObservation(lane: .cc, boundSlug: "c", boundAccountUuid: "u-c", laneGeneration: 5)))

        let envelope = harness.scheduler.envelope
        #expect(harness.lastDisposition == .string("quiet"))
        #expect(envelope.cooldownFromEpoch == nil)
        #expect(envelope.targetBackoff.isEmpty)
        #expect(envelope.submitBackoff == nil)
        #expect(envelope.attempting == nil)
        #expect(harness.sink.recorded().isEmpty)
    }

    @Test func autoRolledBackStartsCooldownAndBacksOffTarget() async throws {
        let harness = try makeHarness()
        await harness.drive(.autoRolledBack(RollbackReport(lane: .cc, restoredGeneration: 3, reason: .verifyFailed,
                                                           cause: .other("fixture"))))

        let envelope = harness.scheduler.envelope
        #expect(harness.lastDisposition == .string("rolled_back"))
        #expect(envelope.cooldownFromEpoch == Self.wall0)
        #expect(envelope.targetBackoff["b"] == Backoff(steps: 1, untilEpoch: Self.wall0 + 900))
        #expect(harness.sink.recorded() == [.swapRolledBack(target: "b")])
    }

    static let unreachableOutcomes: [MutationOutcome] = [
        .refreshed(slug: "b"),
        .rolledBack(RollbackReport(lane: .cc, restoredGeneration: 3, reason: .userRequested, cause: nil)),
    ]

    @Test(arguments: unreachableOutcomes)
    func unreachableOutcomeIsAuditedAndBacksOffTarget(_ outcome: MutationOutcome) async throws {
        let harness = try makeHarness()
        await harness.drive(outcome)

        let envelope = harness.scheduler.envelope
        #expect(harness.lastDisposition == .string("unexpected"))
        let row = try #require(harness.audit.last(event: "unexpected_outcome"))
        #expect(row.fields["outcome"] == .string(InteractiveScheduler.code(outcome)))
        #expect(envelope.targetBackoff["b"]?.steps == 1)
        #expect(envelope.submitBackoff == nil)
        #expect(harness.sink.recorded().isEmpty)
    }

    static let latchingFaults: [MutationFault] = [
        .lockHeldByStuckHolder,
        .rollbackFailedStateUnknown(RollbackFailure(lane: .cc, stage: "fixture", cause: .other("fixture"))),
        .unreapableChildLockRetained(StuckHolderReport(lane: .cc, slug: "b", childPid: nil,
                                                       heldSince: Date(timeIntervalSince1970: 1_700_000_000))),
    ]

    @Test(arguments: latchingFaults)
    func latchingFaultLatchesBeforePendingClears(_ fault: MutationFault) async throws {
        let harness = try makeHarness()
        await harness.drive(.fault(fault))

        guard case .engaged = harness.gate.state else {
            Issue.record("래치되어야 한다: \(fault)")
            return
        }
        #expect(harness.gate.pendingSubmission() == nil)
        #expect(harness.lastDisposition == .string("latched"))
        let envelope = harness.scheduler.envelope
        #expect(envelope.targetBackoff.isEmpty)
        #expect(envelope.submitBackoff == nil)
        #expect(envelope.cooldownFromEpoch == nil)
        #expect(harness.sink.count { if case .latched = $0 { return true }; return false } == 1)

        // 다음 틱은 래치를 보고 아무것도 모으지 않는다.
        let gathers = harness.facts.gatherCount
        harness.scheduler.runTick()
        #expect(harness.facts.gatherCount == gathers)
        #expect(harness.audit.last(event: "scheduler_hold")?.fields["reason"] == .string("latched"))
    }

    @Test func driftRefusalSustainsTargetBackoff() async throws {
        let harness = try makeHarness()
        await harness.drive(.fault(.rollbackRefusedLaneDrifted(LaneDriftReport(
            lane: .cc, expectedPostAccountUuid: "u-a", liveAccountUuid: "u-x", expectedGenerationAfter: 4,
            liveLaneGeneration: 6))))

        let envelope = harness.scheduler.envelope
        #expect(harness.lastDisposition == .string("drifted"))
        #expect(envelope.cooldownFromEpoch == Self.wall0)
        #expect(envelope.targetBackoff["b"]?.untilEpoch == Self.wall0 + 86400)
        #expect(harness.sink.recorded() == [.swapRefusedDrift(target: "b")])
        #expect(harness.gate.state == .clear)
    }

    @Test func laneHeldByBorrowDoublesSubmitBackoffWithOneAuditRowPerEpisode() async throws {
        let harness = try makeHarness()
        await harness.drive(.fault(.laneHeldByBorrow(nil)))
        #expect(harness.lastDisposition == .string("borrow_hold"))
        #expect(harness.scheduler.envelope.submitBackoff == Backoff(steps: 1, untilEpoch: Self.wall0 + 30))

        // 백오프가 끝난 뒤 같은 fault 가 다시 온다 — 같은 에피소드라 감사 행을 더하지 않는다.
        harness.clocks.awake(31)
        await harness.drive(.fault(.laneHeldByBorrow(nil)))
        #expect(harness.coordinator.submitted.count == 2)
        #expect(harness.scheduler.envelope.submitBackoff == Backoff(steps: 2, untilEpoch: Self.wall0 + 31 + 60))
        #expect(harness.events("scheduler_outcome").count == 1)
        #expect(harness.events("unexpected_outcome").isEmpty)
        #expect(harness.sink.recorded().isEmpty)
    }

    @Test func submitBackoffIsCappedAtTenMinutes() {
        var envelope = TimingEnvelope.empty
        for _ in 0..<10 { envelope.bumpSubmitBackoff(now: 0) }
        #expect(envelope.submitBackoff?.untilEpoch == 600)
    }

    static let unreachableFaults: [MutationFault] = [
        .refreshFailed(slug: "b", cause: .other("fixture")),
    ]

    @Test(arguments: unreachableFaults)
    func unreachableFaultHoldsWithSubmitBackoff(_ fault: MutationFault) async throws {
        let harness = try makeHarness()
        await harness.drive(.fault(fault))

        #expect(harness.lastDisposition == .string("unexpected"))
        #expect(harness.audit.last(event: "unexpected_outcome")?.fields["outcome"] == .string(fault.errorCode))
        #expect(harness.scheduler.envelope.submitBackoff?.steps == 1)
        #expect(harness.scheduler.envelope.targetBackoff.isEmpty)
        #expect(harness.gate.state == .clear)
    }

    static let refusingFaults: [MutationFault] = [
        .keychainLocked,
        .configCorrupt,
        .laneLockUnavailable(.openFailed(errno: 5)),
        .store(.writeFailed(errno: 5)),
    ]

    @Test(arguments: refusingFaults)
    func refusingFaultHoldsWithSubmitBackoff(_ fault: MutationFault) async throws {
        let harness = try makeHarness()
        await harness.drive(.fault(fault))

        #expect(harness.lastDisposition == .string("refused"))
        #expect(harness.scheduler.envelope.submitBackoff?.steps == 1)
        #expect(harness.events("unexpected_outcome").isEmpty)
        #expect(harness.sink.recorded().isEmpty)
    }

    @Test func longForeignLockHoldBannersOncePerEpisode() async throws {
        let harness = try makeHarness()
        let old = LaneLockContention(holderPid: 4242, heldSince: Date(timeIntervalSince1970: 1_600_000_000),
                                     waitedFor: .seconds(5))
        await harness.drive(.fault(.lockHeldByOtherProcess(old)))
        #expect(harness.lastDisposition == .string("lock_contended"))
        #expect(harness.sink.recorded() == [.laneLockHeldLong])
        #expect(harness.scheduler.envelope.submitBackoff?.steps == 1)

        harness.clocks.awake(31)
        await harness.drive(.fault(.lockHeldByOtherProcess(old)))
        #expect(harness.sink.recorded() == [.laneLockHeldLong])
        #expect(harness.events("scheduler_outcome").count == 1)
        #expect(harness.gate.state == .clear)
    }

    @Test func shortOrUnknownForeignLockHoldDoesNotBanner() async throws {
        let harness = try makeHarness()
        let recent = LaneLockContention(holderPid: 4242, heldSince: Date(timeIntervalSince1970: 1_700_000_000 - 10),
                                        waitedFor: .seconds(5))
        await harness.drive(.fault(.lockHeldByOtherProcess(recent)))
        #expect(harness.sink.recorded().isEmpty)

        let other = try makeHarness()
        await other.drive(.fault(.lockHeldByOtherProcess(nil)))
        #expect(other.sink.recorded().isEmpty)
        #expect(other.lastDisposition == .string("lock_contended"))
    }

    // MARK: - 병합

    /// 병합된 결과는 정상 결과로 다루고, 결과를 처리하는 자리에서 다시 제출하지 않는다.
    @Test func coalescedOutcomeIsNotRetried() async throws {
        let harness = try makeHarness()
        await harness.drive(.droppedPreconditionMismatch(
            expected: .expect(slug: "a", generation: 3),
            observed: LaneObservation(lane: .cc, boundSlug: "a", boundAccountUuid: "u-a", laneGeneration: 4)))
        harness.scheduler.drain()
        #expect(harness.coordinator.submitted.count == 1)
        #expect(harness.events("scheduler_submitted").count == 1)
    }

    // MARK: - 사후 재확인

    @Test func postSwapViolationAuditsAndBannersWithoutReverting() async throws {
        let harness = try makeHarness()
        harness.facts.script([
            SafetyFacts(laneRoot: .idle, candidates: ["b": .idle]),
            SafetyFacts(laneRoot: .live, candidates: ["b": .idle]),
        ])
        await harness.drive(.applied(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u-b", generationAfter: 4)))

        let violation = try #require(harness.audit.last(event: "scheduler_post_swap_violation"))
        #expect(violation.fields["target"] == .string("b"))
        #expect(harness.sink.recorded().contains(.postSwapViolation(target: "b")))
        #expect(harness.lastDisposition == .string("swapped"))
        #expect(harness.scheduler.envelope.lastSchedulerSwap?.to == "b")
        // 되돌리지 않는다 — 두 번째 제출이 없다.
        #expect(harness.coordinator.submitted.count == 1)
    }

    @Test func undecidableTargetOnRecheckIsAViolation() async throws {
        let harness = try makeHarness()
        harness.facts.script([
            SafetyFacts(laneRoot: .idle, candidates: ["b": .idle]),
            SafetyFacts(laneRoot: .idle, candidates: [:]),
        ])
        await harness.drive(.applied(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u-b", generationAfter: 4)))
        #expect(harness.audit.last(event: "scheduler_post_swap_violation") != nil)
    }

    // MARK: - parked

    @Test func slowOutcomeIsMarkedParked() async throws {
        let harness = try makeHarness()
        await harness.drive(.droppedPreconditionMismatch(
            expected: .expect(slug: "a", generation: 3),
            observed: LaneObservation(lane: .cc, boundSlug: "a", boundAccountUuid: "u-a", laneGeneration: 4)),
                            before: { harness.clocks.awake(3600) })
        #expect(harness.audit.last(event: "scheduler_outcome")?.fields["parked"] == .bool(true))
    }

    @Test func promptOutcomeIsNotParked() async throws {
        let harness = try makeHarness()
        await harness.drive(.droppedPreconditionMismatch(
            expected: .expect(slug: "a", generation: 3),
            observed: LaneObservation(lane: .cc, boundSlug: "a", boundAccountUuid: "u-a", laneGeneration: 4)),
                            before: { harness.clocks.awake(1) })
        #expect(harness.audit.last(event: "scheduler_outcome")?.fields["parked"] == .bool(false))
    }

    // MARK: - 틱

    @Test func ticksDoNotOverlap() async throws {
        let harness = try makeHarness()
        harness.facts.setPeak(0.5)
        harness.facts.slowGather(0.01)
        let scheduler = harness.scheduler
        await OffPool.runNonThrowing {
            DispatchQueue.concurrentPerform(iterations: 8) { _ in scheduler.runTick() }
        }
        #expect(harness.facts.gatherCount == 8)
        #expect(harness.facts.maxConcurrentGathers == 1)
    }

    @Test func idleTickWritesNothingAndReadsNoSafetyFacts() throws {
        let harness = try makeHarness()
        harness.facts.setPeak(0.5)
        // 첫 틱은 바인딩을 처음 보고 봉투에 적는다.
        harness.scheduler.runTick()
        let writes = harness.writes.total
        let holds = harness.events("scheduler_hold").count

        for _ in 0..<20 {
            harness.clocks.awake(30)
            harness.scheduler.runTick()
        }
        #expect(harness.writes.total == writes)
        #expect(harness.facts.safetyCount == 0)
        #expect(harness.facts.gatherCount == 21)
        #expect(harness.events("scheduler_hold").count == holds)
        #expect(harness.coordinator.submitted.isEmpty)
    }

    /// 레인 루트 계정이 파킹돼 그 행이 꽉 차 있어도, 레인에 묶인 계정에 여유가 있으면 제출하지 않는다.
    @Test func fullParkedLaneRootRowSubmitsNothing() throws {
        let harness = try makeHarness()
        harness.facts.setPeak(0.3)
        harness.facts.parkAtLaneRoot(peak: 1.0)
        harness.scheduler.runTick()
        #expect(harness.coordinator.submitted.isEmpty)
        #expect(harness.facts.safetyCount == 0)
    }

    // MARK: - 자동 스왑 스위치

    /// 제출을 조용히 끝내는 결과.
    private static let quietOutcome = MutationOutcome.droppedPreconditionMismatch(
        expected: .expect(slug: "a", generation: 3),
        observed: LaneObservation(lane: .cc, boundSlug: "a", boundAccountUuid: "u-a", laneGeneration: 3))

    /// 꺼짐 N 틱: 보류 행은 에피소드 하나로 한 번, 사실 수집·제출·알림 없음, 하트비트는 N 번 끝난다.
    @Test func disabledSwitchHoldsEveryTickWithOneAuditRow() throws {
        let harness = try makeHarness()
        try harness.setAutoSwap(#"{"autoSwap":{"enabled":false}}"#)
        let ticks = 6
        for _ in 0..<ticks {
            harness.scheduler.runTick()
            harness.clocks.awake(30)
        }
        let holds = harness.events("scheduler_hold")
        #expect(holds.count == 1)
        #expect(holds.first?.fields["reason"] == .string("auto_swap_disabled"))
        #expect(harness.coordinator.submitted.isEmpty)
        #expect(harness.facts.gatherCount == 0)
        #expect(harness.facts.safetyCount == 0)
        #expect(harness.heartbeat.completedTicks == Int64(ticks))
        #expect(harness.sink.count { _ in true } == 0)
        #expect(harness.writes.total == 0)
    }

    /// 형태가 틀린 설정도 꺼짐이다. 다시 켜면 다음 틱이 사실을 모아 제출한다.
    @Test func malformedSwitchHoldsAndReenablingResumes() async throws {
        let harness = try makeHarness()
        try harness.setAutoSwap(#"{"autoSwap":{"enabled":1}}"#)
        harness.scheduler.runTick()
        #expect(harness.audit.last(event: "scheduler_hold")?.fields["reason"] == .string("auto_swap_disabled"))
        #expect(harness.coordinator.submitted.isEmpty)

        try harness.setAutoSwap(Self.autoSwapOn)
        harness.scheduler.runTick()
        #expect(harness.coordinator.submitted.count == 1)
        harness.coordinator.fulfillLast(Self.quietOutcome)
        await harness.scheduler.waitForOutcome()
    }

    /// 설정 파일이 없거나, 스위치가 없거나, 스위치만 `true` 이고 동의가 없으면 자동 스왑은 꺼짐이다 — 보류하고
    /// 제출하지 않는다.
    @Test(arguments: [
        nil,
        #"{"lanes":{}}"#,
        #"{"autoSwap":{}}"#,
        #"{"autoSwap":{"enabled":true}}"#,
        #"{"autoSwap":{"enabled":true},"consent":{"auto-swap":{"version":0,"acceptedAt":"2026-01-01T00:00:00Z"}}}"#,
        #"{"consent":{"auto-swap":{"version":1,"acceptedAt":"2026-01-01T00:00:00Z"}}}"#,
    ] as [String?])
    func switchWithoutConsentHolds(config: String?) throws {
        let harness = try makeHarness(autoSwapConfig: config)
        harness.scheduler.runTick()
        harness.clocks.awake(30)
        harness.scheduler.runTick()
        let holds = harness.events("scheduler_hold")
        #expect(holds.count == 1)
        #expect(holds.first?.fields["reason"] == .string("auto_swap_disabled"))
        #expect(harness.coordinator.submitted.isEmpty)
        #expect(harness.facts.gatherCount == 0)
    }

    /// 스위치와 동의가 함께 있으면 기존 제출 경로를 탄다. 동의를 나중에 기록해도 다음 틱이 제출한다.
    @Test func switchWithConsentSubmits() async throws {
        let harness = try makeHarness(autoSwapConfig: #"{"autoSwap":{"enabled":true}}"#)
        harness.scheduler.runTick()
        #expect(harness.coordinator.submitted.isEmpty)
        try FeatureConsent(file: harness.configFile).record(.autoSwap, at: Date(timeIntervalSince1970: 1_700_000_000))
        harness.scheduler.runTick()
        let request = try #require(harness.coordinator.submitted.first)
        #expect(request.intent == .rebind(lane: .cc, targetSlug: "b"))
        harness.coordinator.fulfillLast(Self.quietOutcome)
        await harness.scheduler.waitForOutcome()
    }

    /// 래치는 스위치보다 앞선다.
    @Test func latchHoldPrecedesTheSwitch() async throws {
        let harness = try makeHarness()
        await harness.drive(.fault(.rollbackFailedStateUnknown(RollbackFailure(lane: .cc, stage: "restore",
                                                                               cause: .other("injected")))))
        guard case .engaged = harness.gate.state else { Issue.record("래치되어야 한다"); return }
        try harness.setAutoSwap(#"{"autoSwap":{"enabled":false}}"#)
        harness.scheduler.runTick()
        harness.scheduler.runTick()
        #expect(harness.audit.last(event: "scheduler_hold")?.fields["reason"] == .string("latched"))
        #expect(!harness.events("scheduler_hold").contains { $0.fields["reason"] == .string("auto_swap_disabled") })
    }

    /// 진행 중 제출은 스위치보다 앞선다.
    @Test func inFlightHoldPrecedesTheSwitch() async throws {
        let harness = try makeHarness()
        harness.scheduler.runTick()
        #expect(harness.coordinator.submitted.count == 1)
        try harness.setAutoSwap(#"{"autoSwap":{"enabled":false}}"#)
        harness.scheduler.runTick()
        #expect(harness.audit.last(event: "scheduler_hold")?.fields["reason"] == .string("in_flight"))
        harness.coordinator.fulfillLast(Self.quietOutcome)
        await harness.scheduler.waitForOutcome()
        harness.scheduler.runTick()
        #expect(harness.audit.last(event: "scheduler_hold")?.fields["reason"] == .string("auto_swap_disabled"))
        #expect(harness.coordinator.submitted.count == 1)
    }

    /// 봉투 쓰기 실패의 알림은 정책 판단이 아니라 저장소 신호라서 꺼짐 동안에도 남는다.
    @Test func storeUnwritableSurvivesTheDisabledSwitch() throws {
        let harness = try makeHarness(envelopeOnDisk: false)
        try harness.setAutoSwap(#"{"autoSwap":{"enabled":false}}"#)
        harness.writes.fail(true)
        harness.scheduler.runTick()
        #expect(harness.facts.gatherCount == 0)
        #expect(harness.writes.total == 1)
        #expect(harness.sink.count { if case .storeUnwritable = $0 { return true }; return false } == 1)
        #expect(harness.events("scheduler_hold").contains { $0.fields["reason"] == .string("envelope_unwritable") })

        // 쓰기가 비어 있는 동안 꺼짐에도 틱마다 다시 쓴다.
        harness.scheduler.runTick()
        #expect(harness.writes.total == 2)
        harness.writes.fail(false)
        harness.scheduler.runTick()
        #expect(harness.writes.total == 3)
        harness.scheduler.runTick()
        #expect(harness.writes.total == 3)
        #expect(harness.coordinator.submitted.isEmpty)
    }

    /// R7 의 측정. 가짜 위에서 유휴 틱 1000번의 p99 를 잰다.
    @Test func healthyTickP99IsWellUnderOneSecond() throws {
        let harness = try makeHarness()
        harness.facts.setPeak(0.5)
        let clock = ContinuousClock()
        var durations: [Duration] = []
        durations.reserveCapacity(1000)
        for _ in 0..<1000 {
            let start = clock.now
            harness.scheduler.runTick()
            durations.append(clock.now - start)
        }
        durations.sort()
        let p99 = durations[989]
        print("InteractiveSchedulerTests R7 p99=\(p99) max=\(durations[999])")
        #expect(p99 < .seconds(1))
    }
}
