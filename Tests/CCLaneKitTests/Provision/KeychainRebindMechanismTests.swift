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
