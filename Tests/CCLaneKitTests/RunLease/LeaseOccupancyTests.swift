import Testing
import Darwin
import Foundation
@testable import CCLaneKit

/// 계정마다 산 라우터 `grant` 와 산 실행 임대를 더한 점유 수.
@Suite(.offPool) struct LeaseOccupancyTests {
    private let trash = FixtureTrash()

    /// 라우터 지문을 UTC 로 읽은 시각. 가짜 관측이 이 값을 시작 시각으로 돌려주면 라우터 임대가 산다.
    private static var recordedStart: Int64 { ProcessFingerprint.wallClockSeconds(InventoryFixture.fingerprint)! }

    private func occupancy(_ f: InventoryFixture, _ probe: FakeProcessProbe) -> LeaseOccupancy {
        LeaseOccupancy(inventory: f.environment, probe: probe, bootEpoch: { InventoryFixture.bootEpoch })
    }

    @Test func countsLiveRouterGrantsAndLiveRunnerLeasesPerAccount() throws {
        let f = try InventoryFixture(trash: trash)
        let start = Self.recordedStart
        let probe = FakeProcessProbe(alive: [100, 200], starts: [100: start, 200: 7])
        let fp = InventoryFixture.fingerprint
        try f.writeLease(run: "run-1", lineage: "a", configDir: f.accountDirectory("work"),
                         holders: [(pid: 100, fp: fp)], account: "work")
        // 대기 예약은 계정을 쓰고 있지 않다.
        try f.writeLease(run: "run-1", lineage: "b", configDir: f.accountDirectory("work"),
                         holders: [(pid: 100, fp: fp)], kind: "wait", account: "work")
        // 죽은 부여는 세지 않는다.
        try f.writeLease(run: "run-2", lineage: "a", configDir: f.accountDirectory("spare"),
                         holders: [(pid: 300, fp: fp)], account: "spare")
        try f.writeRunnerLease(id: RunnerLease.newID(), configDir: f.accountDirectory("work"),
                               holders: [(pid: 100, start: start)])
        try f.writeRunnerLease(id: RunnerLease.newID(), configDir: f.accountDirectory("work"),
                               holders: [(pid: 300, start: 1), (pid: 100, start: start)])
        try f.writeRunnerLease(id: RunnerLease.newID(), account: "spare", configDir: f.accountDirectory("spare"),
                               holders: [(pid: 200, start: 7)])
        // 시작 시각이 다른 보유자는 pid 가 살아 있어도 죽은 임대다.
        try f.writeRunnerLease(id: RunnerLease.newID(), account: "spare", configDir: f.accountDirectory("spare"),
                               holders: [(pid: 200, start: 8)])
        #expect(occupancy(f, probe).counts() == ["work": 3, "spare": 1])
    }

    @Test func bothTablesAbsentIsEmpty() throws {
        let f = try InventoryFixture(trash: trash)
        #expect(occupancy(f, FakeProcessProbe()).counts() == [:])
    }

    @Test func undecidableRouterTableIsNil() throws {
        let f = try InventoryFixture(trash: trash)
        try FileManager.default.createDirectory(at: f.environment.leasesDirectory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: f.environment.leasesDirectory.appendingPathComponent("broken.lease"))
        try f.writeRunnerLease(id: RunnerLease.newID(), configDir: f.accountDirectory("work"),
                               holders: [(pid: 100, start: 5)])
        #expect(occupancy(f, FakeProcessProbe(alive: [100], starts: [100: 5])).counts() == nil)
    }

    @Test func undecidableRunnerTableIsNil() throws {
        let f = try InventoryFixture(trash: trash)
        try f.writeLease(run: "run-1", lineage: "a", configDir: f.accountDirectory("work"),
                         holders: [(pid: 100, fp: InventoryFixture.fingerprint)])
        try f.writeRunnerFile(RunnerLease.newID() + ".json", "not json")
        #expect(occupancy(f, FakeProcessProbe(alive: [100], starts: [100: Self.recordedStart])).counts() == nil)
    }

    /// 운영 초기화는 환경의 실행 임대 디렉터리를 읽고 커널에 직접 묻는다.
    @Test func packageInitReadsTheRunnerDirectory() throws {
        let f = try InventoryFixture(trash: trash)
        let elsewhere = URL(fileURLWithPath: f.home, isDirectory: true)
            .appendingPathComponent("elsewhere", isDirectory: true)
        let environment = InventoryEnvironment(home: f.home, inventoryFile: f.environment.inventoryFile,
                                               leasesDirectory: f.environment.leasesDirectory,
                                               runnerLeasesDirectory: elsewhere)
        let pid = getpid()
        let start = try #require(SystemProcessProbe().startEpochSecond(of: pid))
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let id = RunnerLease.newID()
        let text = InventoryFixture.runnerLeaseRecord(id: id, configDir: f.accountDirectory("work"),
                                                      holders: [(pid: Int(pid), start: start)]) + "\n"
        try Data(text.utf8).write(to: elsewhere.appendingPathComponent(id + ".json"))
        #expect(LeaseOccupancy(inventory: environment).counts() == ["work": 1])
        #expect(LeaseOccupancy(inventory: f.environment).counts() == [:])
    }
}
