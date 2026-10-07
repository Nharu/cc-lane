import Testing
import Foundation
import Darwin
@testable import CCLaneKit

/// 알림을 순서대로 모은다. 게이트가 잠금 아래에서 게시하므로 막지 않는다.
final class RecordingNoticeSink: InteractiveNoticeSink, @unchecked Sendable {
    private let lock = NSLock()
    private var notices: [InteractiveNotice] = []

    func post(_ notice: InteractiveNotice) { lock.lock(); notices.append(notice); lock.unlock() }

    func recorded() -> [InteractiveNotice] { lock.lock(); defer { lock.unlock() }; return notices }

    func count(where matches: (InteractiveNotice) -> Bool) -> Int { recorded().filter(matches).count }
}

/// 손으로 한 단계씩 돌리는 직렬 io 실행기. 큐에 넣은 일은 `runNext` 가 하나씩, 넣은 순서대로 돌린다.
/// release 의 두 단계 사이에서는 `interleave` 훅을 부른다.
final class ManualLatchIO: LatchIOExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [@Sendable () -> Void] = []
    private var hook: (() -> Void)?

    func enqueue(_ work: @escaping @Sendable () -> Void) { lock.lock(); queue.append(work); lock.unlock() }

    var pendingCount: Int { lock.lock(); defer { lock.unlock() }; return queue.count }

    @discardableResult
    func runNext() -> Bool {
        lock.lock()
        guard !queue.isEmpty else { lock.unlock(); return false }
        let work = queue.removeFirst()
        lock.unlock()
        work()
        return true
    }

    func drain() { while runNext() {} }

    /// 큐에 남은 일을 버린다. 프로세스가 죽은 것을 흉내 낸다.
    func discardAll() { lock.lock(); queue = []; lock.unlock() }

    func setInterleave(_ body: (() -> Void)?) { lock.lock(); hook = body; lock.unlock() }

    func betweenReleaseStages() {
        lock.lock(); let body = hook; lock.unlock()
        body?()
    }
}

/// release completion 을 모은다.
final class ReleaseResults: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [(id: UUID, result: LatchRelease)] = []

    func record(_ id: UUID, _ result: LatchRelease) { lock.lock(); results.append((id, result)); lock.unlock() }

    func take() -> [(id: UUID, result: LatchRelease)] {
        lock.lock(); defer { lock.unlock() }
        let taken = results
        results = []
        return taken
    }
}

@Suite struct SafeIdleGateTests {
    private let trash = FixtureTrash()

    private struct Harness {
        let paths: SchedulerPaths
        let store: SafeIdleLatchStore
        let audit: InMemoryAuditLog
        let sink: RecordingNoticeSink
        let notices: NoticeGate
        let io: ManualLatchIO

        func load() -> SafeIdleGate {
            SafeIdleGate.load(store: store, audit: audit, notices: notices,
                              now: { Date(timeIntervalSince1970: 1_700_000_000) }, io: io)
        }
    }

    private final class WriteSwitch: @unchecked Sendable {
        private let lock = NSLock()
        private var failing = false
        var isFailing: Bool {
            get { lock.lock(); defer { lock.unlock() }; return failing }
            set { lock.lock(); failing = newValue; lock.unlock() }
        }
    }

    private struct InjectedWriteFailure: Error {}

    private func makeHarness(writes: WriteSwitch = WriteSwitch()) throws -> Harness {
        let vault = testTemporaryRoot.appendingPathComponent("cc-lane-safe-idle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        trash.track(vault)
        let paths = SchedulerPaths(vaultRoot: vault)
        let store = SafeIdleLatchStore(paths: paths, writeData: { data, url in
            if writes.isFailing { throw InjectedWriteFailure() }
            try data.write(to: url, options: .atomic)
        })
        let sink = RecordingNoticeSink()
        return Harness(paths: paths, store: store, audit: InMemoryAuditLog(), sink: sink,
                       notices: NoticeGate(sink: sink), io: ManualLatchIO())
    }

    private func foreignRecord(_ id: UUID = UUID(), kind: LatchKind = .stuckMutation) -> LatchFileRecord {
        LatchFileRecord(incident: id, kind: kind, evidenceKey: "elsewhere", latchedAt: 1_699_000_000,
                        pid: 7, bootEpoch: nil, detail: LatchDetail())
    }

    private let stateUnknown = MutationFault.rollbackFailedStateUnknown(
        RollbackFailure(lane: .cc, stage: "restore", cause: .other("injected")))

    private func incident(_ gate: SafeIdleGate) -> LatchIncident? {
        if case .engaged(let incident, _, _) = gate.state { return incident }
        return nil
    }

    private func release(_ gate: SafeIdleGate, _ id: UUID, _ harness: Harness) -> LatchRelease? {
        let results = ReleaseResults()
        gate.release(acknowledging: id, by: .menubar) { results.record(id, $0) }
        harness.io.drain()
        return results.take().first?.result
    }

    // MARK: - load

    @Test func loadWithoutFileIsClear() throws {
        let h = try makeHarness()
        let gate = h.load()
        h.io.drain()
        #expect(gate.state == .clear)
        #expect(h.sink.recorded().isEmpty)
        #expect(!h.notices.isLatched)
    }

    @Test func loadValidFileIsEngagedPersistedAndPostsStillLatchedOnce() throws {
        let h = try makeHarness()
        let record = foreignRecord(kind: .interruptedMutation)
        try h.store.write(record)
        let gate = h.load()
        h.io.drain()
        let expected = LatchIncident(id: record.incident, kind: .interruptedMutation, evidenceKey: "elsewhere",
                                     latchedAt: Date(timeIntervalSince1970: record.latchedAt))
        #expect(gate.state == .engaged(expected, ongoingHere: false, persisted: true))
        gate.reconcile()
        gate.reconcile()
        h.io.drain()
        #expect(h.sink.count { $0 == .stillLatched(incident: record.incident, kind: .interruptedMutation) } == 1)
        #expect(h.sink.count { if case .latched = $0 { return true }; return false } == 0)
        #expect(h.audit.last(event: "scheduler_safe_idle_still_latched") != nil)
        #expect(h.notices.isLatched)
    }

    @Test func loadCorruptFileLatchesUnreadableStoreAndRewritesWithoutClear() throws {
        let h = try makeHarness()
        try h.paths.ensureDirectory()
        try Data("garbage".utf8).write(to: h.paths.latchFile)
        let gate = h.load()
        let latched = try #require(incident(gate))
        #expect(latched.kind == .unreadableStore)
        #expect(gate.state == .engaged(latched, ongoingHere: false, persisted: false))
        h.io.drain()
        #expect(gate.state == .engaged(latched, ongoingHere: false, persisted: true))
        guard case .valid(let rewritten) = h.store.read() else {
            Issue.record("손상 파일을 유효한 래치로 다시 쓰지 않았다")
            return
        }
        #expect(rewritten.incident == latched.id)
        #expect(rewritten.kind == .unreadableStore)
    }

    // MARK: - engage

    @Test func engageFromClearCreatesIncidentAndWritesFile() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.engage(.rollbackStateUnknown, evidenceKey: "k1", detail: LatchDetail(faultCode: "x"))
        let latched = try #require(incident(gate))
        #expect(gate.state == .engaged(latched, ongoingHere: false, persisted: false))
        #expect(h.sink.recorded() == [.latched(incident: latched.id, kind: .rollbackStateUnknown)])
        h.io.drain()
        #expect(gate.state == .engaged(latched, ongoingHere: false, persisted: true))
        guard case .valid(let written) = h.store.read() else {
            Issue.record("래치 파일이 없다")
            return
        }
        #expect(written.incident == latched.id)
        #expect(written.detail.faultCode == "x")
    }

    @Test func sameEvidenceKeyIsNoOp() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.engage(.stalledTick, evidenceKey: "k1", detail: LatchDetail())
        let first = try #require(incident(gate))
        gate.engage(.stalledTick, evidenceKey: "k1", detail: LatchDetail())
        h.io.drain()
        #expect(incident(gate)?.id == first.id)
        #expect(h.sink.recorded().count == 1)
        #expect(h.audit.recorded().filter { $0.event == "scheduler_safe_idle_latched" }.count == 1)
    }

    @Test func newEvidenceKeyReplacesIncidentAndAuditsBothIDs() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.engage(.stalledTick, evidenceKey: "k1", detail: LatchDetail())
        let first = try #require(incident(gate))
        gate.engage(.rollbackStateUnknown, evidenceKey: "k2", detail: LatchDetail())
        let second = try #require(incident(gate))
        h.io.drain()
        #expect(second.id != first.id)
        #expect(h.sink.recorded().count == 2)
        let row = try #require(h.audit.last(event: "scheduler_safe_idle_latched"))
        #expect(row.fields["incident"] == .string(second.id.uuidString))
        #expect(row.fields["replaced_incident"] == .string(first.id.uuidString))
        guard case .valid(let written) = h.store.read() else {
            Issue.record("래치 파일이 없다")
            return
        }
        #expect(written.incident == second.id)
    }

    @Test func persistFailureNoticesOncePerIncidentAndRetries() throws {
        let writes = WriteSwitch()
        writes.isFailing = true
        let h = try makeHarness(writes: writes)
        let gate = h.load()
        gate.engage(.rollbackStateUnknown, evidenceKey: "k1", detail: LatchDetail())
        let latched = try #require(incident(gate))
        h.io.drain()
        gate.reconcile()
        h.io.drain()
        #expect(gate.state == .engaged(latched, ongoingHere: false, persisted: false))
        #expect(h.sink.count { $0 == .latchNotPersisted(incident: latched.id) } == 1)
        #expect(h.audit.recorded().filter { $0.event == "scheduler_safe_idle_not_persisted" }.count == 1)
        writes.isFailing = false
        gate.reconcile()
        h.io.drain()
        #expect(gate.state == .engaged(latched, ongoingHere: false, persisted: true))
    }

    // MARK: - 재주장

    @Test func reassertRewritesDeletedFileAndAuditsRestore() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.engage(.rollbackStateUnknown, evidenceKey: "k1", detail: LatchDetail())
        let latched = try #require(incident(gate))
        h.io.drain()
        try FileManager.default.removeItem(at: h.paths.latchFile)
        gate.reconcile()
        h.io.drain()
        guard case .valid(let restored) = h.store.read() else {
            Issue.record("지운 래치 파일을 다시 쓰지 않았다")
            return
        }
        #expect(restored.incident == latched.id)
        #expect(h.audit.last(event: "latch_file_restored")?.fields["incident"] == .string(latched.id.uuidString))
    }

    // MARK: - 채택

    @Test func adoptionInClearTakesTheFileIncident() throws {
        let h = try makeHarness()
        let gate = h.load()
        let foreign = foreignRecord(kind: .sealedOutcome)
        try h.store.write(foreign)
        gate.reconcile()
        h.io.drain()
        let adopted = try #require(incident(gate))
        #expect(adopted.id == foreign.incident)
        #expect(gate.state == .engaged(adopted, ongoingHere: false, persisted: true))
        #expect(h.store.read() == .valid(foreign))
        #expect(h.audit.last(event: "scheduler_safe_idle_adopted") != nil)
    }

    @Test func adoptionWhileEngagedMakesNewIDAndNeverOverwritesForeignInThatPass() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.engage(.rollbackStateUnknown, evidenceKey: "k1", detail: LatchDetail())
        let mine = try #require(incident(gate))
        h.io.drain()
        let foreign = foreignRecord()
        try h.store.write(foreign)
        gate.reconcile()
        h.io.drain()
        let replaced = try #require(incident(gate))
        #expect(replaced.id != mine.id)
        #expect(replaced.id != foreign.incident)
        #expect(h.store.read() == .valid(foreign))
        let row = try #require(h.audit.last(event: "scheduler_safe_idle_adopted"))
        #expect(row.fields["foreign_incident"] == .string(foreign.incident.uuidString))
        #expect(row.fields["replaced_incident"] == .string(mine.id.uuidString))
        // 다음 패스는 남의 사건을 이미 본 사건으로 보고, 현재 사건으로 다시 쓴다.
        gate.reconcile()
        h.io.drain()
        guard case .valid(let rewritten) = h.store.read() else {
            Issue.record("현재 사건을 쓰지 않았다")
            return
        }
        #expect(rewritten.incident == replaced.id)
    }

    // MARK: - release

    @Test func releaseNotLatched() throws {
        let h = try makeHarness()
        let gate = h.load()
        #expect(release(gate, UUID(), h) == .notLatched)
    }

    @Test func releaseStaleIncident() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.engage(.rollbackStateUnknown, evidenceKey: "k1", detail: LatchDetail())
        let current = try #require(incident(gate))
        h.io.drain()
        #expect(release(gate, UUID(), h) == .staleIncident(current: current.id))
        #expect(incident(gate)?.id == current.id)
    }

    @Test func releaseRefusedWhileEvidencePersists() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.engage(.sealedOutcome, evidenceKey: "sealed_outcome", detail: LatchDetail())
        let current = try #require(incident(gate))
        h.io.drain()
        #expect(release(gate, current.id, h) == .refusedEvidencePersists(.sealedOutcome))
    }

    @Test func releaseClearsAndRemovesFile() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.engage(.rollbackStateUnknown, evidenceKey: "k1", detail: LatchDetail())
        let current = try #require(incident(gate))
        h.io.drain()
        #expect(release(gate, current.id, h) == .released)
        #expect(gate.state == .clear)
        #expect(h.store.read() == .absent)
        #expect(!h.notices.isLatched)
        let row = try #require(h.audit.last(event: "scheduler_safe_idle_released"))
        #expect(row.actor == .menubar)
        #expect(row.fields["cleared"] == .bool(true))
    }

    @Test func releaseWithForeignFileIsStaleAndKeepsFile() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.engage(.rollbackStateUnknown, evidenceKey: "k1", detail: LatchDetail())
        let current = try #require(incident(gate))
        h.io.drain()
        let foreign = foreignRecord()
        try h.store.write(foreign)
        #expect(release(gate, current.id, h) == .staleIncident(current: foreign.incident))
        #expect(h.store.read() == .valid(foreign))
        #expect(incident(gate) != nil)
    }

    @Test func releaseWithUnreadableFile() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.engage(.rollbackStateUnknown, evidenceKey: "k1", detail: LatchDetail())
        let current = try #require(incident(gate))
        h.io.drain()
        try Data("{".utf8).write(to: h.paths.latchFile)
        #expect(release(gate, current.id, h) == .unreadableLatch)
        #expect(incident(gate)?.id == current.id)
    }

    @Test func releaseUnlinkFailureIsWriteFailed() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.engage(.rollbackStateUnknown, evidenceKey: "k1", detail: LatchDetail())
        let current = try #require(incident(gate))
        h.io.drain()
        // 디렉터리를 읽기·탐색만 되게 두면 파일은 읽히고 unlink 는 EACCES 로 실패한다.
        #expect(chmod(h.paths.directory.path, 0o500) == 0)
        defer { _ = chmod(h.paths.directory.path, 0o700) }
        #expect(release(gate, current.id, h) == .writeFailed)
        #expect(incident(gate)?.id == current.id)
    }

    @Test func releaseCompletionRunsOnTheIOExecutor() throws {
        let h = try makeHarness()
        let gate = h.load()
        let results = ReleaseResults()
        gate.release(acknowledging: UUID(), by: .cli) { results.record(UUID(), $0) }
        #expect(results.take().isEmpty)
        h.io.drain()
        #expect(results.take().map(\.result) == [.notLatched])
    }

    @Test func engageBetweenReleaseStagesKeepsNewIncident() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.engage(.rollbackStateUnknown, evidenceKey: "k1", detail: LatchDetail())
        let first = try #require(incident(gate))
        h.io.drain()
        h.io.setInterleave { gate.engage(.interruptedMutation, evidenceKey: "k2", detail: LatchDetail()) }
        let result = release(gate, first.id, h)
        h.io.setInterleave(nil)
        #expect(result == .released)
        let second = try #require(incident(gate))
        #expect(second.id != first.id)
        h.io.drain()
        guard case .valid(let written) = h.store.read() else {
            Issue.record("새 사건을 다시 쓰지 않았다")
            return
        }
        #expect(written.incident == second.id)
        #expect(h.audit.last(event: "scheduler_safe_idle_released")?.fields["cleared"] == .bool(false))
    }

    // MARK: - ongoingHere

    @Test func ongoingHereFollowsKind() throws {
        for kind in [LatchKind.sealedOutcome, .stuckMutation, .stalledTick] {
            let h = try makeHarness()
            let gate = h.load()
            gate.engage(kind, evidenceKey: "k", detail: LatchDetail())
            if case .engaged(_, let ongoing, _) = gate.state { #expect(ongoing, "\(kind)") }
            gate.evidenceEnded(evidenceKey: "k")
            if case .engaged(_, let ongoing, _) = gate.state { #expect(ongoing == (kind == .sealedOutcome), "\(kind)") }
            h.io.drain()
        }
        for kind in [LatchKind.rollbackStateUnknown, .interruptedMutation, .unreadableStore] {
            let h = try makeHarness()
            let gate = h.load()
            gate.engage(kind, evidenceKey: "k", detail: LatchDetail())
            if case .engaged(_, let ongoing, _) = gate.state { #expect(!ongoing, "\(kind)") }
            h.io.drain()
        }
    }

    // MARK: - 결과 분류

    @Test func latchKindForUnparameterisedOutcomes() {
        #expect(SafeIdleGate.latchKind(for: .fault(.lockHeldByStuckHolder)) == .sealedOutcome)
        #expect(SafeIdleGate.latchKind(for: .fault(stateUnknown)) == .rollbackStateUnknown)
        #expect(SafeIdleGate.latchKind(for: .fault(.lockHeldByOtherProcess(nil))) == nil)
        #expect(SafeIdleGate.latchKind(for: .fault(.keychainLocked)) == nil)
        #expect(SafeIdleGate.latchKind(for: .fault(.configCorrupt)) == nil)
        #expect(SafeIdleGate.latchKind(for: .refreshed(slug: "alpha")) == nil)
    }

    @Test func reportLatchesWithReporter() throws {
        let h = try makeHarness()
        let gate = h.load()
        gate.report(.fault(stateUnknown), from: .menubar)
        h.io.drain()
        #expect(incident(gate)?.kind == .rollbackStateUnknown)
        #expect(h.audit.last(event: "scheduler_safe_idle_latched")?.fields["reported_by"] == .string("menubar"))
        gate.report(.fault(.lockHeldByOtherProcess(nil)), from: .cli)
        #expect(h.sink.recorded().count == 1)
    }

    // MARK: - R4

    /// W3 로 U1 을 걸고 틱을 회복시킨 뒤 롤백 상태 불명을 engage 한다. 새 id U2 가 생기고, U1 의
    /// 해제는 staleIncident(U2) 이며 래치가 유지된다.
    @Test func newEvidenceKeyWhileLatchedMakesReleaseOfOldIDStale() throws {
        let h = try makeHarness()
        let gate = h.load()
        let heartbeat = TickHeartbeat()
        let clocks = SteppedSchedulerClocks()
        let watchdog = InteractiveWatchdog(clock: MutationClock(),
                                           thresholds: WatchdogThresholds(mutation: .seconds(100), tick: .seconds(120),
                                                                          start: .seconds(10)),
                                           gate: gate, heartbeat: heartbeat, notices: h.notices,
                                           audit: h.audit, clocks: clocks)
        let seq = heartbeat.begin(at: clocks.suspending())
        clocks.advance(wall: 121, suspending: 121, continuous: 121)
        watchdog.check()
        h.io.drain()
        let u1 = try #require(incident(gate))
        #expect(u1.kind == .stalledTick)
        heartbeat.end(seq)
        watchdog.check()
        h.io.drain()
        gate.complete(PendingID(), .fault(stateUnknown))
        h.io.drain()
        let u2 = try #require(incident(gate))
        #expect(u2.id != u1.id)
        #expect(u2.kind == .rollbackStateUnknown)
        #expect(release(gate, u1.id, h) == .staleIncident(current: u2.id))
        #expect(gate.state == .engaged(u2, ongoingHere: false, persisted: true))
    }

    // MARK: - R3

    /// 사건 열을 무작위로 섞어 수천 번 돌린다. 각 단계 뒤, 게이트가 Clear 인데 인정되지 않은 사건이
    /// 남아 있는 상태가 없음을 단언한다.
    ///
    /// 「남아 있다」는 이 프로세스나 외부가 만든 id 가 아직 인정(released)되지 않았다는 뜻이다. release(X)
    /// 의 인정은 X 와, X 보다 먼저 생겨 X 가 대체한 사건을 함께 덮는다. Clear 에서 남아도 되는 것은
    /// 디스크에 그대로 있어 다음 패스가 채택할 외부 사건뿐이다. 외부가 쓴 사건을 게이트가 보기 전에
    /// 외부가 지우면 그 사건은 남지 않는다.
    ///
    /// 문서화된 두 예외는 재시작에서만 생긴다. 재시작 순간 메모리 사건이 `persisted == false` 이거나,
    /// 메모리 사건의 파일이 재주장 전에 지워졌다(외부 덮어쓰기는 지운 뒤 쓴 것으로 센다). 그때는
    /// 디스크에 남은 것만 남은 사건으로 다시 센다.
    @Test func noClearWhileUnacknowledgedIncidentRemains() throws {
        let generator = SplitMix64(seed: 0x5AFE_1D1E)
        var exceptionRestarts = 0
        var clears = 0
        for _ in 0..<2000 {
            let outcome = try runRandomSequence(steps: 40, generator: generator)
            if let violation = outcome.violation {
                Issue.record("위반: \(violation)")
                return
            }
            exceptionRestarts += outcome.exceptionRestarts
            clears += outcome.releasedClears
        }
        // 무작위 열이 두 예외와 실제 Clear 를 실제로 지나갔는지 확인한다. 지나가지 않았다면 증명이 아니다.
        #expect(exceptionRestarts > 0)
        #expect(clears > 0)
    }

    private struct SequenceOutcome {
        var violation: String?
        var exceptionRestarts = 0
        var releasedClears = 0
    }

    private final class Model: @unchecked Sendable {
        /// 생긴 순서대로의 인정되지 않은 id.
        var order: [UUID] = []
        /// 게이트가 한 번도 알리지 않은 외부 사건.
        var unseenForeign: Set<UUID> = []

        func introduce(_ id: UUID) { if !order.contains(id) { order.append(id) } }

        func acknowledge(_ id: UUID) {
            guard let index = order.firstIndex(of: id) else { return }
            order.removeFirst(index + 1)
        }

        func forget(_ id: UUID) { order.removeAll { $0 == id } }
    }

    private func runRandomSequence(steps: Int, generator: SplitMix64) throws -> SequenceOutcome {
        let writes = WriteSwitch()
        let h = try makeHarness(writes: writes)
        let model = Model()
        let results = ReleaseResults()
        var outcome = SequenceOutcome()
        var gate = h.load()
        var seenNotices = 0
        var keyCounter = 0
        var recentIDs: [UUID] = []

        func diskID() -> UUID? {
            if case .valid(let record) = h.store.read() { return record.incident }
            return nil
        }
        func absorbNotices() {
            let all = h.sink.recorded()
            for notice in all.dropFirst(seenNotices) {
                switch notice {
                case .latched(let id, _), .stillLatched(let id, _):
                    model.introduce(id)
                    model.unseenForeign.remove(id)
                    recentIDs.append(id)
                default:
                    break
                }
            }
            seenNotices = all.count
        }
        func externalWrite() {
            if let old = diskID(), model.unseenForeign.contains(old) {
                model.unseenForeign.remove(old)
                model.forget(old)
            }
            let record = foreignRecord(kind: [.stuckMutation, .sealedOutcome, .interruptedMutation][Int(generator.next() % 3)])
            try? h.paths.ensureDirectory()
            try? SafeIdleLatchStore.encode(record).write(to: h.paths.latchFile, options: .atomic)
            model.introduce(record.incident)
            model.unseenForeign.insert(record.incident)
            recentIDs.append(record.incident)
        }
        func externalUnlink() {
            if let old = diskID(), model.unseenForeign.contains(old) {
                model.unseenForeign.remove(old)
                model.forget(old)
            }
            try? FileManager.default.removeItem(at: h.paths.latchFile)
        }
        func lockOnlyEvent(_ choice: UInt64, _ current: SafeIdleGate) {
            switch choice % 3 {
            case 0:
                keyCounter += 1
                let kinds: [LatchKind] = [.stuckMutation, .stalledTick, .rollbackStateUnknown, .interruptedMutation, .sealedOutcome]
                current.engage(kinds[Int(generator.next() % 5)], evidenceKey: "k\(keyCounter)", detail: LatchDetail())
            case 1:
                if keyCounter > 0 { current.engage(.stalledTick, evidenceKey: "k\(keyCounter)", detail: LatchDetail()) }
            default:
                if keyCounter > 0 { current.evidenceEnded(evidenceKey: "k\(Int(generator.next() % UInt64(keyCounter)) + 1)") }
            }
        }

        for step in 0..<steps {
            let choice = generator.next() % 100
            switch choice {
            case 0..<18:
                lockOnlyEvent(generator.next(), gate)
            case 18..<26:
                if keyCounter > 0 {
                    gate.evidenceEnded(evidenceKey: "k\(Int(generator.next() % UInt64(keyCounter)) + 1)")
                }
            case 26..<36:
                gate.reconcile()
            case 36..<48:
                let target: UUID
                if let current = incident(gate), generator.next() % 4 != 0 {
                    target = current.id
                } else {
                    target = recentIDs.isEmpty ? UUID() : recentIDs[Int(generator.next() % UInt64(recentIDs.count))]
                }
                let interleave = generator.next() % 2 == 0
                var hookChoice = generator.next()
                let current = gate
                h.io.setInterleave(interleave ? {
                    switch hookChoice % 4 {
                    case 0: lockOnlyEvent(hookChoice >> 2, current)
                    case 1: externalWrite()
                    case 2: externalUnlink()
                    default: break
                    }
                    hookChoice = 0
                } : nil)
                current.release(acknowledging: target, by: .menubar) { results.record(target, $0) }
            case 48..<74:
                h.io.runNext()
            case 74..<80:
                externalUnlink()
            case 80..<86:
                externalWrite()
            case 86..<92:
                writes.isFailing.toggle()
            default:
                // 재시작: 큐에 남은 일을 버리고 디스크에서 다시 load 한다.
                absorbNotices()
                let disk = diskID()
                var exception = false
                if case .engaged(let current, _, let persisted) = gate.state {
                    if !persisted || disk != current.id { exception = true }
                }
                h.io.discardAll()
                h.io.setInterleave(nil)
                _ = results.take()
                if exception {
                    outcome.exceptionRestarts += 1
                    model.order = disk.map { [$0] } ?? []
                    model.unseenForeign = model.unseenForeign.intersection(Set(model.order))
                }
                h.notices.setLatched(false)
                gate = h.load()
            }
            absorbNotices()
            for (id, result) in results.take() where result == .released {
                model.acknowledge(id)
                if gate.state == .clear { outcome.releasedClears += 1 }
            }
            if gate.state == .clear {
                let disk = diskID()
                let remaining = model.order.filter { $0 != disk || !model.unseenForeign.contains($0) }
                if !remaining.isEmpty {
                    outcome.violation = "단계 \(step): Clear 인데 인정되지 않은 사건 \(remaining) 이 남았다(디스크 \(String(describing: disk)))"
                    return outcome
                }
            }
        }
        h.io.setInterleave(nil)
        return outcome
    }
}

/// 결정적인 의사 난수. 성질 시험이 실패를 같은 씨앗으로 재현할 수 있게 한다. release 훅 안에서도
/// 뽑으므로 참조 타입이다.
final class SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
