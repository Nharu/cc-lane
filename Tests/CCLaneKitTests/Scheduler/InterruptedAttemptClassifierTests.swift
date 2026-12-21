import Testing
import Foundation
@testable import CCLaneKit

/// 시작할 때 남은 `attempting` 의 분류. 고정 볼트는 재바인딩 픽스처이고, 백업은 실제 재바인딩이
/// 남기거나 `RebindBackup` 을 직접 써서 만든다.
@Suite struct InterruptedAttemptClassifierTests {
    private let trash = FixtureTrash()
    private static let legacyName = "ccSwap" + "Generation"

    /// 픽스처의 레인 `cc` 는 `a` 에 generation 3 으로 묶여 있다. 이 행은 `a` → `b` 시도다.
    private static let row = AttemptingRow(target: "b", fromSlug: "a", laneGeneration: 3, atEpoch: 1_699_999_000)

    private func rebind(_ fixture: RebindFixture, mechanism: any MutationMechanism) async throws -> MutationOutcome {
        let coordinator = try fixture.coordinator(mechanism)
        let handle = coordinator.submit(MutationRequest(intent: .rebind(lane: .cc, targetSlug: "b"),
                                                        precondition: .none, actor: .scheduler,
                                                        coalescingKey: .rebind(.cc)))
        return await handle.outcome
    }

    private func writeBackup(_ fixture: RebindFixture, generationBefore: Int64 = 3, generationAfter: Int64 = 4,
                             restored: Int64? = nil, phase: RebindBackup.Phase? = nil) throws {
        let backup = RebindBackup(lane: .cc, previousSlug: RebindFixture.slug("a"), targetSlug: RebindFixture.slug("b"),
                                  generationBefore: generationBefore, generationAfter: generationAfter,
                                  snapshot: AccountSnapshot.capture(from: try fixture.document()),
                                  restoredGeneration: restored, phase: phase)
        let url = RebindBackup.file(in: fixture.env.vault, lane: .cc)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try backup.encoded().write(to: url)
    }

    // MARK: - 네 경우

    @Test func noBackupIsUnwritten() throws {
        let fixture = try RebindFixture(trash: trash)
        #expect(!fixture.backupExists)
        #expect(InterruptedAttemptClassifier(env: fixture.env).classify(Self.row) == .unwritten)
    }

    @Test func backupOfAnotherAttemptIsUnwritten() throws {
        let fixture = try RebindFixture(trash: trash)
        try writeBackup(fixture, generationBefore: 2, generationAfter: 3)
        #expect(InterruptedAttemptClassifier(env: fixture.env).classify(Self.row) == .unwritten)
    }

    @Test func completedRebindIsLanded() async throws {
        let fixture = try RebindFixture(trash: trash)
        let outcome = try await rebind(fixture, mechanism: fixture.mechanism())
        guard case .applied = outcome else {
            Issue.record("재바인딩이 착지해야 한다: \(outcome)")
            return
        }
        #expect(fixture.backupExists)
        #expect(InterruptedAttemptClassifier(env: fixture.env).classify(Self.row) == .landed(generationAfter: 4))
    }

    @Test func autoRolledBackRebindIsRolledBack() async throws {
        let fixture = try RebindFixture(trash: trash)
        let outcome = try await rebind(fixture, mechanism: VerifyFailingMechanism(fixture.mechanism()))
        guard case .autoRolledBack = outcome else {
            Issue.record("검증 실패는 자동 롤백이어야 한다: \(outcome)")
            return
        }
        #expect(InterruptedAttemptClassifier(env: fixture.env).classify(Self.row) == .rolledBack)
    }

    /// 백업은 썼으나 문서는 아직 이전 세대다 — 주입 뒤·문서 재작성 전에 죽은 모양이다.
    @Test func backupWithoutDocumentRewriteIsUndetermined() throws {
        let fixture = try RebindFixture(trash: trash)
        try writeBackup(fixture)
        #expect(InterruptedAttemptClassifier(env: fixture.env).classify(Self.row)
            == .undetermined("generation_unexplained"))
    }

    @Test func corruptBackupIsUndetermined() throws {
        let fixture = try RebindFixture(trash: trash)
        let url = RebindBackup.file(in: fixture.env.vault, lane: .cc)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: url)
        #expect(InterruptedAttemptClassifier(env: fixture.env).classify(Self.row) == .undetermined("backup_corrupt"))
    }

    /// 문서 세대는 착지했으나 풀 바인딩이 따라오지 않았다.
    @Test func documentLandedWithoutPoolIsUndetermined() throws {
        let fixture = try RebindFixture(trash: trash)
        try writeBackup(fixture)
        try LaneDocumentIO.write(LaneGenerationWriter.write(4, into: try fixture.document()), to: fixture.documentURL)
        #expect(InterruptedAttemptClassifier(env: fixture.env).classify(Self.row) == .undetermined("pool_not_landed"))
    }

    /// 되돌리는 도중에 죽은 모양. 문서와 풀이 아직 착지한 그대로여도 라이브 슬롯은 이미 이전 계정 것일 수
    /// 있으므로 착지로 읽지 않는다.
    @Test func rollbackInProgressIsUndeterminedEvenWhenDocumentAndPoolLanded() async throws {
        let fixture = try RebindFixture(trash: trash)
        let outcome = try await rebind(fixture, mechanism: fixture.mechanism())
        guard case .applied = outcome else {
            Issue.record("재바인딩이 착지해야 한다: \(outcome)")
            return
        }
        try writeBackup(fixture, phase: .restoring)

        let verdict = InterruptedAttemptClassifier(env: fixture.env).classify(Self.row)
        #expect(verdict == .undetermined("rollback_in_progress"))

        var envelope = TimingEnvelope.empty
        envelope.attempting = Self.row
        let before = envelope
        InterruptedAttemptClassifier.apply(verdict, of: Self.row, to: &envelope)
        #expect(envelope == before)
    }

    /// 되돌림이 끝난 기록은 단계 표시와 무관하게 롤백이다.
    @Test(arguments: [RebindBackup.Phase?.none, .applied, .restoring])
    func restoredGenerationWinsOverThePhase(_ phase: RebindBackup.Phase?) throws {
        let fixture = try RebindFixture(trash: trash)
        try writeBackup(fixture, restored: 5, phase: phase)
        try LaneDocumentIO.write(LaneGenerationWriter.write(5, into: try fixture.document()), to: fixture.documentURL)
        #expect(InterruptedAttemptClassifier(env: fixture.env).classify(Self.row) == .rolledBack)
    }

    // MARK: - 봉투 반영

    @Test func applyCountsLandedAsSwapAndOthersAsCooldown() {
        var landed = TimingEnvelope.empty
        landed.attempting = Self.row
        InterruptedAttemptClassifier.apply(.landed(generationAfter: 4), of: Self.row, to: &landed)
        #expect(landed.attempting == nil)

        var expectedLanded = TimingEnvelope.empty
        expectedLanded.recordSwap(from: "a", to: "b", generation: 4, at: Self.row.atEpoch)
        #expect(landed == expectedLanded)

        for verdict in [InterruptedAttempt.unwritten, .rolledBack] {
            var envelope = TimingEnvelope.empty
            envelope.attempting = Self.row
            InterruptedAttemptClassifier.apply(verdict, of: Self.row, to: &envelope)
            var expected = TimingEnvelope.empty
            expected.startCooldown(at: Self.row.atEpoch)
            expected.bumpTargetBackoff("b", now: Self.row.atEpoch)
            #expect(envelope == expected)
        }

        var undetermined = TimingEnvelope.empty
        undetermined.attempting = Self.row
        InterruptedAttemptClassifier.apply(.undetermined("x"), of: Self.row, to: &undetermined)
        #expect(undetermined.attempting == Self.row)
    }

    // MARK: - 조립

    private func runtime(_ fixture: RebindFixture, clocks: SteppedSchedulerClocks) throws -> InteractiveLaneRuntime {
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
        let daemonDir = fixture.root.appendingPathComponent("daemon", isDirectory: true)
        try fm.createDirectory(at: daemonDir, withIntermediateDirectories: true)
        return try InteractiveLaneRuntime(
            env: env, inventory: inventory, usage: usage, accountHome: home.path,
            legacyGenerationField: Self.legacyName,
            policyConfigFile: fixture.root.appendingPathComponent("cc-swap.config.json"),
            daemonLock: try DaemonLock.acquireHeld(vaultDirectory: daemonDir),
            audit: InMemoryAuditLog(), notices: RecordingNoticeSink(), clocks: clocks,
            keychain: fixture.keychain)
    }

    private func seedEnvelope(_ fixture: RebindFixture) throws {
        var envelope = TimingEnvelope.empty
        envelope.attempting = Self.row
        try SchedulerEnvelopeStore(paths: SchedulerPaths(vaultRoot: fixture.env.vaultRoot)).write(envelope)
    }

    @Test func undeterminedLatchesBeforeFirstTick() throws {
        let fixture = try RebindFixture(trash: trash)
        try writeBackup(fixture)
        try seedEnvelope(fixture)

        let runtime = try runtime(fixture, clocks: SteppedSchedulerClocks())

        #expect(runtime.interruptedAttempt == .undetermined("generation_unexplained"))
        guard case .engaged(let incident, _, let persisted) = runtime.gate.state else {
            Issue.record("첫 틱 전에 래치가 걸려 있어야 한다")
            return
        }
        #expect(incident.kind == .interruptedMutation)
        #expect(incident.evidenceKey == InterruptedAttemptClassifier.evidenceKey(Self.row))
        #expect(persisted)
        #expect(runtime.scheduler.envelope.attempting == Self.row)

        // 래치 중의 틱은 행을 지우지 않는다.
        runtime.scheduler.runTick()
        #expect(runtime.scheduler.envelope.attempting == Self.row)
    }

    @Test func landedAttemptIsRecordedAsSwapAtStartup() async throws {
        let fixture = try RebindFixture(trash: trash)
        _ = try await rebind(fixture, mechanism: fixture.mechanism())
        try seedEnvelope(fixture)

        let runtime = try runtime(fixture, clocks: SteppedSchedulerClocks())

        #expect(runtime.interruptedAttempt == .landed(generationAfter: 4))
        #expect(runtime.gate.state == .clear)
        var expected = TimingEnvelope.empty
        expected.recordSwap(from: "a", to: "b", generation: 4, at: Self.row.atEpoch)
        #expect(runtime.scheduler.envelope == expected)
        let onDisk = SchedulerEnvelopeStore(paths: SchedulerPaths(vaultRoot: fixture.env.vaultRoot)).read()
        #expect(onDisk == .valid(expected))
    }

    @Test func unwrittenAttemptGetsCooldownAtStartup() throws {
        let fixture = try RebindFixture(trash: trash)
        try seedEnvelope(fixture)

        let runtime = try runtime(fixture, clocks: SteppedSchedulerClocks())

        #expect(runtime.interruptedAttempt == .unwritten)
        #expect(runtime.gate.state == .clear)
        #expect(runtime.scheduler.envelope.attempting == nil)
    }
}
