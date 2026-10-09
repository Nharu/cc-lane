import Testing
import Foundation
@testable import CCLaneKit

/// 레인 바인딩 판독기. 조정자가 `.expect` 를 잠금 아래에서 다시 비교할 때 쓰는 값은 리바인드
/// 메커니즘의 `observe` 이므로, 같은 픽스처에서 바인딩과 세대가 그것과 같아야 한다.
@Suite struct LaneBindingReaderParityTests {
    private let trash = FixtureTrash()
    /// 레거시 필드 이름은 조각으로 조립한다. 문면 그대로의 이름은 레거시 오라클 시험이 소유한다.
    private static let legacyName = "ccSwap" + "Generation"

    private func reader(_ fixture: RebindFixture) -> LaneBindingReader {
        LaneBindingReader(env: fixture.env,
                          interlock: LegacyCoexistenceInterlock(field: LegacyGenerationField(Self.legacyName)!))
    }

    private func bound(_ facts: LaneBindingFacts) -> LaneBound? {
        if case .bound(let bound) = facts { return bound }
        return nil
    }

    @Test func bindingAndGenerationMatchMechanismObserve() throws {
        let fixture = try RebindFixture(trash: trash)
        let observed = try fixture.mechanism().observe(.cc)
        let pass = reader(fixture).read()

        let lane = try #require(bound(pass.cc))
        #expect(lane.slug == observed.boundSlug)
        #expect(lane.laneGeneration == observed.laneGeneration)
        #expect(lane.documentAccountUuid == observed.boundAccountUuid)
        #expect(lane.snapshotAccountUuid == "uuid-a")
        #expect(lane.identityMatches)
        #expect(pass.pool == .present(slugs: ["a", "b"], laneBindings: ["a"]))
        #expect(pass.cci == .unbound)
        #expect(pass.ccDocumentFile == fixture.documentURL)
    }

    /// 리바인드가 착지한 뒤에도 두 판독이 같은 값을 본다.
    @Test func parityHoldsAfterARealRebind() async throws {
        let fixture = try RebindFixture(trash: trash)
        let coordinator = try fixture.coordinator(fixture.mechanism())
        let outcome = await coordinator.submit(MutationRequest(intent: .rebind(lane: .cc, targetSlug: "b"),
                                                               precondition: .expect(slug: "a", generation: 3),
                                                               actor: .scheduler,
                                                               coalescingKey: .rebind(.cc))).outcome
        guard case .applied = outcome else {
            Issue.record("리바인드가 착지해야 한다: \(outcome)")
            return
        }
        let observed = try fixture.mechanism().observe(.cc)
        let lane = try #require(bound(reader(fixture).read().cc))
        #expect(lane.slug == observed.boundSlug)
        #expect(lane.slug == "b")
        #expect(lane.laneGeneration == observed.laneGeneration)
        #expect(lane.documentAccountUuid == observed.boundAccountUuid)
        #expect(lane.snapshotAccountUuid == "uuid-b")
    }

    /// 다른 도구가 레인의 계정만 바꿨다 — 세대는 같고 신원 대조가 실패한다.
    @Test func foreignAccountChangeIsIdentityMismatch() throws {
        let fixture = try RebindFixture(trash: trash, documentAccountUuid: "uuid-x")
        let observed = try fixture.mechanism().observe(.cc)
        let lane = try #require(bound(reader(fixture).read().cc))
        #expect(lane.laneGeneration == observed.laneGeneration)
        #expect(lane.documentAccountUuid == "uuid-x")
        #expect(!lane.identityMatches)
    }

    @Test func missingSnapshotIsUnknownIdentity() throws {
        let fixture = try RebindFixture(trash: trash, snapshotA: false)
        let lane = try #require(bound(reader(fixture).read().cc))
        #expect(lane.snapshotAccountUuid == nil)
        #expect(!lane.identityMatches)
    }

    // MARK: - 레거시

    /// 레거시 판독은 바인딩과 같은 패스에서 잡힌다 — 인터록의 `observe` 와 같은 값이다.
    @Test func legacyReadingIsCapturedInTheSamePass() throws {
        let fixture = try RebindFixture(trash: trash, extraDocumentFields: #""\#(Self.legacyName)": 9"#)
        let interlock = LegacyCoexistenceInterlock(field: LegacyGenerationField(Self.legacyName)!)
        let pass = reader(fixture).read()
        #expect(pass.legacy == interlock.observe(documentFile: fixture.documentURL))
        #expect(pass.legacy == .success(.value(9)))
    }

    @Test func absentLegacyFieldMatchesInterlock() throws {
        let fixture = try RebindFixture(trash: trash)
        let interlock = LegacyCoexistenceInterlock(field: LegacyGenerationField(Self.legacyName)!)
        #expect(reader(fixture).read().legacy == interlock.observe(documentFile: fixture.documentURL))
    }

    /// 판독과 제출 사이에 레거시가 움직이면 관문이 그것을 거부한다 — 기준이 판독 패스의 값이기 때문이다.
    @Test func legacyMoveAfterThePassIsRefusedAgainstThePassValue() throws {
        let fixture = try RebindFixture(trash: trash, extraDocumentFields: #""\#(Self.legacyName)": 9"#)
        let interlock = LegacyCoexistenceInterlock(field: LegacyGenerationField(Self.legacyName)!)
        let pass = reader(fixture).read()
        guard case .success(let reading) = pass.legacy else {
            Issue.record("레거시 판독이 있어야 한다")
            return
        }
        let text = String(decoding: try Data(contentsOf: fixture.documentURL), as: UTF8.self)
        try Data(text.replacingOccurrences(of: #""\#(Self.legacyName)": 9"#,
                                           with: #""\#(Self.legacyName)": 10"#).utf8)
            .write(to: fixture.documentURL)
        #expect(interlock.admit(documentFile: fixture.documentURL, since: reading)
                == .refusedLegacyMoved(from: .value(9), to: .value(10)))
    }

    // MARK: - 읽을 수 없음

    @Test func unreadablePoolMakesBothLanesUnreadable() throws {
        let fixture = try RebindFixture(trash: trash)
        try Data("not json".utf8).write(to: fixture.env.vault.poolFile)
        let pass = reader(fixture).read()
        #expect(pass.pool == .unreadable)
        guard case .unreadable = pass.cc, case .unreadable = pass.cci else {
            Issue.record("풀을 읽지 못하면 두 레인 모두 읽을 수 없다")
            return
        }
        #expect(throws: (any Error).self) { try fixture.mechanism().observe(.cc) }
    }

    @Test func unboundLaneMatchesMechanismRefusal() throws {
        let fixture = try RebindFixture(trash: trash)
        try fixture.store.savePool(PoolFile(
            accounts: [PoolFile.Account(slug: "a", label: "A", credentialService: "Claude Code-credentials-acct-a")],
            bindings: []))
        #expect(reader(fixture).read().cc == .unbound)
        #expect(throws: (any Error).self) { try fixture.mechanism().observe(.cc) }
    }

    /// 레인 `cci` 의 문서가 없으면 그 레인은 읽을 수 없지만, 풀이 `cci` 에 묶었다고 적은 슬러그는 같은
    /// 패스의 풀 사실에 실린다.
    @Test func missingCciDocumentStillCarriesItsPoolBinding() throws {
        let fixture = try RebindFixture(trash: trash)
        let cciRoot = fixture.root.appendingPathComponent("lane-cci", isDirectory: true)
        try FileManager.default.createDirectory(at: cciRoot, withIntermediateDirectories: true)
        let env = EngineEnv(vaultRoot: fixture.env.vaultRoot, runStateRoot: fixture.env.runStateRoot,
                            laneConfigRoots: ["cc": fixture.env.laneConfigRoots["cc"]!, "cci": cciRoot])
        var pool = try fixture.store.loadPool()
        pool.bindings.append(PoolFile.Binding(lane: "cci", slug: "b", generation: 1))
        try fixture.store.savePool(pool)

        let pass = LaneBindingReader(env: env,
                                     interlock: LegacyCoexistenceInterlock(field: LegacyGenerationField(Self.legacyName)!))
            .read()
        guard case .unreadable = pass.cci else {
            Issue.record("문서가 없는 레인은 읽을 수 없다: \(pass.cci)")
            return
        }
        #expect(pass.pool == .present(slugs: ["a", "b"], laneBindings: ["a", "b"]))
    }

    @Test func unreadableDocumentIsUnreadableLane() throws {
        let fixture = try RebindFixture(trash: trash)
        try Data("{".utf8).write(to: fixture.documentURL)
        guard case .unreadable = reader(fixture).read().cc else {
            Issue.record("문서를 읽지 못하면 레인을 읽을 수 없다")
            return
        }
        #expect(throws: (any Error).self) { try fixture.mechanism().observe(.cc) }
    }
}
