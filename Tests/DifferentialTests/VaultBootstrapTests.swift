import Testing
import Foundation
@testable import CCLaneKit

/// vault 부트스트랩과 읽기 전용 캡처의 경계.
///
/// 모든 테스트가 `DifferentialFixtures.withFixtureEnv` / `makeFixtureEnv` 로 만든 임시 루트
/// 아래에서만 돈다 — 어떤 테스트도 실제 자격증명 디렉터리를 겨눌 수 없다.
struct VaultBootstrapTests {
    /// **정책값을 리터럴로 고정한다.**
    ///
    /// 아래 모드 검사들은 관측값을 프로덕션 상수와 비교한다 — 진단 메시지가 유용해지지만, 기대값과
    /// 피검값이 같은 상수라 그 상수가 무엇이든 참이 된다. 실제로 `directoryMode` 를 `0o755` 로
    /// 바꾸고 전 스위트를 돌려도 한 건도 빨개지지 않았다. 그런데 이 값들은 구현이 자유롭게 고를
    /// 상수가 아니다 — 설계가 vault 를 `0700` 으로 문서에 못박고 수용 게이트가 그 값을 지명한다.
    /// 그래서 관측 대조와는 **별도로** 값 자체를 여기서 고정한다.
    @Test func vaultPolicyConstantsAreFixed() {
        #expect(VaultLayout.directoryMode == 0o700)
        #expect(VaultLayout.fileMode == 0o600)
        #expect(VaultLayout.backupDirName == "backups")
    }

    /// 레이아웃이 계산하는 이름도 같은 자기참조 부류였다 — 생성과 검사가 같은 프로퍼티를 쓰면
    /// 이름이 무엇으로 바뀌어도 초록이다. 이름을 리터럴로 고정한다.
    @Test func vaultLayoutNamesAreFixed() {
        let (env, cleanup) = DifferentialFixtures.makeFixtureEnv()
        defer { cleanup() }
        let layout = VaultLayout(env)
        #expect(layout.poolFile.lastPathComponent == "pool.json")
        #expect(layout.accountsDir.lastPathComponent == "accounts")
        #expect(layout.backupDir.lastPathComponent == "backups")
        #expect(layout.laneLockFile.lastPathComponent == "cc-lane.lock")
        #expect(layout.daemonLockFile.lastPathComponent == "daemon.lock")
        #expect(layout.logFile.lastPathComponent == "cc-lane.log.jsonl")
        #expect(layout.stateFile.lastPathComponent == "state.json")
        #expect(layout.snapshotFile(slug: DifferentialFixtures.workSlug).lastPathComponent
                == "work.keys.json")
    }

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
            #expect(layout.snapshotFile(slug: DifferentialFixtures.workSlug).lastPathComponent
                    == "work.keys.json")
            #expect(layout.snapshotFile(slug: DifferentialFixtures.workSlug)
                    .deletingLastPathComponent() == layout.accountsDir)
        }
    }

    /// **읽기 전용 캡처가 만드는 것은 스냅샷 파일 하나뿐이다.**
    ///
    /// 「라이브 슬롯을 만들지 않는다」를 오늘 지키는 것은 **타입 서명 하나**다 — 캡처 흐름 전체가
    /// 시크릿 store 추상을 인자로 받지 않으므로 라이브 슬롯을 만들 방법 자체가 없다. 앞 판본은 그
    /// 성질을 런타임 단언으로 다시 고정하려 했으나 셋이 항진식이었다: 테스트가 만든 keychain
    /// 더블은 피검 경로로 전달될 자리가 없어 도달 불가능했고, 도달하지 않는 객체를 읽는 단언은
    /// 캡처가 무엇을 하든 값이 바뀌지 않는다. 더블을 배선해도 고쳐지지 않는다 — 그 더블은 검사
    /// 대상 불변식을 자기 안에 내장해 던지므로 이 게이트에 구조적으로 부적합한 계측기다.
    ///
    /// **그래서 앞 판본의 주석이 약속한 것은 양방향 모두에서 거짓이었다.** 필수 인자를 더하면
    /// 호출부가 컴파일 에러가 되고(주석이 부정한 바로 그것), 기본값 있는 선택 인자를 더하면
    /// 테스트가 그 인자를 넘기지 않으므로 여전히 항진식으로 초록이다. 서명이 넓어지는 편집을
    /// 실제로 잡는 것은 `EngineInjectionGateTests` 의 소스 레벨 게이트이며, 그쪽은 선택 인자
    /// 추가까지 잡는다.
    ///
    /// 그래서 이 테스트에 남는 의무는 다른 것이다 — 캡처가 파일시스템에 남기는 것이 정확히
    /// 스냅샷 파일 하나뿐임을 잰다. 이 단언은 **실패할 수 있다**: 캡처가 파일을 하나라도 더
    /// 만들거나 엉뚱한 자리에 쓰면 델타가 달라져 빨개진다.
    @Test func readOnlyCaptureWritesOnlyTheSnapshotFile() throws {
        let (env, cleanup) = DifferentialFixtures.makeFixtureEnv()
        defer { cleanup() }
        let layout = VaultLayout(env)
        try VaultBootstrap.ensure(layout)

        // 픽스처 임시 루트 전체를 잰다 — vault 밖에 쓰는 회귀도 델타에 잡히게 하려면 vault
        // 루트만 보아서는 안 된다.
        let fixtureRoot = env.vaultRoot.deletingLastPathComponent()
        let before = Self.tree(under: fixtureRoot)

        let store = AccountSnapshotStore(layout: layout)
        try store.captureAndSave(from: try DifferentialFixtures.laneBaseDocument(),
                                 slug: DifferentialFixtures.workSlug)

        let created = Self.tree(under: fixtureRoot).subtracting(before)
        let snapshot = layout.snapshotFile(slug: DifferentialFixtures.workSlug)
        #expect(created == [snapshot.standardizedFileURL.path],
                "캡처가 스냅샷 파일 말고 다른 것을 만들었다: \(created.sorted())")
        #expect(store.snapshotExists(slug: DifferentialFixtures.workSlug),
                "캡처가 스냅샷 파일을 쓰지 않았다")
    }

    /// 캡처한 스냅샷은 파일을 왕복하고 문서에 되적용된다.
    @Test func capturedSnapshotRoundTripsThroughTheStore() throws {
        try DifferentialFixtures.withFixtureEnv { env in
            let layout = VaultLayout(env)
            try VaultBootstrap.ensure(layout)
            let store = AccountSnapshotStore(layout: layout)
            let document = try DifferentialFixtures.laneBaseDocument()

            let saved = try store.captureAndSave(from: document, slug: DifferentialFixtures.workSlug)
            let loaded = try store.load(slug: DifferentialFixtures.workSlug)
            #expect(loaded == saved)
            #expect(Self.mode(of: layout.snapshotFile(slug: DifferentialFixtures.workSlug))
                    == VaultLayout.fileMode)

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
            for raw in ["78fe1aed", "a41affa8", "work", "spare-1"] {
                let slug = AccountSlug(raw)!
                #expect(VaultSlotNaming.accountService(slug: slug) != live)
                #expect(VaultSlotNaming.usageService(slug: slug) != live)
            }
        }
        let work = DifferentialFixtures.workSlug
        #expect(VaultSlotNaming.isVaultManaged(service: VaultSlotNaming.accountService(slug: work)))
        #expect(VaultSlotNaming.isVaultManaged(service: VaultSlotNaming.usageService(slug: work)))
        #expect(VaultSlotNaming.accountService(slug: work) == "Claude Code-credentials-acct-work")
        #expect(VaultSlotNaming.usageService(slug: work) == "Claude Code-credentials-usage-work")
        // 슬롯 생성자도 같은 대수를 쓴다 — 서비스명만 고정하면 슬롯 쪽 회귀가 새어 나간다.
        #expect(VaultSlotNaming.accountSlot(slug: work, account: "fixture")
                == KeychainSlot(service: "Claude Code-credentials-acct-work", account: "fixture"))
        #expect(VaultSlotNaming.usageSlot(slug: work, account: "fixture")
                == KeychainSlot(service: "Claude Code-credentials-usage-work", account: "fixture"))
    }

    /// slug 가드 — 어댑터의 쓰기 경로 이름 가드를 통과하지 못하는 slug 를 슬롯을 만드는 자리에서
    /// 미리 잡는다. 놓치면 「읽을 수는 있으나 쓸 수는 없는」 슬롯이 만들어진다.
    @Test func slugGuardMatchesTheAdapterNameGuard() {
        for good in ["work", "spare-1", "A9"] {
            let slug = AccountSlug(good)
            #expect(slug != nil, "\(good.debugDescription) 가 값역에서 거부됐다")
            #expect(SecurityCLIKeychain.isValidService(VaultSlotNaming.accountService(slug: slug!)))
        }
        for bad in ["", "with_underscore", "with.dot", "with space"] {
            #expect(AccountSlug(bad) == nil, "\(bad.debugDescription) 가 통과했다")
        }
    }

    /// **경로 탈출은 값역에서 막힌다.** `appendingPathComponent` 는 `..` 를 정규화하지 않고
    /// 착지시키는 `rename(2)` 는 커널이 해소하므로, 이 slug 들이 값이 되면 vault 밖에 파일이
    /// 쓰인다. 그래서 이 단언들이 뒤집히면 그 순간 경로 탈출이 실재한다.
    @Test func pathTraversingSlugsCannotBeConstructed() {
        for hostile in ["../../OUTSIDE/pwned", "..", "a/b", "/", "", ".hidden"] {
            #expect(AccountSlug(hostile) == nil, "\(hostile.debugDescription) 가 값역을 통과했다")
        }
    }

    /// 값역을 통과한 slug 는 반드시 계정 디렉터리 **안**에 착지한다. 위 테스트가 거부 목록을
    /// 고정한다면 이쪽은 통과 목록의 귀결을 고정한다.
    @Test func validSlugsLandInsideTheAccountsDirectory() {
        let (env, cleanup) = DifferentialFixtures.makeFixtureEnv()
        defer { cleanup() }
        let layout = VaultLayout(env)
        for raw in ["work", "spare-1", "A9"] {
            let file = layout.snapshotFile(slug: AccountSlug(raw)!).standardizedFileURL
            #expect(file.deletingLastPathComponent() == layout.accountsDir.standardizedFileURL,
                    "\(raw) 가 계정 디렉터리 밖에 착지했다: \(file.path)")
        }
    }

    /// 주입 봉투가 레인 설정 디렉터리를 담는다 — 레인 대칭이고, 모르는 레인은 조용히 흘리지 않는다.
    @Test func theEnvelopeCarriesLaneConfigRoots() throws {
        let (env, cleanup) = DifferentialFixtures.makeFixtureEnv(lanes: ["cc", "other", "third"])
        defer { cleanup() }

        #expect(env.lanes == ["cc", "other", "third"], "레인 열거가 이름순 결정적이지 않다")
        let fixtureRoot = env.vaultRoot.deletingLastPathComponent().standardizedFileURL
        for lane in env.lanes {
            let root = try env.laneConfigRoot(lane).standardizedFileURL
            #expect(root.path.hasPrefix(fixtureRoot.path + "/"),
                    "\(lane) 의 설정 루트가 픽스처 루트 밖이다: \(root.path)")
            #expect(try env.laneConfig(lane).documentFile.lastPathComponent == ".claude.json")
        }
        // 레인 둘의 설정 루트는 서로 다르다 — 하나로 접히면 이 필드가 있으나 마나다.
        #expect(try env.laneConfigRoot("cc") != env.laneConfigRoot("other"))

        #expect(throws: EngineEnvError.unknownLane("absent", known: ["cc", "other", "third"])) {
            try env.laneConfigRoot("absent")
        }
    }

    /// 봉투에서 갈라지는 두 경로 대수가 **같은 자리에서** 나온다.
    ///
    /// 레인 쪽만 봉투에 나오면 상태 봉투의 경로를 아는 자리가 봉투 밖에만 남고, 그 파일의
    /// writer 와 reader 는 둘 다 엔진 밖에 있다. 그러면 그쪽이 경로를 직접 조립하게 되어
    /// ``VaultLayout`` 이 존재하는 이유가 규율로 내려앉는다.
    @Test func theEnvelopeExposesTheVaultPathAlgebra() throws {
        let (env, cleanup) = DifferentialFixtures.makeFixtureEnv(lanes: ["cc", "other"])
        defer { cleanup() }

        #expect(env.vault == VaultLayout(env), "봉투가 내놓는 대수가 직접 만든 것과 다르다")
        #expect(env.vault.root.standardizedFileURL == env.vaultRoot.standardizedFileURL,
                "봉투가 내놓는 vault 대수의 루트가 주입된 루트가 아니다")
        #expect(env.vault.stateFile.standardizedFileURL
                == env.vaultRoot.appendingPathComponent("state.json").standardizedFileURL,
                "상태 봉투 경로가 vault 루트 바로 아래의 state.json 이 아니다")
        // 두 대수는 서로 다른 루트를 겨눈다 — 접히면 레인 설정과 vault 가 같은 자리를 쓴다.
        #expect(try env.vault.root != env.laneConfigRoot("cc"))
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

    /// `root` 아래 모든 항목의 절대 경로 집합. 캡처 전후를 빼서 실제로 생긴 것을 얻는 데 쓴다.
    private static func tree(under root: URL) -> Set<String> {
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil
        ) else {
            return []
        }
        return Set(enumerator.compactMap { ($0 as? URL)?.standardizedFileURL.path })
    }
}
