import Testing
import Darwin
import Foundation
@testable import CCLaneKit

/// 실행 임대 표의 판독·잠금 구간·쓰기·풀기·정리. 표는 임시 홈 픽스처 안에 있다.
@Suite(.offPool) struct RunnerLeaseTableTests {
    private let trash = FixtureTrash()

    private static let boot = InventoryFixture.bootEpoch
    private static let beforeBoot = Date(timeIntervalSince1970: TimeInterval(InventoryFixture.bootEpoch - 100))
    private static let afterBoot = Date(timeIntervalSince1970: TimeInterval(InventoryFixture.bootEpoch + 100))

    private func fixture() throws -> InventoryFixture { try InventoryFixture(trash: trash) }

    private func table(_ f: InventoryFixture, _ probe: any ProcessProbing = FakeProcessProbe(),
                       budget: Duration = .seconds(5)) -> RunnerLeaseTable {
        RunnerLeaseTable(directory: f.environment.runnerLeasesDirectory, probe: probe,
                         bootEpoch: { Self.boot }, lockBudget: budget)
    }

    private func lease(_ f: InventoryFixture, id: String = RunnerLease.newID(), account: String = "work",
                       holders: [RunnerLease.Holder], via: RunnerLease.Via = .run,
                       label: String? = nil) -> RunnerLease {
        RunnerLease(id: id, account: account, configDir: f.accountDirectory(account), holders: holders,
                    acquiredAtEpoch: 1_790_416_800, via: via, label: label)
    }

    private func names(_ directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    private func exists(_ url: URL) -> Bool {
        if case .absent = FileNode.at(url) { return false }
        return true
    }

    // MARK: - 실제 프로세스

    /// 실제 자식의 pid 와 커널 시작 시각으로 쓴 임대는 산다. 자식을 죽이고 거둔 뒤에는 죽은 임대이고 정리가 지운다.
    @Test func realHolderIsLiveUntilReapedThenSwept() async throws {
        let f = try fixture()
        let children = CensusChildren()
        defer { children.killAndTryReap() }
        let pid = try CensusChildSpawn.spawn("/bin/sleep", arguments: ["30"], environment: [])
        children.track(pid)
        let probe = SystemProcessProbe()
        let start = try #require(probe.startEpochSecond(of: pid))
        let live = lease(f, holders: [RunnerLease.Holder(pid: pid, startEpoch: start)])
        let table = table(f, probe)
        try table.withLock { writer throws(RunnerLeaseTableError) in try writer.write(live) }
        #expect(table.liveLeases() == [live])

        kill(pid, SIGKILL)
        let remaining = await OffPool.runNonThrowing { children.reapAllBlocking(timeout: 10) }
        #expect(remaining.isEmpty, "자식을 거두지 못했다: \(remaining)")
        #expect(table.liveLeases() == [])
        #expect(table.read() == .table([live]), "판독자는 죽은 임대를 지우지 않는다")

        try table.withLock { _ throws(RunnerLeaseTableError) in }
        #expect(table.read() == .table([]))
        #expect(!exists(f.environment.runnerLeasesDirectory.appendingPathComponent(live.id + ".json")))
    }

    // MARK: - 생존 판정

    @Test func livenessNeedsExactStartEpoch() {
        let probe = FakeProcessProbe(alive: [100, 200], starts: [100: 5_000])
        #expect(RunnerLiveness.isLive(RunnerLease.Holder(pid: 100, startEpoch: 5_000), probe: probe))
        #expect(!RunnerLiveness.isLive(RunnerLease.Holder(pid: 100, startEpoch: 5_001), probe: probe))
        // 라우터 판정이 허용하는 15분 배수 차이도 실행 임대에서는 죽음이다.
        #expect(!RunnerLiveness.isLive(RunnerLease.Holder(pid: 100, startEpoch: 5_000 + 3_600), probe: probe))
        // 시작 시각을 읽을 수 없으면 죽음을 증명할 근거가 없다.
        #expect(RunnerLiveness.isLive(RunnerLease.Holder(pid: 200, startEpoch: 1), probe: probe))
        #expect(!RunnerLiveness.isLive(RunnerLease.Holder(pid: 300, startEpoch: 1), probe: probe))
    }

    @Test func leaseLivesWhileAnyHolderLives() throws {
        let f = try fixture()
        let probe = FakeProcessProbe(alive: [100], starts: [100: 5_000])
        let mixed = lease(f, holders: [RunnerLease.Holder(pid: 300, startEpoch: 1),
                                       RunnerLease.Holder(pid: 100, startEpoch: 5_000)])
        #expect(RunnerLiveness.isLive(mixed, probe: probe))
        let dead = lease(f, holders: [RunnerLease.Holder(pid: 300, startEpoch: 1),
                                      RunnerLease.Holder(pid: 100, startEpoch: 4_999)])
        #expect(!RunnerLiveness.isLive(dead, probe: probe))
    }

    // MARK: - 쓰기와 풀기

    /// 쓴 기록은 같은 판독으로 돌아오고, 파일은 모드 600 이며, 임시 파일이 남지 않는다.
    @Test func writeRoundTripsThroughTheReader() throws {
        let f = try fixture()
        let probe = FakeProcessProbe(alive: [100], starts: [100: 5_000])
        let written = lease(f, holders: [RunnerLease.Holder(pid: 100, startEpoch: 5_000)], via: .acquire,
                            label: "nightly")
        let table = table(f, probe)
        let reread = try table.withLock { writer throws(RunnerLeaseTableError) in
            try writer.write(written)
            return writer.read()
        }
        #expect(reread == .table([written]))
        #expect(table.read() == .table([written]))
        let file = f.environment.runnerLeasesDirectory.appendingPathComponent(written.id + ".json")
        #expect(try f.permissions(file.path) == 0o600)
        #expect(try Data(contentsOf: file) == RunnerLease.encode(written))
        #expect(try names(f.environment.runnerLeasesDirectory) == [".lock", written.id + ".json"])
    }

    @Test func encodingFollowsTheRecordShape() throws {
        let f = try fixture()
        let id = String(repeating: "ab", count: 16)
        let record = lease(f, id: id, holders: [RunnerLease.Holder(pid: 42, startEpoch: 1_790_000_123)])
        let text = String(decoding: RunnerLease.encode(record), as: UTF8.self)
        #expect(text == InventoryFixture.runnerLeaseRecord(id: id, configDir: f.accountDirectory("work"),
                                                            holders: [(pid: 42, start: 1_790_000_123)]) + "\n")
    }

    /// 판독이 거부할 기록은 쓰지 않는다.
    @Test func writeRefusesRecordsTheReaderWouldReject() throws {
        let f = try fixture()
        let table = table(f)
        let holder = RunnerLease.Holder(pid: 100, startEpoch: 1)
        let control = lease(f, holders: [holder], label: "a\u{07}b")
        #expect(throws: RunnerLeaseTableError.invalidRecord(why: "label")) {
            try table.withLock { writer throws(RunnerLeaseTableError) in try writer.write(control) }
        }
        let relative = RunnerLease(id: RunnerLease.newID(), account: "work", configDir: "relative/dir",
                                   holders: [holder], acquiredAtEpoch: 1, via: .run, label: nil)
        #expect(throws: RunnerLeaseTableError.invalidRecord(why: "config-dir")) {
            try table.withLock { writer throws(RunnerLeaseTableError) in try writer.write(relative) }
        }
        let empty = lease(f, holders: [])
        #expect(throws: RunnerLeaseTableError.invalidRecord(why: "holders")) {
            try table.withLock { writer throws(RunnerLeaseTableError) in try writer.write(empty) }
        }
        let malformed = lease(f, id: "ABC", holders: [holder])
        #expect(throws: RunnerLeaseTableError.malformedID) {
            try table.withLock { writer throws(RunnerLeaseTableError) in try writer.write(malformed) }
        }
        #expect(try names(f.environment.runnerLeasesDirectory) == [".lock"])
    }

    @Test func removeDeletesByIDAndUnknownIDSucceeds() throws {
        let f = try fixture()
        let probe = FakeProcessProbe(alive: [100], starts: [100: 5_000])
        let kept = lease(f, holders: [RunnerLease.Holder(pid: 100, startEpoch: 5_000)])
        let removed = lease(f, holders: [RunnerLease.Holder(pid: 100, startEpoch: 5_000)])
        let table = table(f, probe)
        try table.withLock { writer throws(RunnerLeaseTableError) in
            try writer.write(kept)
            try writer.write(removed)
        }
        try table.withLock { writer throws(RunnerLeaseTableError) in
            try writer.remove(id: removed.id)
            try writer.remove(id: RunnerLease.newID())
        }
        #expect(table.read() == .table([kept]))
        #expect(throws: RunnerLeaseTableError.malformedID) {
            try table.withLock { writer throws(RunnerLeaseTableError) in try writer.remove(id: "../x") }
        }
    }

    @Test func newIDsAreWellFormedAndDistinct() {
        let ids = (0..<64).map { _ in RunnerLease.newID() }
        #expect(ids.allSatisfy(RunnerLease.isWellFormedID))
        #expect(Set(ids).count == ids.count)
        #expect(!RunnerLease.isWellFormedID(String(repeating: "A", count: 32)))
        #expect(!RunnerLease.isWellFormedID(String(repeating: "a", count: 31)))
    }

    // MARK: - 정리

    /// 정리는 산 임대를 두고 죽은 임대와 죽은 쓰는 쪽의 점 임시 파일을 지우며 `.lock` 은 남긴다.
    @Test func sweepKeepsLiveRemovesDeadAndTempFiles() throws {
        let f = try fixture()
        let liveID = RunnerLease.newID()
        let deadID = RunnerLease.newID()
        try f.writeRunnerLease(id: liveID, configDir: f.accountDirectory("work"), holders: [(pid: 100, start: 5_000)])
        try f.writeRunnerLease(id: deadID, configDir: f.accountDirectory("work"), holders: [(pid: 300, start: 5_000)])
        try f.writeRunnerFile("." + deadID + ".json.tmp.Ab12Cd", "{")
        try f.writeRunnerFile("notes.txt", "사람이 둔 파일")
        let table = table(f, FakeProcessProbe(alive: [100], starts: [100: 5_000]))
        try table.withLock { _ throws(RunnerLeaseTableError) in }
        #expect(try names(f.environment.runnerLeasesDirectory) == [".lock", liveID + ".json", "notes.txt"])
    }

    /// 부팅 전에 쓰인 읽을 수 없는 파일은 지우고, 부팅 뒤의 것은 남겨 표를 판정 불가로 둔다.
    @Test func sweepRemovesPreBootUnreadableButKeepsPostBoot() throws {
        let f = try fixture()
        let old = try f.writeRunnerFile(RunnerLease.newID() + ".json", "not json", modified: Self.beforeBoot)
        let young = try f.writeRunnerFile(RunnerLease.newID() + ".json", "not json", modified: Self.afterBoot)
        let table = table(f)
        try table.withLock { _ throws(RunnerLeaseTableError) in }
        #expect(!exists(old))
        #expect(exists(young))
        #expect(table.read() == .undecidable(.entryUnreadable(path: young.path)))
    }

    /// 부팅 전에 쓰였어도 JSON 으로 읽히는 다른 스키마 기록은 지우지 않는다. 표는 판정 불가이고 결함이 그 경로를 담는다.
    @Test func sweepKeepsPreBootOtherSchema() throws {
        let f = try fixture()
        let id = RunnerLease.newID()
        let text = InventoryFixture.runnerLeaseRecord(id: id, configDir: f.accountDirectory("work"),
                                                      holders: [(pid: 300, start: 1)])
            .replacingOccurrences(of: "cc-lane-run-lease v1", with: "cc-lane-run-lease v2")
        let file = try f.writeRunnerFile(id + ".json", text, modified: Self.beforeBoot)
        let table = table(f)
        try table.withLock { _ throws(RunnerLeaseTableError) in }
        #expect(exists(file))
        let read = table.read()
        #expect(read == .undecidable(.invalidRecord(path: file.path, why: "schema")))
        if case .undecidable(let fault) = read { #expect(fault.path == file.path) }
    }

    // MARK: - 판독

    /// 부팅 뒤에 쓰인 읽을 수 없는 `x.json` 은 표를 막고 격리 명령을 안내한다. 그 이름으로 옮기면 표가 빈다.
    @Test func postBootUnreadableNamesTheQuarantineCommand() throws {
        let f = try fixture()
        let file = try f.writeRunnerFile("x.json", "\u{00}\u{01}", modified: Self.afterBoot)
        let table = table(f)
        guard case .undecidable(let fault) = table.read() else {
            Issue.record("부팅 뒤의 읽을 수 없는 파일이 표를 막지 않았다")
            return
        }
        #expect(fault == .entryUnreadable(path: file.path))
        #expect(fault.describe.contains("mv '\(file.path)' '\(file.path).quarantine'"))
        try FileManager.default.moveItem(atPath: file.path, toPath: file.path + ".quarantine")
        #expect(table.read() == .table([]))
    }

    /// 부팅 시각을 모르면 읽을 수 없는 파일은 언제 쓰였든 표를 막는다.
    @Test func unknownBootKeepsUnreadableUndecidable() throws {
        let f = try fixture()
        let file = try f.writeRunnerFile(RunnerLease.newID() + ".json", "", modified: Self.beforeBoot)
        let table = RunnerLeaseTable(directory: f.environment.runnerLeasesDirectory, probe: FakeProcessProbe(),
                                     bootEpoch: { nil })
        #expect(table.read() == .undecidable(.entryUnreadable(path: file.path)))
    }

    /// 검증에 걸리는 기록은 언제 쓰였든 표를 판정 불가로 둔다.
    @Test(arguments: [
        ("id-mismatch", "id-mismatch"),
        ("empty-holders", "holders"),
        ("fractional-pid", "holders"),
        ("string-start", "holders"),
        ("relative-config-dir", "config-dir"),
        ("unknown-via", "via"),
        ("fractional-acquired", "acquired-at"),
        ("not-object", "not-object"),
    ])
    func invalidRecordsAreUndecidable(_ shape: String, _ why: String) throws {
        let f = try fixture()
        let id = RunnerLease.newID()
        let base = InventoryFixture.runnerLeaseRecord(id: id, configDir: f.accountDirectory("work"),
                                                      holders: [(pid: 100, start: 5_000)])
        let text: String
        switch shape {
        case "id-mismatch": text = base.replacingOccurrences(of: id, with: RunnerLease.newID())
        case "empty-holders": text = base.replacingOccurrences(of: "{\"pid\":100,\"start_epoch\":5000}", with: "")
        case "fractional-pid": text = base.replacingOccurrences(of: "\"pid\":100", with: "\"pid\":100.5")
        case "string-start": text = base.replacingOccurrences(of: "\"start_epoch\":5000", with: "\"start_epoch\":\"5000\"")
        case "relative-config-dir":
            text = base.replacingOccurrences(of: f.accountDirectory("work"), with: "relative/work")
        case "unknown-via": text = base.replacingOccurrences(of: "\"via\":\"run\"", with: "\"via\":\"router\"")
        case "fractional-acquired":
            text = base.replacingOccurrences(of: "\"acquired_at_epoch\":1790416800", with: "\"acquired_at_epoch\":1.5")
        default: text = "[1, 2]"
        }
        #expect(text != base || shape == "not-object")
        let file = try f.writeRunnerFile(id + ".json", text, modified: Self.beforeBoot)
        #expect(table(f).read() == .undecidable(.invalidRecord(path: file.path, why: why)))
    }

    /// 점 이름과 `.json` 으로 끝나지 않는 이름은 나열하지 않는다.
    @Test func readerListsOnlyRecordNames() throws {
        let f = try fixture()
        let id = RunnerLease.newID()
        try f.writeRunnerLease(id: id, configDir: f.accountDirectory("work"), holders: [(pid: 100, start: 5_000)])
        try f.writeRunnerFile(".lock", "")
        try f.writeRunnerFile(".other.json", "not json")
        try f.writeRunnerFile("old.json.quarantine", "not json")
        try f.writeRunnerFile("notes.txt", "not json")
        guard case .table(let leases) = table(f).read() else {
            Issue.record("기록 이름이 아닌 파일이 표를 막았다")
            return
        }
        #expect(leases.map(\.id) == [id])
    }

    @Test func directoryDispositions() throws {
        let f = try fixture()
        let table = table(f)
        #expect(table.read() == .table([]))
        let directory = f.environment.runnerLeasesDirectory
        try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("file".utf8).write(to: directory)
        #expect(table.read() == .undecidable(.notADirectory(path: directory.path)))
        #expect(throws: RunnerLeaseTableError.notADirectory(path: directory.path)) {
            try table.withLock { _ throws(RunnerLeaseTableError) in }
        }
    }

    // MARK: - 잠금 구간

    /// 다른 쪽이 `.lock` 을 쥐고 있으면 주입한 예산 뒤 잠금 시간 초과로 끝나고 클로저를 부르지 않는다.
    @Test func heldLockTimesOutAfterBudget() async throws {
        let f = try fixture()
        let table = table(f, budget: .milliseconds(300))
        try table.withLock { _ throws(RunnerLeaseTableError) in }
        let script = try FlockHelper.materialize(trash: trash)
        let holder = try await FlockHelper.startHolder(scriptURL: script, lockPath: table.lockFile.path, seconds: 30)
        defer {
            kill(holder.processIdentifier, SIGKILL)
            holder.release()
        }
        let outcome = await OffPool.runNonThrowing { () -> (error: RunnerLeaseTableError?, ran: Bool) in
            var ran = false
            do throws(RunnerLeaseTableError) {
                try table.withLock { _ throws(RunnerLeaseTableError) in ran = true }
                return (nil, ran)
            } catch {
                return (error, ran)
            }
        }
        #expect(outcome.error == .lockTimeout(path: table.lockFile.path))
        #expect(!outcome.ran)
        kill(holder.processIdentifier, SIGKILL)
        await holder.reap()
    }

    /// 새로 만든 디렉터리는 700, 잠금 파일은 600 이다. 이미 있던 디렉터리의 모드는 바꾸지 않는다.
    @Test func modesOfCreatedAndExistingDirectories() throws {
        let fresh = try fixture()
        try table(fresh).withLock { _ throws(RunnerLeaseTableError) in }
        let leases = fresh.environment.runnerLeasesDirectory
        #expect(try fresh.permissions(leases.path) == 0o700)
        #expect(try fresh.permissions(leases.deletingLastPathComponent().path) == 0o700)
        #expect(try fresh.permissions(leases.appendingPathComponent(".lock").path) == 0o600)

        let existing = try fixture()
        let parent = existing.environment.runnerLeasesDirectory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
        try table(existing).withLock { _ throws(RunnerLeaseTableError) in }
        #expect(try existing.permissions(parent.path) == 0o755)
        #expect(try existing.permissions(existing.environment.runnerLeasesDirectory.path) == 0o700)
    }

    /// 쓰기·풀기·정리는 cc-cmds 의 상태 디렉터리를 만들지 않는다.
    @Test func writingCreatesNothingUnderCCCmds() throws {
        let f = try fixture()
        let ccCmds = f.environment.leasesDirectory.deletingLastPathComponent().deletingLastPathComponent()
        #expect(ccCmds.lastPathComponent == "cc-cmds")
        #expect(!exists(ccCmds))
        let record = lease(f, holders: [RunnerLease.Holder(pid: 300, startEpoch: 1)])
        let table = table(f)
        try table.withLock { writer throws(RunnerLeaseTableError) in try writer.write(record) }
        try table.withLock { writer throws(RunnerLeaseTableError) in try writer.remove(id: record.id) }
        #expect(!exists(ccCmds))
    }

    /// 쓰기·풀기·정리는 라우터 임대 디렉터리를 건드리지 않는다 — 죽은 라우터 임대도 그대로 남는다.
    @Test func writingLeavesTheRouterDirectoryAlone() throws {
        let f = try fixture()
        let router = try f.writeLease(run: "run-1", lineage: "main", configDir: f.accountDirectory("work"),
                                      holders: [(pid: 300, fp: InventoryFixture.fingerprint)])
        try Data("garbage".utf8).write(to: f.environment.leasesDirectory.appendingPathComponent(".tmp.lease"))
        let before = try names(f.environment.leasesDirectory)
        let bytes = try Data(contentsOf: router)
        let record = lease(f, holders: [RunnerLease.Holder(pid: 300, startEpoch: 1)])
        let table = table(f)
        try table.withLock { writer throws(RunnerLeaseTableError) in try writer.write(record) }
        try table.withLock { _ throws(RunnerLeaseTableError) in }
        #expect(try names(f.environment.leasesDirectory) == before)
        #expect(try Data(contentsOf: router) == bytes)
    }
}
