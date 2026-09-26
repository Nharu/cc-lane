import Testing
import Foundation
@testable import CCLaneKit

// LegacySwapOracle는 레거시 스왑 오라클을 검증하는 테스트 타깃으로,
// 레거시 도구가 소유한 필드 이름 ccSwapGeneration이 테스트 표현으로 합법적으로 등장할 수 있는
// 유일한 테스트 타깃이다. EngineGuards가 부착되지 않으므로 스캔되지 않는다.
@Test func legacyGenerationKeyName() {
    let legacyKey = "ccSwapGeneration"
    #expect(legacyKey == "ccSwapGeneration")
}

/// 레거시 generation 필드와의 공존. 픽스처는 임시 디렉터리와 `InMemoryKeychain` 뿐이다 —
/// 실제 설정 디렉터리와 로그인 키체인에 닿는 경로가 없다.
@Suite struct LegacyCoexistenceOracleTests {
    private static let legacyKey = "ccSwapGeneration"
    private static let field = LegacyGenerationField(legacyKey)!
    private static let liveSlot = KeychainSlot(service: "Claude Code-credentials-0racle01", account: "tester")

    /// 이 타깃은 CCLaneKitTests 의 지원 코드를 쓸 수 없으므로 자식 스포너를 따로 둔다.
    private struct NoSpawn: ChildProcessSpawning {
        func run(_ launchPath: String, arguments: [String], timeout: Duration,
                 onSpawn: @Sendable (pid_t) -> Void) throws -> ChildProcessResult {
            ChildProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), pid: 0)
        }
    }

    private struct Fixture {
        let root: URL
        let env: EngineEnv
        let keychain: InMemoryKeychain
        var documentURL: URL { env.laneConfigRoots["cc"]!.appendingPathComponent(".claude.json") }

        func mechanism() -> KeychainRebindMechanism {
            KeychainRebindMechanism(env: env, keychain: keychain, liveSlots: [.cc: LegacyCoexistenceOracleTests.liveSlot])
        }

        func writeDocument(legacy: String?) throws {
            let tail = legacy.map { ",\n  \"\(LegacyCoexistenceOracleTests.legacyKey)\": \($0)" } ?? ""
            let document = """
                {
                  "numStartups": 5,
                  "oauthAccount": {"accountUuid": "uuid-a", "emailAddress": "a@example.test"},
                  "userID": "user-a",
                  "ccSwapLaneGeneration": 3\(tail)
                }
                """
            try Data(document.utf8).write(to: documentURL)
        }

        func document() throws -> JSONObject {
            guard case .object(let object) = try CanonJSON.parse(try Data(contentsOf: documentURL)) else {
                throw OracleFixtureError.notAnObject
            }
            return object
        }

        /// 레거시 필드의 원문 토큰. 방출기가 값을 다시 찍었다면(minted) nil 이다.
        func legacyToken() throws -> String? {
            guard case .present(.number(let number)) = try document().get(LegacyCoexistenceOracleTests.legacyKey),
                  let bytes = number.rawTokenBytes else { return nil }
            return String(decoding: bytes, as: UTF8.self)
        }

        func removeRoot() { try? FileManager.default.removeItem(at: root) }
    }

    private enum OracleFixtureError: Error { case notAnObject }

    /// - Parameter snapshotA: 바인딩 계정 `a` 의 계정 키 스냅샷(uuid-a)을 둘지. 재바인딩은 레인의
    ///   계정을 이 스냅샷과 대조하므로, 없으면 로그인한 레인의 재바인딩이 거절된다.
    private func makeFixture(legacy: String? = "7", snapshotA: Bool = true) throws -> Fixture {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cc-lane-oracle-\(UUID().uuidString)", isDirectory: true)
        let laneRoot = root.appendingPathComponent("lane-cc", isDirectory: true)
        try fm.createDirectory(at: laneRoot, withIntermediateDirectories: true)
        let env = EngineEnv(vaultRoot: root.appendingPathComponent("vault", isDirectory: true),
                            runStateRoot: root.appendingPathComponent("run", isDirectory: true),
                            laneConfigRoots: ["cc": laneRoot])
        try VaultBootstrap.ensure(env.vault)

        let store = AccountSnapshotStore(layout: env.vault)
        try store.savePool(PoolFile(
            accounts: [PoolFile.Account(slug: "a", label: "A", credentialService: "Claude Code-credentials-acct-a"),
                       PoolFile.Account(slug: "b", label: "B", credentialService: "Claude Code-credentials-acct-b")],
            bindings: [PoolFile.Binding(lane: "cc", slug: "a", generation: 3)]))
        guard case .object(let snapshotB) = try CanonJSON.parse(Data(
            #"{"oauthAccount":{"accountUuid":"uuid-b","emailAddress":"b@example.test"},"userID":"user-b"}"#.utf8))
        else { throw OracleFixtureError.notAnObject }
        try store.captureAndSave(from: snapshotB, slug: AccountSlug("b")!)
        if snapshotA {
            guard case .object(let snapshot) = try CanonJSON.parse(Data(
                #"{"oauthAccount":{"accountUuid":"uuid-a","emailAddress":"a@example.test"},"userID":"user-a"}"#.utf8))
            else { throw OracleFixtureError.notAnObject }
            try store.captureAndSave(from: snapshot, slug: AccountSlug("a")!)
        }

        let keychain = InMemoryKeychain(seed: [
            Self.liveSlot: Data(#"{"claudeAiOauth":{"accessToken":"live-a"}}"#.utf8),
            VaultSlotNaming.accountSlot(slug: AccountSlug("a")!, account: "tester"):
                Data(#"{"claudeAiOauth":{"accessToken":"old-a"}}"#.utf8),
            VaultSlotNaming.accountSlot(slug: AccountSlug("b")!, account: "tester"):
                Data(#"{"claudeAiOauth":{"accessToken":"tok-b"}}"#.utf8),
        ])
        let fixture = Fixture(root: root, env: env, keychain: keychain)
        try fixture.writeDocument(legacy: legacy)
        return fixture
    }

    private var spawn: BoundChildSpawner { BoundChildSpawner(spawner: NoSpawn(), timeout: .seconds(2)) }

    // MARK: - 필드 이름

    @Test func onlyTheCededFieldNameIsAccepted() {
        #expect(LegacyGenerationField(Self.legacyKey)?.name == Self.legacyKey)
        #expect(LegacyGenerationField("ccSwapLaneGeneration") == nil)
        #expect(LegacyGenerationField("userID") == nil)
        #expect(LegacyGenerationField("") == nil)
    }

    // MARK: - 인터록

    @Test func interlockRefusesWhenLegacyGenerationMovedAfterObservation() throws {
        let fx = try makeFixture()
        defer { fx.removeRoot() }
        let interlock = LegacyCoexistenceInterlock(field: Self.field)
        let seen = try interlock.observe(documentFile: fx.documentURL).get()
        #expect(seen == .value(7))
        #expect(interlock.admit(documentFile: fx.documentURL, since: seen) == .allow)

        // 사람이 본 뒤 레거시 도구가 스왑했다.
        try fx.writeDocument(legacy: "8")

        #expect(interlock.admit(documentFile: fx.documentURL, since: seen)
                == .refusedLegacyMoved(from: .value(7), to: .value(8)))
    }

    @Test func interlockTreatsFirstLegacyWriteAsAMove() throws {
        let fx = try makeFixture(legacy: nil)
        defer { fx.removeRoot() }
        let interlock = LegacyCoexistenceInterlock(field: Self.field)
        let seen = try interlock.observe(documentFile: fx.documentURL).get()
        #expect(seen == .absent)

        try fx.writeDocument(legacy: "1")

        #expect(interlock.admit(documentFile: fx.documentURL, since: seen)
                == .refusedLegacyMoved(from: .absent, to: .value(1)))
    }

    @Test func interlockIsUndecidableOnMalformedFieldOrDocument() throws {
        let fx = try makeFixture(legacy: "\"seven\"")
        defer { fx.removeRoot() }
        let interlock = LegacyCoexistenceInterlock(field: Self.field)
        #expect(interlock.admit(documentFile: fx.documentURL, since: .value(7))
                == .refusedUndecidable(.fieldMalformed(path: fx.documentURL.path)))

        try Data("{not json".utf8).write(to: fx.documentURL)
        #expect(interlock.admit(documentFile: fx.documentURL, since: .value(7))
                == .refusedUndecidable(.documentUnparsable(path: fx.documentURL.path)))

        try FileManager.default.removeItem(at: fx.documentURL)
        #expect(interlock.admit(documentFile: fx.documentURL, since: .value(7))
                == .refusedUndecidable(.documentUnreadable(path: fx.documentURL.path)))
    }

    // MARK: - 재바인딩은 레거시 필드를 건드리지 않는다

    @Test func rebindAndRollbackLeaveTheLegacyFieldByteUnchanged() async throws {
        let fx = try makeFixture()
        defer { fx.removeRoot() }
        let mechanism = fx.mechanism()
        let interlock = LegacyCoexistenceInterlock(field: Self.field)
        let seen = try interlock.observe(documentFile: fx.documentURL).get()

        let applied = try await mechanism.apply(.rebind(lane: .cc, targetSlug: "b"), spawn: spawn)
        #expect(applied == .rebound(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "uuid-b", generationAfter: 4)))
        #expect(try fx.legacyToken() == "7")
        #expect(LaneGenerationWriter.laneGeneration(of: try fx.document()) == 4)
        // 재바인딩 자신은 레거시 generation 을 움직이지 않으므로 인터록이 스스로를 막지 않는다.
        #expect(interlock.admit(documentFile: fx.documentURL, since: seen) == .allow)

        let undone = try await mechanism.rollback(.cc, spawn: spawn)
        #expect(undone == RollbackEffect(restoredGeneration: 5))
        #expect(try fx.legacyToken() == "7")
        #expect(interlock.admit(documentFile: fx.documentURL, since: seen) == .allow)
    }
}
