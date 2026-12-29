import Foundation
@testable import CCLaneKit

/// 재바인딩 기전 시험의 픽스처. vault·레인 설정 디렉터리는 임시 디렉터리이고 키체인은
/// `InMemoryKeychain` 이다 — 로그인 키체인과 실제 설정 디렉터리에 닿는 경로가 없다.
///
/// 레인 `cc` 는 계정 `a` 에 generation 3 으로 묶여 있고, 풀에는 `a`·`b` 가 있다.
struct RebindFixture {
    let root: URL
    let env: EngineEnv
    let keychain: InMemoryKeychain
    let liveSlot = KeychainSlot(service: "Claude Code-credentials-d470192e", account: "tester")

    static let liveBlob = #"{"claudeAiOauth":{"accessToken":"live-a"},"mcpOAuth":{"srv":{"token":"lane-mcp"}}}"#
    static let parkingA = #"{"claudeAiOauth":{"accessToken":"old-a"}}"#
    static let parkingB = #"{"claudeAiOauth":{"accessToken":"tok-b"},"mcpOAuth":{"other":"never-moves"}}"#

    /// - Parameters:
    ///   - extraDocumentFields: 문서 꼬리에 덧붙일 최상위 필드(원문 JSON 조각). 레거시 필드 시험이 쓴다.
    ///   - parkingB: 대상 계정 파킹 슬롯의 내용.
    ///   - documentAccountUuid: 레인 문서의 `oauthAccount.accountUuid`. 풀 바인딩(`a`)과 다른 값이면
    ///     다른 도구가 레인을 바꿔 둔 상태다.
    ///   - snapshotA: 계정 `a` 의 계정 키 스냅샷(uuid-a)을 미리 둘지. 기본은 둠 — 레인의 계정을
    ///     대조할 기준이 있는 계정이다. `false` 면 그 기준이 없는 계정이다.
    init(trash: FixtureTrash, extraDocumentFields: String = "",
         parkingB: String = RebindFixture.parkingB,
         documentAccountUuid: String = "uuid-a", snapshotA: Bool = true) throws {
        let fm = FileManager.default
        root = testTemporaryRoot.appendingPathComponent("cc-lane-rebind-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        let laneRoot = root.appendingPathComponent("lane-cc", isDirectory: true)
        try fm.createDirectory(at: laneRoot, withIntermediateDirectories: true)
        env = EngineEnv(vaultRoot: root.appendingPathComponent("vault", isDirectory: true),
                        runStateRoot: root.appendingPathComponent("run", isDirectory: true),
                        laneConfigRoots: ["cc": laneRoot])
        try VaultBootstrap.ensure(env.vault)

        let store = AccountSnapshotStore(layout: env.vault)
        try store.savePool(PoolFile(
            accounts: [PoolFile.Account(slug: "a", label: "A", credentialService: "Claude Code-credentials-acct-a"),
                       PoolFile.Account(slug: "b", label: "B", credentialService: "Claude Code-credentials-acct-b")],
            bindings: [PoolFile.Binding(lane: "cc", slug: "a", generation: 3)]))
        try store.captureAndSave(from: Self.object(#"""
            {"oauthAccount":{"accountUuid":"uuid-b","emailAddress":"b@example.test"},
             "userID":"user-b","passesUpsellSeenCount":null}
            """#), slug: Self.slug("b"))
        if snapshotA {
            try store.captureAndSave(from: Self.object(#"""
                {"oauthAccount":{"accountUuid":"uuid-a","emailAddress":"a@example.test"},"userID":"user-a"}
                """#), slug: Self.slug("a"))
        }

        let extra = extraDocumentFields.isEmpty ? "" : ",\n  " + extraDocumentFields
        let document = """
            {
              "numStartups": 5,
              "oauthAccount": {"accountUuid": "\(documentAccountUuid)", "emailAddress": "a@example.test"},
              "userID": "user-a",
              "projects": {"/work": {"allowedTools": []}},
              "ccSwapLaneGeneration": 3\(extra)
            }
            """
        let documentFile = laneRoot.appendingPathComponent(".claude.json")
        try Data(document.utf8).write(to: documentFile)
        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: documentFile.path)

        keychain = InMemoryKeychain(seed: [
            liveSlot: Data(Self.liveBlob.utf8),
            VaultSlotNaming.accountSlot(slug: Self.slug("a"), account: "tester"): Data(Self.parkingA.utf8),
            VaultSlotNaming.accountSlot(slug: Self.slug("b"), account: "tester"): Data(parkingB.utf8),
        ])
    }

    var documentURL: URL { env.laneConfigRoots["cc"]!.appendingPathComponent(".claude.json") }
    var store: AccountSnapshotStore { AccountSnapshotStore(layout: env.vault) }

    /// 레인 설정 디렉터리 경로.
    func laneDirectory(_ lane: LaneID) -> URL { env.laneConfigRoots[lane.rawValue]! }

    /// `keychain` 을 주면 픽스처 키체인 대신 그것을 쓴다 — 호출 순간을 가로채는 시험이 픽스처 키체인을 감싸 넘긴다.
    func mechanism(cacheFiles: [String] = [], credentialsSignal: LaneCredentialsSignal = .disabled,
                   keychain: (any KeychainStore)? = nil) -> KeychainRebindMechanism {
        KeychainRebindMechanism(env: env, keychain: keychain ?? self.keychain, liveSlots: [.cc: liveSlot],
                                cacheFiles: cacheFiles, credentialsSignal: credentialsSignal)
    }

    /// 코디네이터가 여는 볼트 잠금 파일의 디렉터리.
    var lockDirectory: URL { root.appendingPathComponent("lock", isDirectory: true) }

    func coordinator(_ mechanism: any MutationMechanism,
                     config: CoordinatorConfig = .init()) throws -> MutationCoordinator {
        let lockDir = lockDirectory
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        return MutationCoordinator(vaultDirectory: lockDir,
                                   laneLock: try LaneLock(vaultDirectory: lockDir),
                                   mechanism: mechanism,
                                   childSpawner: NoopChildSpawner(),
                                   audit: InMemoryAuditLog(),
                                   sidecarWriter: InMemoryAtomicWriter(),
                                   config: config,
                                   now: Date.init)
    }

    func document() throws -> JSONObject {
        try Self.object(String(decoding: try Data(contentsOf: documentURL), as: UTF8.self))
    }

    /// 문서의 계정 uuid 만 바꾼다. generation 과 그 밖의 키는 그대로다 — 다른 도구가 레인의 계정만
    /// 바꾼 모양이다.
    func replaceDocumentAccountUuid(_ old: String, with new: String) throws {
        let text = String(decoding: try Data(contentsOf: documentURL), as: UTF8.self)
        let replaced = text.replacingOccurrences(of: "\"\(old)\"", with: "\"\(new)\"")
        try LaneDocumentIO.write(try Self.object(replaced), to: documentURL)
    }

    var backupExists: Bool {
        FileManager.default.fileExists(atPath: RebindBackup.file(in: env.vault, lane: .cc).path)
    }

    func credential(_ slot: KeychainSlot) async throws -> JSONObject {
        try Self.object(String(decoding: try await keychain.read(slot), as: UTF8.self))
    }

    func parking(_ slug: String) -> KeychainSlot {
        VaultSlotNaming.accountSlot(slug: Self.slug(slug), account: "tester")
    }

    func binding() throws -> PoolFile.Binding? {
        try store.loadPool().bindings.first { $0.lane == "cc" }
    }

    static func slug(_ raw: String) -> AccountSlug { AccountSlug(raw)! }

    static func object(_ json: String) throws -> JSONObject {
        guard case .object(let object) = try CanonJSON.parse(Data(json.utf8)) else {
            throw FixtureError.notAnObject
        }
        return object
    }

    static func string(_ object: JSONObject, _ path: String...) -> String? {
        var current = object
        for (index, key) in path.enumerated() {
            let slot = current.get(key)
            if index == path.count - 1 {
                guard case .present(.string(let value)) = slot else { return nil }
                return value.value
            }
            guard case .present(.object(let next)) = slot else { return nil }
            current = next
        }
        return nil
    }

    enum FixtureError: Error { case notAnObject }
}

/// 기전을 감싸 검증 단계에서 실패를 주입한다 — inject 와 문서 쓰기가 모두 끝난 뒤의 실패다.
final class VerifyFailingMechanism: MutationMechanism {
    struct Injected: Error {}
    let inner: KeychainRebindMechanism
    init(_ inner: KeychainRebindMechanism) { self.inner = inner }
    func observe(_ lane: LaneID) throws -> LaneObservation { try inner.observe(lane) }
    func apply(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws -> MutationApplyResult {
        try await inner.apply(intent, spawn: spawn)
    }
    func rollback(_ lane: LaneID, spawn: BoundChildSpawner) async throws -> RollbackEffect {
        try await inner.rollback(lane, spawn: spawn)
    }
    func verify(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws {
        if case .rebind = intent { throw Injected() }
        try await inner.verify(intent, spawn: spawn)
    }
}
