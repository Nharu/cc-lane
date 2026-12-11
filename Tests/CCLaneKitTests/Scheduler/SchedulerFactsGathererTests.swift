import Foundation
import Testing
@testable import CCLaneKit

/// 스케줄러 B단계 안전 사실. 임대 판정이 센서스보다 앞서고, cc-lane 실행 임대도 라우터 임대처럼 후보를 막는다.
@Suite(.offPool) struct SchedulerFactsGathererTests {
    private let trash = FixtureTrash()

    static let runnerID = "0123456789abcdef0123456789abcdef"
    static let runnerPid = 601
    static let runnerStart = InventoryFixture.bootEpoch + 100

    @Test func combineMapsRunnerLeaseToLeasedAndItsFaultToUndecidable() {
        #expect(SchedulerFactsGatherer.combine(lease: .refusedRunnerLease(id: Self.runnerID, label: nil),
                                               census: .idle(resolvedPath: "/acct/a")) == .leased)
        #expect(SchedulerFactsGatherer.combine(lease: .refusedRunnerLease(id: Self.runnerID, label: "nightly"),
                                               census: nil) == .leased)
        #expect(SchedulerFactsGatherer.combine(
            lease: .refusedUndecidable(.runnerTable(path: "/runner/x.json", why: "broken")),
            census: .idle(resolvedPath: "/acct/a")) == .undecidable)
    }

    private func gatherer(_ f: InventoryFixture) throws -> SchedulerFactsGatherer {
        let root = URL(fileURLWithPath: f.home)
        let env = EngineEnv(vaultRoot: root.appendingPathComponent("vault", isDirectory: true),
                            runStateRoot: root.appendingPathComponent("run", isDirectory: true),
                            laneConfigRoots: ["cc": URL(fileURLWithPath: f.accountDirectory("cc"))])
        let field = try #require(LegacyGenerationField("ccSwap" + "Generation"))
        let pid = pid_t(Self.runnerPid)
        let probe = FakeProcessProbe(alive: [pid], starts: [pid: Self.runnerStart])
        return SchedulerFactsGatherer(
            laneRoot: f.accountDirectory("cc"),
            inventory: InventoryStore(file: f.inventory, prefix: f.prefix),
            lanes: LaneBindingReader(env: env, interlock: LegacyCoexistenceInterlock(field: field)),
            usage: ReservedUsageReader(usageFile: root.appendingPathComponent("usage.json")),
            leases: RouterLeaseTable.production(f.environment, probe: probe, bootEpoch: { InventoryFixture.bootEpoch }),
            census: DirLivenessCensus(accountHome: f.home))
    }

    private func members(_ f: InventoryFixture) -> (root: BorrowGroupMember, candidates: [BorrowGroupMember]) {
        (BorrowGroupMember(id: "cc", configDir: f.accountDirectory("cc")),
         ["u1", "u2"].map { BorrowGroupMember(id: $0, configDir: f.accountDirectory($0)) })
    }

    /// 산 실행 임대가 쥔 후보는 `leased` 이고, 다른 후보는 그 임대에 닿지 않는다.
    @Test func runnerLeaseMarksItsCandidateLeased() throws {
        let f = try InventoryFixture(trash: trash)
        try f.writeRunnerLease(id: Self.runnerID, account: "u1", configDir: f.accountDirectory("u1"),
                               holders: [(Self.runnerPid, Self.runnerStart)])
        let (root, candidates) = members(f)
        let facts = try gatherer(f).safety(laneRoot: root, candidates: candidates)
        #expect(facts.candidates["u1"] == .leased)
        #expect(facts.candidates["u2"] != nil && facts.candidates["u2"] != .leased)
    }

    /// 보유자가 죽은 실행 임대는 후보를 막지 않는다. 그 후보의 판정은 임대 없는 후보와 같이 센서스가 정한다.
    @Test func deadRunnerHolderDoesNotLease() throws {
        let f = try InventoryFixture(trash: trash)
        try f.writeRunnerLease(id: Self.runnerID, account: "u1", configDir: f.accountDirectory("u1"),
                               holders: [(777, Self.runnerStart)])
        let (root, candidates) = members(f)
        let facts = try gatherer(f).safety(laneRoot: root, candidates: candidates)
        #expect(facts.candidates["u1"] != nil && facts.candidates["u1"] != .leased)
        #expect(facts.candidates["u1"] == facts.candidates["u2"])
    }

    /// 깨진 실행 임대 표는 레인 루트와 모든 후보를 판정 불가로 만든다.
    @Test func brokenRunnerTableMakesEveryVerdictUndecidable() throws {
        let f = try InventoryFixture(trash: trash)
        _ = try f.writeRunnerFile(Self.runnerID + ".json", "{not json",
                                  modified: Date(timeIntervalSince1970: TimeInterval(InventoryFixture.bootEpoch + 60)))
        let (root, candidates) = members(f)
        let facts = try gatherer(f).safety(laneRoot: root, candidates: candidates)
        #expect(facts.laneRoot == .undecidable)
        #expect(facts.candidates == ["u1": .undecidable, "u2": .undecidable])
    }
}
