import Testing
import Foundation
@testable import CCLaneKit

/// vault 부트스트랩과 읽기 전용 캡처의 경계.
///
/// 모든 테스트가 `DifferentialFixtures.withFixtureEnv` / `makeFixtureEnv` 로 만든 임시 루트
/// 아래에서만 돈다 — 어떤 테스트도 실제 자격증명 디렉터리를 겨눌 수 없다.
struct VaultBootstrapTests {
    @Test func bootstrapCreatesTheTreeWithOwnerOnlyMode() throws {
        try DifferentialFixtures.withFixtureEnv { env in
            let layout = VaultLayout(env)
            try VaultBootstrap.ensure(layout)

            for directory in layout.directories {
                #expect(Self.isDirectory(directory), "\(directory.lastPathComponent) 가 없다")
                #expect(Self.mode(of: directory) == VaultLayout.directoryMode,
                        "\(directory.lastPathComponent) 모드가 \(String(Self.mode(of: directory) ?? -1, radix: 8)) 이다")
            }
            #expect(FileManager.default.fileExists(atPath: layout.poolFile.path))
            #expect(Self.mode(of: layout.poolFile) == VaultLayout.fileMode)
        }
    }

    /// 풀 파일은 이 코덱으로 되읽힌다. 「파일이 있다」만 보는 검사는 빈 파일도 통과시킨다.
    @Test func bootstrapWritesAReadableEmptyPool() throws {
        try DifferentialFixtures.withFixtureEnv { env in
            let layout = VaultLayout(env)
            try VaultBootstrap.ensure(layout)
            let store = AccountSnapshotStore(layout: layout)
            #expect(try store.loadPool() == PoolFile.empty)
        }
    }

    @Test func bootstrapIsIdempotent() throws {
        try DifferentialFixtures.withFixtureEnv { env in
            let layout = VaultLayout(env)
            try VaultBootstrap.ensure(layout)
            let first = try Data(contentsOf: layout.poolFile)
            try VaultBootstrap.ensure(layout)
            let second = try Data(contentsOf: layout.poolFile)
            #expect(first == second, "두 번째 부트스트랩이 풀 파일 바이트를 움직였다")
            for directory in layout.directories {
                #expect(Self.mode(of: directory) == VaultLayout.directoryMode)
            }
        }
    }

    /// 모드가 넓어진 기존 vault 앞에서는 조용히 고치지 않고 시끄럽게 실패한다 — 넓어진 모드는
    /// 사고가 아니라 다른 도구가 그 경로를 자기 것으로 만들었다는 신호일 수 있다.
    @Test func mismatchedDirectoryModeFailsLoudly() throws {
        let (env, cleanup) = DifferentialFixtures.makeFixtureEnv()
        defer { cleanup() }
        let layout = VaultLayout(env)
        try FileManager.default.createDirectory(
            at: layout.root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o750)]
        )
        #expect(throws: VaultError.directoryModeMismatch(
            path: layout.root.path, expected: VaultLayout.directoryMode, found: 0o750
        )) {
            try VaultBootstrap.ensure(layout)
        }
    }

    /// 부트스트랩은 락·로그·상태 파일을 만들지 않는다 — 그 파일들의 소유자는 뒤 슬라이스다.
    /// 레이아웃이 이름만 계산한다는 사실을 여기서 고정한다.
    @Test func bootstrapCreatesOnlyTheDeclaredTree() throws {
        try DifferentialFixtures.withFixtureEnv { env in
            let layout = VaultLayout(env)
            try VaultBootstrap.ensure(layout)
            for absent in [layout.laneLockFile, layout.daemonLockFile, layout.logFile, layout.stateFile] {
                #expect(!FileManager.default.fileExists(atPath: absent.path),
                        "\(absent.lastPathComponent) 를 부트스트랩이 만들었다")
            }
            #expect(layout.snapshotFile(slug: "work").lastPathComponent == "work.keys.json")
            #expect(layout.snapshotFile(slug: "work").deletingLastPathComponent() == layout.accountsDir)
        }
    }

    /// **읽기 전용 캡처가 라이브 슬롯을 만들지 않는다.**
    ///
    /// 캡처 흐름 전체가 `KeychainStore` 를 인자로 받지 않으므로 이 성질은 서명 수준에서 이미
    /// 참이다. 그럼에도 관측으로 다시 고정하는 이유는, 서명이 나중에 넓어지는 편집이 조용히
    /// 통과하지 않게 하기 위해서다 — 그 편집은 이 테스트를 컴파일 에러가 아니라 **실패**로 만든다.
    @Test func readOnlyCaptureCreatesNoLiveSlot() async throws {
        let (env, cleanup) = DifferentialFixtures.makeFixtureEnv()
        defer { cleanup() }
        let layout = VaultLayout(env)
        try VaultBootstrap.ensure(layout)

        let liveSlot = KeychainSlot(service: "Claude Code-credentials-78fe1aed", account: "fixture")
        let vaultSlot = VaultSlotNaming.accountSlot(slug: "work", account: "fixture")
        let keychain = InMemoryKeychain(seed: [liveSlot: Data("{\"live\":1}".utf8)])

        let liveBefore = try await keychain.entryExists(liveSlot)
        let vaultBefore = try await keychain.entryExists(vaultSlot)

        let store = AccountSnapshotStore(layout: layout)
        try store.captureAndSave(from: try DifferentialFixtures.laneBaseDocument(), slug: "work")

        #expect(await keychain.spawnCount == 0, "읽기 전용 캡처가 keychain 을 spawn 했다")
        #expect(try await keychain.entryExists(liveSlot) == liveBefore)
        #expect(try await keychain.entryExists(vaultSlot) == vaultBefore,
                "캡처가 vault 슬롯을 만들었다 — 캡처는 파일만 쓴다")
        #expect(store.snapshotExists(slug: "work"), "캡처가 스냅샷 파일을 쓰지 않았다")
    }

    /// 캡처한 스냅샷은 파일을 왕복하고 문서에 되적용된다.
    @Test func capturedSnapshotRoundTripsThroughTheStore() throws {
        try DifferentialFixtures.withFixtureEnv { env in
            let layout = VaultLayout(env)
            try VaultBootstrap.ensure(layout)
            let store = AccountSnapshotStore(layout: layout)
            let document = try DifferentialFixtures.laneBaseDocument()

            let saved = try store.captureAndSave(from: document, slug: "work")
            let loaded = try store.load(slug: "work")
            #expect(loaded == saved)
            #expect(Self.mode(of: layout.snapshotFile(slug: "work")) == VaultLayout.fileMode)

            var stripped = document
            for key in AccountKeys.canonical { stripped.remove(key) }
            let restored = loaded.restore(into: stripped)
            for key in AccountKeys.canonical {
                #expect(restored.get(key) == document.get(key), "\(key) 가 왕복에서 달라졌다")
            }
        }
    }

    /// 스냅샷 디코더는 정규 목록 밖의 키를 조용히 무시하지 않는다 — 무시하면 레인 스코프 키가
    /// 계정과 함께 이동한다.
    @Test func snapshotDecoderRejectsKeysOutsideTheCanonicalList() throws {
        var present = JSONObject()
        present.set(LaneGenerationWriter.laneKey, .mint(Int64(3)))
        var root = JSONObject()
        root.set("schema", .mint(AccountSnapshot.schemaVersion))
        root.set("present", .object(present))
        let bytes = CanonJSON.encodeToData(.object(root), .pretty)

        #expect(throws: AccountSnapshotError.keyOutsideCanonicalList(LaneGenerationWriter.laneKey)) {
            try AccountSnapshot.decode(bytes)
        }
    }

    /// **라이브 레인 슬롯 이름은 슬롯 대수의 값역 밖이다.** 접미사 자리가 네임스페이스로 시작해야
    /// 하므로 경로 해시만으로 이루어진 라이브 접미사는 어떤 slug 로도 만들어지지 않는다.
    @Test func slotNamingCannotProduceALiveLaneSlot() {
        for live in ["Claude Code-credentials-78fe1aed", "Claude Code-credentials-a41affa8"] {
            #expect(!VaultSlotNaming.isVaultManaged(service: live))
            let suffix = String(live.dropFirst(VaultSlotNaming.servicePrefix.count))
            #expect(!suffix.hasPrefix(VaultSlotNaming.accountNamespace))
            #expect(!suffix.hasPrefix(VaultSlotNaming.usageNamespace))
            for slug in ["78fe1aed", "a41affa8", "work", "spare-1"] {
                #expect(VaultSlotNaming.accountService(slug: slug) != live)
                #expect(VaultSlotNaming.usageService(slug: slug) != live)
            }
        }
        #expect(VaultSlotNaming.isVaultManaged(service: VaultSlotNaming.accountService(slug: "work")))
        #expect(VaultSlotNaming.isVaultManaged(service: VaultSlotNaming.usageService(slug: "work")))
        #expect(VaultSlotNaming.accountService(slug: "work") == "Claude Code-credentials-acct-work")
        #expect(VaultSlotNaming.usageService(slug: "work") == "Claude Code-credentials-usage-work")
    }

    /// slug 가드 — 어댑터의 쓰기 경로 이름 가드를 통과하지 못하는 slug 를 슬롯을 만드는 자리에서
    /// 미리 잡는다. 놓치면 「읽을 수는 있으나 쓸 수는 없는」 슬롯이 만들어진다.
    @Test func slugGuardMatchesTheAdapterNameGuard() {
        for good in ["work", "spare-1", "A9"] {
            #expect(VaultSlotNaming.isValidSlug(good))
            #expect(SecurityCLIKeychain.isValidService(VaultSlotNaming.accountService(slug: good)))
        }
        for bad in ["", "with_underscore", "with.dot", "with space"] {
            #expect(!VaultSlotNaming.isValidSlug(bad), "\(bad.debugDescription) 가 통과했다")
        }
    }

    // MARK: - 헬퍼

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        return exists && isDirectory.boolValue
    }

    private static func mode(of url: URL) -> Int? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.posixPermissions] as? NSNumber)?.intValue
    }
}
