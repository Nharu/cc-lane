import Testing
import Darwin
import Foundation
@testable import CCLaneKit

/// 프로세스 관측을 센다. 환경 대조가 막은 동사가 holder 검사까지 가지 않았는지 본다.
final class CountingProcessProbe: ProcessProbing, @unchecked Sendable {
    private let lock = NSLock()
    private let base: FakeProcessProbe
    private var count = 0

    init(_ base: FakeProcessProbe) { self.base = base }

    var calls: Int { lock.withLock { count } }

    func isAlive(_ pid: pid_t) -> Bool {
        lock.withLock { count += 1 }
        return base.isAlive(pid)
    }

    func startEpochSecond(of pid: pid_t) -> Int64? {
        lock.withLock { count += 1 }
        return base.startEpochSecond(of: pid)
    }
}

/// 한 번만 실행하는 훅. 임대를 쓴 직후의 틈에 상태를 한 번 바꾼다.
final class OnceHook: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private let body: @Sendable (RunnerLease) -> Void

    init(_ body: @escaping @Sendable (RunnerLease) -> Void) { self.body = body }

    func callAsFunction(_ lease: RunnerLease) {
        let first = lock.withLock { () -> Bool in
            defer { fired = true }
            return !fired
        }
        if first { body(lease) }
    }
}

/// `cc-lane lease …`·`cc-lane run` 의 판정 핵심. cc-cmds 상태가 없는 임시 홈에서, 환경 대조는 통과로 주입한다.
@Suite(.offPool) struct RunnerCommandCoreTests {
    private typealias F = RunnerPickFixture
    private let trash = FixtureTrash()

    /// 이 프로세스 대신 쓰는 자기 pid. 가짜 관측에서만 산다.
    private static let me: pid_t = 4000
    private static let probe = FakeProcessProbe(alive: [500, 501, 502, me],
                                                starts: [500: 100, 501: 101, 502: 102, me: 103])

    struct Rig: Sendable {
        let usage: UsageFixture
        var environment: InventoryEnvironment { usage.environment.inventory }
        func dir(_ id: String) -> String { usage.inventory.accountDirectory(id) }
        var recordFile: URL { usage.environment.usageDirectory.appendingPathComponent("borrow.json") }

        /// 인벤토리 계정 행. 디렉터리는 임시 홈 아래다. 예약 행과 발행 전용 행은 인벤토리 규칙대로 무인 꺼짐이다.
        func account(_ id: String, reserved: Bool = false, unattended: String = "enabled",
                     publishOnly: Bool = false) -> String {
            InventoryFixture.account(id, dir(id), reserved: reserved,
                                     unattended: reserved || publishOnly ? "disabled" : unattended,
                                     publishOnly: publishOnly ? "true" : nil)
        }

        func writeInventory(_ rows: [String]) throws {
            try usage.inventory.write(InventoryFixture.document(rows))
        }

        func writeUsage(_ rows: [String]) throws {
            try usage.writeUsage(String(decoding: F.usage(rows), as: UTF8.self))
        }
    }

    /// 두 계정 a(여유 큼)·b 와 신선한 사용량.
    private func rig() throws -> Rig {
        let rig = Rig(usage: try UsageFixture(trash: trash))
        try rig.writeInventory([rig.account("a"), rig.account("b")])
        try rig.writeUsage([F.row("a", five: 0.1, seven: 0.1), F.row("b", five: 0.5, seven: 0.5)])
        return rig
    }

    private func core(_ rig: Rig, probe: any ProcessProbing = Self.probe, matched: Bool = true,
                      budget: Duration = .seconds(5),
                      afterWrite: @escaping @Sendable (RunnerLease) -> Void = { _ in }) -> RunnerCommandCore {
        RunnerCommandCore(environment: rig.usage.environment, xdgStateHome: nil, xdgConfigHome: nil,
                          launchd: { _ in matched ? .value("") : .value("/elsewhere") },
                          app: { .valid(BorrowAppEnvironment(xdgStateHome: nil, xdgConfigHome: nil)) },
                          probe: probe, selfPID: Self.me, bootEpoch: { InventoryFixture.bootEpoch },
                          now: { F.now }, lockBudget: budget, afterWrite: afterWrite)
    }

    private func table(_ rig: Rig, budget: Duration = .seconds(5)) -> RunnerLeaseTable {
        RunnerLeaseTable(directory: rig.environment.runnerLeasesDirectory, probe: Self.probe,
                         bootEpoch: { InventoryFixture.bootEpoch }, lockBudget: budget)
    }

    private func leases(_ rig: Rig) -> [RunnerLease] {
        guard case .table(let leases) = table(rig).read() else { return [] }
        return leases
    }

    private func exists(_ url: URL) -> Bool {
        if case .absent = FileNode.at(url) { return false }
        return true
    }

    private static func leaseID(_ report: RunnerCommandCore.Report) -> String? {
        report.out.first.flatMap { $0.hasPrefix("CC_LANE_LEASE=") ? String($0.dropFirst(14)) : nil }
    }

    // MARK: acquire

    /// 고른 계정으로 세 줄을 이 순서로 내고, holder 를 단 `acquire` 임대를 쓴다.
    @Test func acquirePrintsThreeLinesAndWritesTheLease() throws {
        let rig = try rig()
        let report = core(rig).acquire(holder: "500", account: nil, label: "e2e", json: false)
        #expect(report.exit == 0)
        #expect(report.err == [])
        let id = try #require(Self.leaseID(report))
        #expect(report.out == ["CC_LANE_LEASE=\(id)", "CC_LANE_ACCOUNT=a", "CLAUDE_CONFIG_DIR=\(rig.dir("a"))"])
        let written = try #require(leases(rig).first)
        #expect(leases(rig).count == 1)
        #expect(written.id == id)
        #expect(written.holders == [RunnerLease.Holder(pid: 500, startEpoch: 100)])
        #expect(written.via == .acquire)
        #expect(written.label == "e2e")
    }

    /// `--json` 은 객체 한 줄이다.
    @Test func acquireJSONPrintsOneObject() throws {
        let rig = try rig()
        let report = core(rig).acquire(holder: "500", account: nil, label: nil, json: true)
        #expect(report.exit == 0)
        #expect(report.out.count == 1)
        guard case .object(let object) = try CanonJSON.parse(Data(try #require(report.out.first).utf8)) else {
            Issue.record("객체가 아니다")
            return
        }
        func text(_ key: String) -> String? {
            if case .present(.string(let value)) = object.get(key) { return value.value }
            return nil
        }
        #expect(text("schema") == "cc-lane-lease-grant v1")
        #expect(text("account") == "a")
        #expect(text("config_dir") == rig.dir("a"))
        #expect(text("lease") == leases(rig).first?.id)
    }

    /// 지정한 계정은 여유가 작아도 그대로 따른다.
    @Test func acquireHonoursTheNamedAccount() throws {
        let rig = try rig()
        let report = core(rig).acquire(holder: "500", account: "b", label: nil, json: false)
        #expect(report.exit == 0)
        #expect(report.out.dropFirst().first == "CC_LANE_ACCOUNT=b")
    }

    /// `--holder` 가 없거나 정수가 아니면 사용법 오류이고, 표에 닿지 않는다.
    @Test func missingOrMalformedHolderIsUsage() throws {
        let rig = try rig()
        for holder in [nil, "abc", ""] as [String?] {
            let report = core(rig).acquire(holder: holder, account: nil, label: nil, json: false)
            #expect(report.exit == 2, "\(String(describing: holder))")
            #expect(report.out == [])
        }
        #expect(!exists(rig.environment.runnerLeasesDirectory))
    }

    /// 죽은 pid, 1 이하, 자기 pid 는 holder 가 될 수 없다.
    @Test func badHoldersAreRefused() throws {
        let rig = try rig()
        for holder in ["600", "1", "0", "-3", String(Self.me)] {
            let report = core(rig).acquire(holder: holder, account: nil, label: nil, json: false)
            #expect(report.exit == 1, "\(holder)")
            #expect(report.err == ["cc-lane: 거부: bad-holder"], "\(holder)")
            #expect(report.out == [])
        }
        #expect(leases(rig) == [])
    }

    /// 고를 계정이 없으면 75 이고, `--json` 이어도 stdout 은 비어 있다.
    @Test func noCandidateIsRetryable() throws {
        let rig = try rig()
        try rig.writeInventory([rig.account("home", reserved: true)])
        for json in [false, true] {
            let report = core(rig).acquire(holder: "500", account: nil, label: nil, json: json)
            #expect(report.exit == 75)
            #expect(report.out == [])
            #expect(report.err == ["cc-lane: 거부: no-candidate"])
        }
        var called = false
        let run = core(rig).run(account: nil, label: nil) { _ in
            called = true
            return ENOENT
        }
        #expect(run.exit == 75)
        #expect(!called)
        #expect(leases(rig) == [])
    }

    /// 다른 쪽이 잠금을 쥐고 있으면 주입한 예산 뒤 75 lock-timeout 이다.
    @Test func heldLockIsRetryable() async throws {
        let rig = try rig()
        let table = table(rig)
        try table.withLock { _ throws(RunnerLeaseTableError) in }
        let script = try FlockHelper.materialize(trash: trash)
        let holder = try await FlockHelper.startHolder(scriptURL: script, lockPath: table.lockFile.path, seconds: 30)
        defer {
            kill(holder.processIdentifier, SIGKILL)
            holder.release()
        }
        let core = core(rig, budget: .milliseconds(300))
        let report = await OffPool.runNonThrowing {
            core.acquire(holder: "500", account: nil, label: nil, json: true)
        }
        #expect(report.exit == 75)
        #expect(report.out == [])
        #expect(report.err == ["cc-lane: 거부: lock-timeout \(table.lockFile.path)"])
        kill(holder.processIdentifier, SIGKILL)
        await holder.reap()
    }

    // MARK: 거부 목록

    struct RefusalCase: Sendable, CustomTestStringConvertible {
        let name: String
        let account: String?
        let label: String?
        let lines: @Sendable (Rig) -> [String]
        let lease: Int32
        let run: Int32
        let arrange: @Sendable (Rig) throws -> Void
        var testDescription: String { name }
    }

    static let refusalCases: [RefusalCase] = [
        RefusalCase(name: "unknown-account", account: "missing", label: nil,
                    lines: { _ in ["cc-lane: 거부: unknown-account"] }, lease: 1, run: 125, arrange: { _ in }),
        RefusalCase(name: "reserved", account: "home", label: nil,
                    lines: { _ in ["cc-lane: 거부: reserved"] }, lease: 1, run: 125,
                    arrange: { rig in try rig.writeInventory([rig.account("a"), rig.account("home", reserved: true)]) }),
        RefusalCase(name: "publish-only", account: "pub", label: nil,
                    lines: { _ in ["cc-lane: 거부: publish-only"] }, lease: 1, run: 125,
                    arrange: { rig in try rig.writeInventory([rig.account("a"), rig.account("pub", publishOnly: true)]) }),
        RefusalCase(name: "draining", account: "old", label: nil,
                    lines: { _ in ["cc-lane: 거부: draining"] }, lease: 1, run: 125,
                    arrange: { rig in try rig.writeInventory([rig.account("a"), rig.account("old", unattended: "draining")]) }),
        RefusalCase(name: "control-character", account: nil, label: "x\u{1}y",
                    lines: { _ in ["cc-lane: 거부: control-character"] }, lease: 1, run: 125, arrange: { _ in }),
        RefusalCase(name: "inventory-unreadable", account: nil, label: nil,
                    lines: { rig in ["cc-lane: 거부: inventory-unreadable \(rig.environment.inventoryFile.path)"] },
                    lease: 1, run: 125, arrange: { rig in try rig.usage.inventory.write("{") }),
        RefusalCase(name: "record-unreadable", account: nil, label: nil,
                    lines: { rig in ["cc-lane: 거부: record-unreadable \(rig.recordFile.path)"] },
                    lease: 1, run: 125, arrange: { rig in try Data("{".utf8).write(to: rig.recordFile) }),
        RefusalCase(name: "donor-borrowed", account: "a", label: nil,
                    lines: { _ in ["cc-lane: 거부: donor-borrowed"] }, lease: 75, run: 75,
                    arrange: { rig in
                        try BorrowRecordFile(url: rig.recordFile).write(F.record(
                            .borrowed(.steady), donor: BorrowGroupMember(id: "a", configDir: rig.dir("a")), group: []))
                    }),
    ]

    /// 거부마다 토큰 줄과 두 종료 코드. stdout 은 비고 임대는 남지 않는다.
    @Test(arguments: refusalCases)
    func refusalsCarryTokenAndCode(_ row: RefusalCase) throws {
        let rig = try rig()
        try row.arrange(rig)
        let acquire = core(rig).acquire(holder: "500", account: row.account, label: row.label, json: true)
        #expect(acquire.exit == row.lease)
        #expect(acquire.out == [])
        #expect(acquire.err == row.lines(rig))
        let run = core(rig).run(account: row.account, label: row.label) { _ in 0 }
        #expect(run.exit == row.run)
        #expect(run.err == row.lines(rig))
        #expect(leases(rig) == [])
    }

    /// 판정할 수 없는 실행 임대 표는 1 table-undecidable 이고 그 경로를 단다.
    @Test func undecidableRunnerTableRefuses() throws {
        let rig = try rig()
        let directory = rig.environment.runnerLeasesDirectory
        try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("file".utf8).write(to: directory)
        let acquire = core(rig).acquire(holder: "500", account: nil, label: nil, json: false)
        #expect(acquire.exit == 1)
        #expect(acquire.err.first == "cc-lane: 거부: table-undecidable \(directory.path)")
        let run = core(rig).run(account: nil, label: nil) { _ in 0 }
        #expect(run.exit == 125)
        let list = core(rig).list(json: false)
        #expect(list.exit == 1)
        #expect(list.err.first == "cc-lane: 거부: table-undecidable \(directory.path)")
    }

    /// 자기 pid 의 시작 시각을 읽지 못하면 run 은 125 bad-holder 다.
    @Test func runWithoutOwnStartTimeIsRefused() throws {
        let rig = try rig()
        let report = core(rig, probe: FakeProcessProbe(alive: [Self.me])).run(account: nil, label: nil) { _ in 0 }
        #expect(report.exit == 125)
        #expect(report.err == ["cc-lane: 거부: bad-holder"])
    }

    // MARK: run

    /// exec 는 임대 파일이 생긴 뒤에만 불리고, holder 는 주입한 자기 pid 이며, 세 변수를 이 순서로 받는다.
    /// exec 가 돌아오면 임대를 지우고 `ENOENT` 는 127, 그 밖은 126 이다.
    @Test(arguments: [(ENOENT, Int32(127), "not-found"), (EACCES, Int32(126), "not-executable")])
    func runWritesTheLeaseBeforeExecAndClearsItOnFailure(_ failure: Int32, _ code: Int32, _ token: String) throws {
        let rig = try rig()
        var seen: RunnerCommandCore.RunLaunch?
        var during: [RunnerLease] = []
        let report = core(rig).run(account: nil, label: "job") { launch in
            seen = launch
            during = leases(rig)
            return failure
        }
        let launch = try #require(seen)
        #expect(during.map(\.id) == [launch.lease])
        #expect(during.first?.holders == [RunnerLease.Holder(pid: Self.me, startEpoch: 103)])
        #expect(during.first?.via == .run)
        #expect(during.first?.label == "job")
        #expect(launch.account == "a")
        #expect(launch.variables.map(\.name) == ["CLAUDE_CONFIG_DIR", "CC_LANE_LEASE", "CC_LANE_ACCOUNT"])
        #expect(launch.variables.map(\.value) == [rig.dir("a"), launch.lease, "a"])
        #expect(report.exit == code)
        #expect(report.err == ["cc-lane: 거부: \(token)"])
        #expect(leases(rig) == [])
    }

    // MARK: 공유

    /// 지정한 계정을 이미 산 임대가 쓰면 함께 쓰고 stderr 에 한 줄을 낸다. cc-lane 이 고를 때는 내지 않는다.
    @Test func namedAccountInUseIsSharedWithANotice() throws {
        let rig = try rig()
        try rig.usage.inventory.writeRunnerLease(id: RunnerLease.newID(), account: "b", configDir: rig.dir("b"),
                                                 holders: [(pid: 501, start: 101)])
        let named = core(rig).acquire(holder: "500", account: "b", label: nil, json: false)
        #expect(named.exit == 0)
        #expect(named.err == [RunnerCommandCore.sharedNotice(account: "b", count: 1)])
        #expect(named.err == ["cc-lane: b 는 이미 실행 1건이 쓰고 있다 — 함께 쓴다"])
        var notices: [String] = []
        _ = core(rig).run(account: "b", label: nil) { launch in
            notices = launch.notices
            return ENOENT
        }
        #expect(notices == [RunnerCommandCore.sharedNotice(account: "b", count: 2)])
        let chosen = core(rig).acquire(holder: "502", account: nil, label: nil, json: false)
        #expect(chosen.err == [])
    }

    /// 산 점유가 적은 계정이 먼저이고, holder 가 죽으면 그 계정이 다시 골린다.
    @Test func deadHolderFreesTheAccountForTheNextChoice() throws {
        let rig = try rig()
        #expect(core(rig).acquire(holder: "500", account: nil, label: nil, json: false).out.dropFirst().first
                == "CC_LANE_ACCOUNT=a")
        #expect(core(rig).acquire(holder: "501", account: nil, label: nil, json: false).out.dropFirst().first
                == "CC_LANE_ACCOUNT=b")
        let without500 = FakeProcessProbe(alive: [501, 502, Self.me], starts: [501: 101, 502: 102, Self.me: 103])
        #expect(core(rig, probe: without500).acquire(holder: "502", account: nil, label: nil, json: false)
                .out.dropFirst().first == "CC_LANE_ACCOUNT=a")
    }

    // MARK: 환경 대조

    /// 대조가 실패하면 거부 줄과 점검 줄을 내고 1(run 은 125)로 끝난다. holder 검사·고르기·exec 에 가지 않고
    /// 실행 임대 디렉터리를 만들지 않는다.
    @Test func environmentMismatchStopsBeforeAnyIO() throws {
        let usage = try UsageFixture(trash: trash)
        let rig = Rig(usage: usage)
        try rig.writeInventory([rig.account("a")])
        let probe = CountingProcessProbe(Self.probe)
        let core = core(rig, probe: probe, matched: false)
        var called = false
        let reports = [
            (core.acquire(holder: "500", account: nil, label: nil, json: false), Int32(1)),
            (core.run(account: nil, label: nil) { _ in
                called = true
                return 0
            }, Int32(125)),
            (core.release(id: RunnerLease.newID()), Int32(1)),
            (core.list(json: false), Int32(1)),
        ]
        for (report, code) in reports {
            #expect(report.exit == code)
            #expect(report.out == [])
            #expect(report.err.first == "cc-lane: 거부: environment-mismatch")
            #expect(report.err.count > 1)
        }
        #expect(!called)
        #expect(probe.calls == 0)
        #expect(!exists(rig.environment.runnerLeasesDirectory))
        #expect(!exists(rig.environment.runnerLeasesDirectory.deletingLastPathComponent()))
    }

    /// cc-cmds 상태가 없는 기기에서 동사를 돌려도 cc-cmds 상태 디렉터리는 생기지 않는다.
    @Test func verbsLeaveCCCmdsAbsent() throws {
        let rig = try rig()
        let state = rig.environment.ccCmdsStateDirectory
        #expect(CCCmdsPresence.probe(stateDirectory: state) == .absent)
        let acquired = core(rig).acquire(holder: "500", account: nil, label: nil, json: false)
        _ = core(rig).run(account: nil, label: nil) { _ in ENOENT }
        _ = core(rig).list(json: true)
        _ = core(rig).release(id: try #require(Self.leaseID(acquired)))
        #expect(CCCmdsPresence.probe(stateDirectory: state) == .absent)
    }

    // MARK: 다시 읽기

    private func borrowHook(_ rig: Rig) -> OnceHook {
        let file = rig.recordFile
        return OnceHook { lease in
            try? BorrowRecordFile(url: file).write(F.record(
                .intent(.admit), donor: BorrowGroupMember(id: lease.account, configDir: lease.configDir), group: []))
        }
    }

    /// 쓴 뒤 다시 읽을 때 차용 의도가 그 계정을 잡았으면 임대를 지우고, 고른 경우는 다른 계정을 다시 고른다.
    @Test func rereadRollsBackWhenTheAccountBecameADonor() throws {
        let rig = try rig()
        let hook = borrowHook(rig)
        let report = core(rig, afterWrite: { hook($0) }).acquire(holder: "500", account: nil, label: nil, json: false)
        #expect(report.exit == 0)
        #expect(report.out.dropFirst().first == "CC_LANE_ACCOUNT=b")
        #expect(leases(rig).map(\.account) == ["b"])
    }

    /// 지정한 계정이 그 틈에 기증자가 되면 75 donor-borrowed 이고 임대는 남지 않는다.
    @Test func rereadRefusesTheNamedDonor() throws {
        let rig = try rig()
        let hook = borrowHook(rig)
        let report = core(rig, afterWrite: { hook($0) }).acquire(holder: "500", account: "a", label: nil, json: false)
        #expect(report.exit == 75)
        #expect(report.err == ["cc-lane: 거부: donor-borrowed"])
        #expect(leases(rig) == [])
    }

    /// 지정한 계정이 그 틈에 발행 전용이 되면 1 publish-only 이고 임대는 남지 않는다.
    @Test func rereadRefusesTheNamedAccountTurnedPublishOnly() throws {
        let rig = try rig()
        let inventory = rig.usage.inventory
        let rows = [rig.account("a", publishOnly: true), rig.account("b")]
        let hook = OnceHook { _ in try? inventory.write(InventoryFixture.document(rows)) }
        let report = core(rig, afterWrite: { hook($0) }).acquire(holder: "500", account: "a", label: nil, json: false)
        #expect(report.exit == 1)
        #expect(report.err == ["cc-lane: 거부: publish-only"])
        #expect(leases(rig) == [])
    }

    // MARK: list·release

    /// 산 실행 임대마다 탭 구분 한 줄. 라우터 표가 없으면 라우터 문구는 어디에도 없다.
    @Test func listShowsLiveLeasesWithoutRouterText() throws {
        let rig = try rig()
        let id = try #require(Self.leaseID(core(rig).acquire(holder: "500", account: nil, label: "e2e", json: false)))
        let report = core(rig).list(json: false)
        #expect(report.exit == 0)
        #expect(report.err == [])
        #expect(report.out == ["a\tacquire\t\(id)\t500\te2e"])
        let json = core(rig).list(json: true)
        #expect(json.out.count == 1)
        guard case .array(let rows) = try CanonJSON.parse(Data(try #require(json.out.first).utf8)) else {
            Issue.record("배열이 아니다")
            return
        }
        #expect(rows.count == 1)
        for line in report.out + report.err + json.out + json.err {
            #expect(!line.localizedCaseInsensitiveContains("router"))
            #expect(!line.contains("라우터"))
        }
    }

    /// 산 임대가 없으면 빈 출력과 0 이다.
    @Test func emptyListIsSilent() throws {
        let rig = try rig()
        #expect(core(rig).list(json: false) == RunnerCommandCore.Report())
        #expect(core(rig).list(json: true).out == ["[]"])
    }

    /// release 는 아무것도 내지 않고, 없는 id 도 0 이며, 꼴이 잘못된 id 는 2 다.
    @Test func releaseRemovesSilently() throws {
        let rig = try rig()
        let id = try #require(Self.leaseID(core(rig).acquire(holder: "500", account: nil, label: nil, json: false)))
        #expect(core(rig).release(id: id) == RunnerCommandCore.Report())
        #expect(leases(rig) == [])
        #expect(core(rig).release(id: id) == RunnerCommandCore.Report())
        let malformed = core(rig).release(id: "nope")
        #expect(malformed.exit == 2)
        #expect(malformed.out == [])
    }
}
