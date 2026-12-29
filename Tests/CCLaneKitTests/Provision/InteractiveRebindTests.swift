import Testing
import Foundation
@testable import CCLaneKit

/// 대화형 재바인딩의 앞문. 거절이면 조정자에 아무것도 제출하지 않는지를 기전 페이크의 호출
/// 횟수로 잰다.
@Suite struct InteractiveRebindTests {
    private let trash = FixtureTrash()
    /// 레거시 필드 이름은 이 시험의 관심사가 아니므로 조각으로 조립한다. 문면 그대로의 이름과
    /// 그 필드의 거동은 레거시 오라클 시험이 소유한다.
    private static let legacyField = LegacyGenerationField("ccSwap" + "Generation")!

    private struct Harness {
        let root: URL
        let laneRoot: URL
        let leases: URL
        let mechanism: FakeMutationMechanism
        let front: InteractiveRebind
    }

    /// `laneConfigRoots` 는 만든 레인 디렉터리를 받아 봉투에 실을 레인 표를 정한다.
    private func makeHarness(probe: FakeProcessProbe = FakeProcessProbe(),
                             laneConfigRoots: (URL) -> [String: URL] = { ["cc": $0] }) throws -> Harness {
        let fm = FileManager.default
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-front-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        let laneRoot = root.appendingPathComponent(".claude-work", isDirectory: true)
        try fm.createDirectory(at: laneRoot, withIntermediateDirectories: true)
        try Data(#"{"userID":"u","ccSwapLaneGeneration":1}"#.utf8).write(to: laneRoot.appendingPathComponent(".claude.json"))
        let leases = root.appendingPathComponent("leases", isDirectory: true)
        try fm.createDirectory(at: leases, withIntermediateDirectories: true)
        let lockDir = root.appendingPathComponent("lock", isDirectory: true)
        try fm.createDirectory(at: lockDir, withIntermediateDirectories: true)

        let env = EngineEnv(vaultRoot: root.appendingPathComponent("vault"), runStateRoot: root.appendingPathComponent("run"),
                            laneConfigRoots: laneConfigRoots(laneRoot))
        let mechanism = FakeMutationMechanism()
        mechanism.configure {
            $0.applyResult = .rebound(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "uuid-b", generationAfter: 2))
        }
        let coordinator = MutationCoordinator(vaultDirectory: lockDir, laneLock: try LaneLock(vaultDirectory: lockDir),
                                              mechanism: mechanism, childSpawner: NoopChildSpawner(),
                                              audit: InMemoryAuditLog(), sidecarWriter: InMemoryAtomicWriter(),
                                              config: .init(), now: Date.init)
        let front = InteractiveRebind(
            env: env,
            directoryGuard: DirectoryMutationGuard(reader: LeaseTableReader(leasesDirectory: leases), probe: probe),
            interlock: LegacyCoexistenceInterlock(field: Self.legacyField),
            coordinator: coordinator)
        return Harness(root: root, laneRoot: laneRoot, leases: leases, mechanism: mechanism, front: front)
    }

    private func submissions(_ mechanism: FakeMutationMechanism) -> Int {
        mechanism.read { $0.applyCount + $0.observeCount + $0.verifyCount + $0.rollbackCount }
    }

    @Test func liveLeaseRefusesRebindAndSubmitsNothing() async throws {
        let harness = try makeHarness()
        try Data("{\"config_dir\": \"\(harness.laneRoot.path)\"}".utf8)
            .write(to: harness.leases.appendingPathComponent("run-7-S1.json"))

        let ticket = try harness.front.prepare(lane: .cc).get()
        let result = await harness.front.rebind(ticket, targetSlug: "b")

        #expect(result == .refused(.directory(.refusedLiveLease(lineage: "run-7-S1"))))
        #expect(submissions(harness.mechanism) == 0)
    }

    @Test func undecidableLeaseTableRefusesAndSubmitsNothing() async throws {
        let harness = try makeHarness()
        try Data("garbage".utf8).write(to: harness.leases.appendingPathComponent("x.json"))

        let ticket = try harness.front.prepare(lane: .cc).get()
        let result = await harness.front.rebind(ticket, targetSlug: "b")

        guard case .refused(.directory(.refusedUndecidable)) = result else {
            Issue.record("판정 불가 거절이어야 한다: \(result)")
            return
        }
        #expect(submissions(harness.mechanism) == 0)
    }

    @Test func freeDirectoryIsSubmittedToTheCoordinator() async throws {
        let harness = try makeHarness()
        // 죽은 소유자의 임대 — 회수되지 않았어도 막지 않는다.
        try Data("{\"config_dir\": \"\(harness.laneRoot.path)\", \"owner_pid\": 31337}".utf8)
            .write(to: harness.leases.appendingPathComponent("stale.json"))

        let ticket = try harness.front.prepare(lane: .cc).get()
        let result = await harness.front.rebind(ticket, targetSlug: "b")

        #expect(result == .completed(.applied(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "uuid-b",
                                                          generationAfter: 2))))
        #expect(harness.mechanism.read { $0.applyCount } == 1)
    }

    @Test func unknownLaneIsRefused() throws {
        let harness = try makeHarness(laneConfigRoots: { _ in [:] })
        guard case .failure(.unknownLane("cc")) = harness.front.prepare(lane: .cc) else {
            Issue.record("모르는 레인은 거절해야 한다")
            return
        }
    }
}
