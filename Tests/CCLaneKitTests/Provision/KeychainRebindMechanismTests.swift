import Testing
import Foundation
@testable import CCLaneKit

/// 재바인딩 기전을 실제 조정자 아래에서 돌린다. 키체인은 `InMemoryKeychain`, 파일은 임시 디렉터리다.
@Suite struct KeychainRebindMechanismTests {
    private let trash = FixtureTrash()

    private func rebind(_ slug: String) -> MutationRequest {
        MutationRequest(intent: .rebind(lane: .cc, targetSlug: slug), precondition: .none,
                        actor: .cli, coalescingKey: .rebind(.cc))
    }

    private var spawn: BoundChildSpawner { BoundChildSpawner(spawner: NoopChildSpawner(), timeout: .seconds(2)) }

    @Test func rebindMovesCredentialKeysGenerationAndBinding() async throws {
        let fx = try RebindFixture(trash: trash)
        let coordinator = try fx.coordinator(fx.mechanism())

        let outcome = await coordinator.runBlocking(rebind("b"))

        #expect(outcome == .applied(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "uuid-b", generationAfter: 4)))
        // 라이브 슬롯: 대상 계정의 claudeAiOauth, 레인의 mcpOAuth 는 그대로.
        let live = try await fx.credential(fx.liveSlot)
        #expect(RebindFixture.string(live, "claudeAiOauth", "accessToken") == "tok-b")
        #expect(RebindFixture.string(live, "mcpOAuth", "srv", "token") == "lane-mcp")
        #expect(RebindFixture.string(live, "mcpOAuth", "other") == nil)
        // capture-out: 이전 계정의 파킹 슬롯이 라이브의 최신 토큰을 받았다.
        let parkedA = try await fx.credential(fx.parking("a"))
        #expect(RebindFixture.string(parkedA, "claudeAiOauth", "accessToken") == "live-a")
        #expect(RebindFixture.string(try fx.store.load(slug: RebindFixture.slug("a")).present, "userID") == "user-a")
        // 문서: 계정 키는 대상의 것, 레인 키·그 밖의 키는 보존, generation 은 하나 올랐다.
        let document = try fx.document()
        #expect(RebindFixture.string(document, "userID") == "user-b")
        #expect(RebindFixture.string(document, "oauthAccount", "accountUuid") == "uuid-b")
        #expect(document.get("passesUpsellSeenCount") == .present(.null))
        #expect(LaneGenerationWriter.laneGeneration(of: document) == 4)
        #expect(document.contains("projects"))
        if case .present(.number(let startups)) = document.get("numStartups") {
            #expect(startups.int64Value == 5)
        } else {
            Issue.record("레인 키 numStartups 가 사라졌다")
        }
        #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "b", generation: 4))
        // 문서 모드는 CLI 가 정한 값 그대로다.
        let mode = try FileManager.default.attributesOfItem(atPath: fx.documentURL.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test func failureAfterInjectRestoresBackupSnapshot() async throws {
        let fx = try RebindFixture(trash: trash)
        let coordinator = try fx.coordinator(VerifyFailingMechanism(fx.mechanism()))

        let outcome = await coordinator.runBlocking(rebind("b"))

        guard case .autoRolledBack(let report) = outcome else {
            Issue.record("자동 롤백이어야 한다: \(outcome)")
            return
        }
        #expect(report.restoredGeneration == 5)
        #expect(report.reason == .verifyFailed)
        let document = try fx.document()
        #expect(RebindFixture.string(document, "userID") == "user-a")
        #expect(RebindFixture.string(document, "oauthAccount", "accountUuid") == "uuid-a")
        #expect(!document.contains("passesUpsellSeenCount"))
        #expect(LaneGenerationWriter.laneGeneration(of: document) == 5)
        // 라이브 슬롯은 capture-out 된 이전 계정 토큰으로 돌아왔고 mcpOAuth 는 끝까지 레인의 것이다.
        let live = try await fx.credential(fx.liveSlot)
        #expect(RebindFixture.string(live, "claudeAiOauth", "accessToken") == "live-a")
        #expect(RebindFixture.string(live, "mcpOAuth", "srv", "token") == "lane-mcp")
        #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "a", generation: 5))
    }

    @Test func failureBeforeAnyWriteDoesNotUndoThePreviousRebind() async throws {
        let fx = try RebindFixture(trash: trash)
        let coordinator = try fx.coordinator(fx.mechanism())
        #expect(await coordinator.runBlocking(rebind("b"))
                == .applied(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "uuid-b", generationAfter: 4)))

        // 풀에 없는 계정 — 아무것도 쓰기 전에 실패한다.
        let outcome = await coordinator.runBlocking(rebind("zzz"))

        guard case .autoRolledBack(let report) = outcome else {
            Issue.record("자동 롤백이어야 한다: \(outcome)")
            return
        }
        #expect(report.restoredGeneration == 4)
        #expect(RebindFixture.string(try fx.document(), "userID") == "user-b")
        #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "b", generation: 4))
        let live = try await fx.credential(fx.liveSlot)
        #expect(RebindFixture.string(live, "claudeAiOauth", "accessToken") == "tok-b")
    }

    @Test func userRollbackUndoesLastRebindAndIsRepeatable() async throws {
        let fx = try RebindFixture(trash: trash)
        let coordinator = try fx.coordinator(fx.mechanism())
        _ = await coordinator.runBlocking(rebind("b"))

        let undo = MutationRequest(intent: .rollback(lane: .cc), precondition: .none,
                                   actor: .cli, coalescingKey: .rollback(.cc))
        let first = await coordinator.runBlocking(undo)
        guard case .rolledBack(let report) = first else {
            Issue.record("사용자 롤백이어야 한다: \(first)")
            return
        }
        #expect(report.restoredGeneration == 5)
        #expect(RebindFixture.string(try fx.document(), "userID") == "user-a")

        // 같은 롤백을 한 번 더 — 드리프트로 읽지 않고 같은 결과를 돌려준다.
        let again = try await fx.mechanism().rollback(.cc, spawn: spawn)
        #expect(again == RollbackEffect(restoredGeneration: 5))
        #expect(LaneGenerationWriter.laneGeneration(of: try fx.document()) == 5)
    }

    @Test func rollbackRefusesALaneThatDriftedAfterTheRebind() async throws {
        let fx = try RebindFixture(trash: trash)
        let mechanism = fx.mechanism()
        _ = try await mechanism.apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)
        // 다른 도구가 레인을 또 바꿨다.
        try LaneDocumentIO.write(LaneGenerationWriter.write(9, into: try fx.document()), to: fx.documentURL)

        await #expect(throws: MutationFault.rollbackRefusedLaneDrifted(LaneDriftReport(
            lane: .cc, expectedPostAccountUuid: "uuid-b", liveAccountUuid: "uuid-b",
            expectedGenerationAfter: 4, liveLaneGeneration: 9))) {
            _ = try await mechanism.rollback(.cc, spawn: spawn)
        }
        #expect(RebindFixture.string(try fx.document(), "userID") == "user-b")
    }

    @Test func nullCredentialMovesAsNull() async throws {
        let fx = try RebindFixture(trash: trash, parkingB: #"{"claudeAiOauth":null}"#)
        _ = try await fx.mechanism().apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)
        let live = try await fx.credential(fx.liveSlot)
        #expect(live.get("claudeAiOauth") == .present(.null))
        #expect(RebindFixture.string(live, "mcpOAuth", "srv", "token") == "lane-mcp")
    }

    @Test func injectingRemovesAbsentOAuthAndKeepsOtherKeys() throws {
        let live = try RebindFixture.object(#"{"claudeAiOauth":{"t":1},"mcpOAuth":{"m":2}}"#)
        let out = KeychainRebindMechanism.injectingOAuth(from: try RebindFixture.object("{}"), into: live)
        #expect(out.keys == ["mcpOAuth"])
    }

    @Test func rebindRemovesInjectedLaneCacheFilesOnly() async throws {
        let fx = try RebindFixture(trash: trash)
        let laneRoot = try #require(fx.env.laneConfigRoots["cc"])
        try Data("cache".utf8).write(to: laneRoot.appendingPathComponent("stats-cache.json"))
        try Data("keep".utf8).write(to: laneRoot.appendingPathComponent("history.jsonl"))

        _ = try await fx.mechanism(cacheFiles: ["stats-cache.json", "not-there.json"])
            .apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)

        #expect(FileNode.at(laneRoot.appendingPathComponent("stats-cache.json")) == .absent)
        #expect(FileNode.at(laneRoot.appendingPathComponent("history.jsonl")) == .regularFile)
    }

    // MARK: - 레인 문서의 계정과 풀 바인딩의 대조

    @Test func rebindRefusesALaneWhoseAccountIsNotTheBoundSnapshot() async throws {
        let fx = try RebindFixture(trash: trash, documentAccountUuid: "uuid-x", snapshotA: true)
        let coordinator = try fx.coordinator(fx.mechanism())

        let outcome = await coordinator.runBlocking(rebind("b"))

        guard case .autoRolledBack(let report) = outcome else {
            Issue.record("자동 롤백이어야 한다: \(outcome)")
            return
        }
        #expect(report.reason == .applyThrew)
        // 아무것도 쓰지 않았다 — 파킹·스냅샷·문서·바인딩·라이브가 그대로이고 백업도 없다.
        let parkedA = try await fx.credential(fx.parking("a"))
        #expect(RebindFixture.string(parkedA, "claudeAiOauth", "accessToken") == "old-a")
        let snapshotA = try fx.store.load(slug: RebindFixture.slug("a")).present
        #expect(RebindFixture.string(snapshotA, "oauthAccount", "accountUuid") == "uuid-a")
        let document = try fx.document()
        #expect(RebindFixture.string(document, "oauthAccount", "accountUuid") == "uuid-x")
        #expect(LaneGenerationWriter.laneGeneration(of: document) == 3)
        #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "a", generation: 3))
        let live = try await fx.credential(fx.liveSlot)
        #expect(RebindFixture.string(live, "claudeAiOauth", "accessToken") == "live-a")
        #expect(!fx.backupExists)
    }

    @Test func rebindRefusesALaneHoldingAnotherPoolAccountWhenTheBoundAccountHasNoSnapshot() async throws {
        // 레거시 도구가 레인을 `b` 로 바꿔 둔 모양 — 풀은 아직 `a` 를 묶고 있다.
        let fx = try RebindFixture(trash: trash, documentAccountUuid: "uuid-b", snapshotA: false)

        await #expect(throws: RebindMechanismError.laneAccountMismatch(lane: "cc", boundSlug: "a")) {
            _ = try await fx.mechanism().apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)
        }
        let parkedA = try await fx.credential(fx.parking("a"))
        #expect(RebindFixture.string(parkedA, "claudeAiOauth", "accessToken") == "old-a")
        #expect(!fx.store.snapshotExists(slug: RebindFixture.slug("a")))
        #expect(!fx.backupExists)
    }

    @Test func rebindRefusesALoggedInLaneWhenTheBoundAccountHasNoSnapshot() async throws {
        // 풀 밖 계정으로 바뀐 레인 — 바인딩 계정 `a` 에는 대조할 스냅샷이 없다.
        let fx = try RebindFixture(trash: trash, documentAccountUuid: "uuid-x", snapshotA: false)

        await #expect(throws: RebindMechanismError.laneAccountMismatch(lane: "cc", boundSlug: "a")) {
            _ = try await fx.mechanism().apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)
        }
        let parkedA = try await fx.credential(fx.parking("a"))
        #expect(RebindFixture.string(parkedA, "claudeAiOauth", "accessToken") == "old-a")
        #expect(!fx.store.snapshotExists(slug: RebindFixture.slug("a")))
        #expect(!fx.backupExists)
    }

    @Test func rebindProceedsWhenTheLaneAccountMatchesTheBoundSnapshot() async throws {
        let fx = try RebindFixture(trash: trash, snapshotA: true)
        let coordinator = try fx.coordinator(fx.mechanism())

        #expect(await coordinator.runBlocking(rebind("b"))
                == .applied(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "uuid-b", generationAfter: 4)))
    }

    @Test func refusedRebindLeavesNoMarkerThatBlocksTheNextUserRollback() async throws {
        let fx = try RebindFixture(trash: trash)
        let coordinator = try fx.coordinator(fx.mechanism())
        #expect(await coordinator.runBlocking(rebind("b"))
                == .applied(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "uuid-b", generationAfter: 4)))

        try fx.replaceDocumentAccountUuid("uuid-b", with: "uuid-x")
        guard case .autoRolledBack = await coordinator.runBlocking(rebind("a")) else {
            Issue.record("대조 실패는 자동 롤백으로 끝나야 한다")
            return
        }
        try fx.replaceDocumentAccountUuid("uuid-x", with: "uuid-b")

        let undo = MutationRequest(intent: .rollback(lane: .cc), precondition: .none,
                                   actor: .cli, coalescingKey: .rollback(.cc))
        guard case .rolledBack(let report) = await coordinator.runBlocking(undo) else {
            Issue.record("앞선 재바인딩을 되돌려야 한다")
            return
        }
        #expect(report.restoredGeneration == 5)
        #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "a", generation: 5))
        #expect(RebindFixture.string(try fx.document(), "oauthAccount", "accountUuid") == "uuid-a")
    }

    // MARK: - 롤백과 레인이 쓰는 동안 갱신된 토큰

    @Test func userRollbackParksTheTokenRefreshedWhileTheLaneWasInUse() async throws {
        let fx = try RebindFixture(trash: trash)
        let coordinator = try fx.coordinator(fx.mechanism())
        _ = await coordinator.runBlocking(rebind("b"))
        // 레인이 쓰이는 동안 CLI 가 토큰을 갱신했다. mcpOAuth 는 레인의 것 그대로다.
        let refreshed = #"{"claudeAiOauth":{"accessToken":"tok-b-refreshed"},"mcpOAuth":{"srv":{"token":"lane-mcp"}}}"#
        try await fx.keychain.write(Data(refreshed.utf8), to: fx.liveSlot)

        let undo = MutationRequest(intent: .rollback(lane: .cc), precondition: .none,
                                   actor: .cli, coalescingKey: .rollback(.cc))
        guard case .rolledBack = await coordinator.runBlocking(undo) else {
            Issue.record("사용자 롤백이어야 한다")
            return
        }
        // 갱신된 claudeAiOauth 만 대상 계정 파킹으로 갔다 — 파킹의 mcpOAuth 는 그대로, 레인의 것은 번지지 않았다.
        let parkedB = try await fx.credential(fx.parking("b"))
        #expect(RebindFixture.string(parkedB, "claudeAiOauth", "accessToken") == "tok-b-refreshed")
        #expect(RebindFixture.string(parkedB, "mcpOAuth", "other") == "never-moves")
        #expect(RebindFixture.string(parkedB, "mcpOAuth", "srv", "token") == nil)
        let live = try await fx.credential(fx.liveSlot)
        #expect(RebindFixture.string(live, "claudeAiOauth", "accessToken") == "live-a")
        #expect(RebindFixture.string(live, "mcpOAuth", "srv", "token") == "lane-mcp")
    }

    @Test func rollbackRefusesALaneWhoseAccountChangedWithoutAGenerationBump() async throws {
        let fx = try RebindFixture(trash: trash)
        let mechanism = fx.mechanism()
        _ = try await mechanism.apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)
        let refreshed = #"{"claudeAiOauth":{"accessToken":"tok-x"},"mcpOAuth":{"srv":{"token":"lane-mcp"}}}"#
        try await fx.keychain.write(Data(refreshed.utf8), to: fx.liveSlot)
        // 롤백 전에 레인이 다른 계정으로 로그인됐다. generation 은 그대로다.
        try fx.replaceDocumentAccountUuid("uuid-b", with: "uuid-x")

        await #expect(throws: MutationFault.rollbackRefusedLaneDrifted(LaneDriftReport(
            lane: .cc, expectedPostAccountUuid: "uuid-b", liveAccountUuid: "uuid-x",
            expectedGenerationAfter: 4, liveLaneGeneration: 4))) {
            _ = try await mechanism.rollback(.cc, spawn: spawn)
        }
        let parkedB = try await fx.credential(fx.parking("b"))
        #expect(RebindFixture.string(parkedB, "claudeAiOauth", "accessToken") == "tok-b")
        let live = try await fx.credential(fx.liveSlot)
        #expect(RebindFixture.string(live, "claudeAiOauth", "accessToken") == "tok-x")
        let document = try fx.document()
        #expect(RebindFixture.string(document, "userID") == "user-b")
        #expect(LaneGenerationWriter.laneGeneration(of: document) == 4)
    }

    @Test func retriedRollbackDoesNotParkThePreviousAccountTokenUnderTheTarget() async throws {
        let fx = try RebindFixture(trash: trash)
        _ = try await fx.mechanism().apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)
        // 앞선 롤백이 라이브를 이전 계정 토큰으로 덮은 뒤 문서를 쓰기 전에 끊긴 모양.
        try await fx.keychain.write(Data(RebindFixture.liveBlob.utf8), to: fx.liveSlot)

        #expect(try await fx.mechanism().rollback(.cc, spawn: spawn) == RollbackEffect(restoredGeneration: 5))
        let parkedB = try await fx.credential(fx.parking("b"))
        #expect(RebindFixture.string(parkedB, "claudeAiOauth", "accessToken") == "tok-b")
        let live = try await fx.credential(fx.liveSlot)
        #expect(RebindFixture.string(live, "claudeAiOauth", "accessToken") == "live-a")
    }

    @Test func observeReadsBindingAndLaneGeneration() throws {
        let fx = try RebindFixture(trash: trash)
        #expect(try fx.mechanism().observe(.cc)
                == LaneObservation(lane: .cc, boundSlug: "a", boundAccountUuid: "uuid-a", laneGeneration: 3))
    }
}

/// 재결속 백업에 적히는 단계와, 재결속·롤백 도중에 끼어든 사용량 수집이 보는 자격.
@Suite(.offPool) struct KeychainRebindPhaseTests {
    private let trash = FixtureTrash()
    private let spawn = BoundChildSpawner(spawner: NoopChildSpawner(), timeout: .seconds(2))
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func credential(_ access: String) -> Data {
        Data(BorrowFixture.credential(access: access, refresh: "ref-" + access, expiresAt: 1_800_003_600_000).utf8)
    }

    private func backup(_ fx: RebindFixture) -> RebindBackup? {
        guard case .valid(let backup) = RebindBackup.read(in: fx.env.vault, lane: .cc) else { return nil }
        return backup
    }

    private static func setBackupDirectory(_ fx: RebindFixture, mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)],
                                              ofItemAtPath: fx.env.vault.backupDir.path)
    }

    @Test func finishedRebindAndRollbackLeaveTheirPhases() async throws {
        let fx = try RebindFixture(trash: trash)
        _ = try await fx.mechanism().apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)
        let applied = try #require(backup(fx))
        #expect(applied.phase == .applied)
        #expect(applied.restoredGeneration == nil)
        #expect(applied.isSettled(binding: try fx.binding()))

        _ = try await fx.mechanism().rollback(.cc, spawn: spawn)
        let restored = try #require(backup(fx))
        #expect(restored.phase == nil)
        #expect(restored.restoredGeneration == 5)
        #expect(restored.isSettled(binding: try fx.binding()))
    }

    /// 롤백의 첫 키체인 쓰기 때 백업은 이미 복원 중이다.
    @Test func rollbackRecordsRestoringBeforeItsFirstKeychainWrite() async throws {
        let fx = try RebindFixture(trash: trash)
        _ = try await fx.mechanism().apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)
        let seen = CollectFlags()
        let vault = fx.env.vault
        let keychain = ObservedKeychain(fx.keychain) { moment in
            guard case .beforeWrite = moment else { return }
            guard case .valid(let backup) = RebindBackup.read(in: vault, lane: .cc) else { return seen.append(false) }
            seen.append(backup.phase == .restoring && backup.restoredGeneration == nil)
        }
        _ = try await fx.mechanism(keychain: keychain).rollback(.cc, spawn: spawn)
        #expect(!seen.all.isEmpty)
        #expect(seen.all.allSatisfy { $0 })
    }

    /// 복원 시작을 적지 못하면 롤백은 어떤 슬롯도 문서도 풀도 쓰지 않은 채 실패한다.
    @Test func rollbackThatCannotRecordRestoringWritesNothing() async throws {
        let fx = try RebindFixture(trash: trash)
        _ = try await fx.mechanism().apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)
        let live = try await fx.keychain.read(fx.liveSlot)
        let document = try Data(contentsOf: fx.documentURL)
        let writes = CollectFlags()
        let keychain = ObservedKeychain(fx.keychain) { moment in
            if case .beforeWrite = moment { writes.append(true) }
        }
        try Self.setBackupDirectory(fx, mode: 0o500)
        defer { try? Self.setBackupDirectory(fx, mode: 0o700) }
        await #expect(throws: (any Error).self) {
            _ = try await fx.mechanism(keychain: keychain).rollback(.cc, spawn: spawn)
        }
        #expect(writes.all.isEmpty)
        #expect(try await fx.keychain.read(fx.liveSlot) == live)
        #expect(try Data(contentsOf: fx.documentURL) == document)
        #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "b", generation: 4))
        #expect(backup(fx)?.phase == .applied)
    }

    /// 착지 표시를 적지 못해도 재결속은 끝난 것이다. 표시 없는 백업은 바인딩으로 착지를 판정한다.
    @Test func rebindThatCannotRecordAppliedStillSucceeds() async throws {
        let fx = try RebindFixture(trash: trash)
        let live = fx.liveSlot
        let keychain = ObservedKeychain(fx.keychain) { moment in
            if moment == .afterWrite(live) { try? Self.setBackupDirectory(fx, mode: 0o500) }
        }
        defer { try? Self.setBackupDirectory(fx, mode: 0o700) }
        _ = try await fx.mechanism(keychain: keychain).apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)
        #expect(try fx.binding() == PoolFile.Binding(lane: "cc", slug: "b", generation: 4))
        let left = try #require(backup(fx))
        #expect(left.phase == nil)
        #expect(left.isSettled(binding: try fx.binding()))
    }

    /// 재결속과 롤백의 키체인 호출 앞뒤 어디에 수집이 끼어도, 계정마다 자기 토큰으로 묻거나 묻지 않는다.
    @Test func collectionBetweenTheStepsNeverUsesAnotherAccountsToken() async throws {
        let fx = try RebindFixture(trash: trash)
        try await fx.keychain.write(Self.credential("acc-a"), to: fx.liveSlot)
        try await fx.keychain.write(Self.credential("acc-a-old"), to: fx.parking("a"))
        try await fx.keychain.write(Self.credential("acc-b"), to: fx.parking("b"))
        let a = BorrowPolicyFixture.account("a", configDir: fx.laneDirectory(.cc).path)
        let b = BorrowPolicyFixture.account("b", configDir: fx.root.appendingPathComponent("own-b").path)
        let derived = try #require(BorrowAssembly.slot(configDir: a.configDir, account: "tester"))
        let probe = UsageBearerProbe(
            owners: UsageSlotOwnerReader(borrowRecord: InMemoryBorrowRecordStore(), layout: fx.env.vault,
                                         laneConfigRoots: fx.env.laneConfigRoots),
            keychain: ObservedKeychain(fx.keychain, aliases: [derived: fx.liveSlot]), keychainAccount: "tester",
            now: Self.now)
        let sightings = UsageBearerSightings(probe: probe, accounts: [a, b])
        let keychain = ObservedKeychain(fx.keychain) { await sightings.look(at: $0) }
        #expect(await probe.bearer(for: a) == "acc-a")
        #expect(await probe.bearer(for: b) == "acc-b")

        _ = try await fx.mechanism(keychain: keychain).apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)
        #expect(await probe.bearer(for: a) == "acc-a")
        #expect(await probe.bearer(for: b) == "acc-b")
        let forward = await sightings.all
        #expect(forward.contains { $0.moment == .afterWrite(fx.liveSlot) })

        // 레인이 쓰이는 동안 갱신된 대상 계정의 토큰. 롤백은 이것을 먼저 파킹한다.
        try await fx.keychain.write(Self.credential("acc-b-new"), to: fx.liveSlot)
        _ = try await fx.mechanism(keychain: keychain).rollback(.cc, spawn: spawn)
        #expect(await probe.bearer(for: a) == "acc-a")
        #expect(await probe.bearer(for: b) == "acc-b-new")
        let all = await sightings.all
        #expect(all.dropFirst(forward.count).contains { $0.moment == .afterWrite(fx.parking("b")) })
        #expect(all.dropFirst(forward.count).contains { $0.moment == .afterWrite(fx.liveSlot) })
        let strays = await sightings.strays(allowed: ["a": ["acc-a"], "b": ["acc-b", "acc-b-new"]])
        #expect(strays.isEmpty, "\(strays)")
    }
}
