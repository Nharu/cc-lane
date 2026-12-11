import Testing
import Foundation
@testable import CCLaneKit

/// cc-cmds 라우터 임대 표의 읽기 전용 판독. 표는 임시 홈 아래의 픽스처이고 기록은 라우터가 쓰는 모양이다.
@Suite struct RouterLeaseTableTests {
    private let trash = FixtureTrash()

    /// 라우터가 부여 하나에 쓰는 기록 한 줄. cc-cmds `plugins/cc-cmds/orchestrator/route.sh` 의 `rt_rec_new`
    /// 가 만드는 필드 순서 그대로이고, 파일 이름은 같은 파일의 `rt_key`(`rt_enc(run_id) + "+" + rt_enc(lineage)`)다.
    /// 라우터 쪽 모양이 바뀌면 이 문자열과 ``InventoryFixture/leaseRecord(run:lineage:configDir:holders:kind:account:)``
    /// 를 함께 고친다.
    private static let goldenName = "20260926-0e084ae8+%531%23implement.lease"
    private static func golden(configDir: String) -> String {
        "{\"schema\":\"cc-cmds-lease v1\",\"kind\":\"grant\",\"run_id\":\"20260926-0e084ae8\",\"lineage\":\"S1#implement\","
            + "\"nonce\":\"3f9a0c1d2e4b5a6978c0d1e2f3a4b5c6\",\"seq\":3,\"account\":\"work\",\"config_dir\":\"\(configDir)\","
            + "\"reservation_bp\":{\"five_hour\":1500,\"seven_day\":400},\"admitted_as\":\"known\",\"basis\":\"sticky\","
            + "\"observed\":\"none\",\"granted_at_epoch\":1790416800,\"holders\":[{\"pid\":4242,\"fp\":\"\(InventoryFixture.fingerprint)\"}]}\n"
    }

    private func table(_ f: InventoryFixture, _ probe: FakeProcessProbe = FakeProcessProbe(),
                       boot: Int64? = InventoryFixture.bootEpoch) -> RouterLeaseTable {
        RouterLeaseTable(leasesDirectory: f.environment.leasesDirectory, probe: probe, bootEpoch: { boot })
    }

    @discardableResult
    private func put(_ f: InventoryFixture, _ name: String, _ text: String, modified: Int64? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: f.environment.leasesDirectory, withIntermediateDirectories: true)
        let url = f.environment.leasesDirectory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(modified))],
                                                  ofItemAtPath: url.path)
        }
        return url
    }

    /// 지문이 가리키는 시작 시각. 이 시각에 시작한 pid 가 기록의 보유자 본인이다.
    private func recordedStart() throws -> Int64 {
        try #require(ProcessFingerprint.wallClockSeconds(InventoryFixture.fingerprint))
    }

    private func work(_ f: InventoryFixture) -> URL { URL(fileURLWithPath: f.accountDirectory("work")) }

    // MARK: - 라우터 기록 모양

    @Test func goldenGrantRecordIsReadAsTheRouterWroteIt() throws {
        let f = try fixture()
        let modified = InventoryFixture.bootEpoch + 600
        try put(f, Self.goldenName, Self.golden(configDir: f.accountDirectory("work")), modified: modified)
        let holder = RouterLease.Holder(pid: 4242, fingerprint: InventoryFixture.fingerprint)
        #expect(table(f).read() == .table([RouterLease(runID: "20260926-0e084ae8", lineage: "S1#implement", kind: "grant",
                                                       account: "work",
                                                       configDir: f.accountDirectory("work"), holders: [holder],
                                                       modifiedAtEpoch: modified)]))
        #expect(RouterLeaseTable.key(run: "20260926-0e084ae8", lineage: "S1#implement") + ".lease" == Self.goldenName)
    }

    @Test func fixtureRecordsPassTheRouterChecks() throws {
        let f = try fixture()
        try f.writeLease(run: "run-1", lineage: "S2#review", configDir: f.accountDirectory("work"), holders: [(501, "x")])
        try f.writeLease(run: "run-1", lineage: "S3#implement", configDir: f.accountDirectory("work"),
                         holders: [(502, "y")], kind: "wait")
        guard case .table(let leases) = table(f).read() else { Issue.record("표가 읽혀야 한다"); return }
        #expect(leases.map(\.kind) == ["grant", "wait"])
    }

    // MARK: - 거부와 허용

    /// 거부 문면의 런과 계보는 파일 이름(인코딩된 키)이 아니라 기록의 필드에서 온다.
    @Test func singleLiveHolderRefusesWithRunAndLineageFromTheRecord() throws {
        let f = try fixture()
        try put(f, Self.goldenName, Self.golden(configDir: f.accountDirectory("work")))
        let probe = FakeProcessProbe(alive: [4242], starts: [4242: try recordedStart()])
        #expect(table(f, probe).admit(directory: work(f))
                == .refusedLiveLease(run: "20260926-0e084ae8", lineage: "S1#implement", kind: "grant"))
    }

    @Test func leaseIsLiveWhileAnyHolderIsLive() throws {
        let f = try fixture()
        let start = try recordedStart()
        try f.writeLease(run: "run-1", lineage: "S2", configDir: f.accountDirectory("work"),
                         holders: [(501, InventoryFixture.fingerprint), (502, InventoryFixture.fingerprint)])
        let oneAlive = FakeProcessProbe(alive: [502], starts: [502: start])
        #expect(table(f, oneAlive).admit(directory: work(f)) == .refusedLiveLease(run: "run-1", lineage: "S2", kind: "grant"))
        #expect(table(f, FakeProcessProbe(alive: [])).admit(directory: work(f)) == .allow)
        // 두 pid 모두 살아 있지만 지문과 시작 시각이 시간대 차이로 설명되지 않게 다르다 — 재사용된 pid 다.
        let reused = FakeProcessProbe(alive: [501, 502], starts: [501: start + 3607, 502: start - 42])
        #expect(table(f, reused).admit(directory: work(f)) == .allow)
    }

    @Test func liveWaitRecordRefusesAndOtherDirectoriesAllow() throws {
        let f = try fixture()
        try f.writeLease(run: "run-1", lineage: "S2", configDir: f.accountDirectory("work"),
                         holders: [(501, InventoryFixture.fingerprint)], kind: "wait")
        try f.writeLease(run: "run-1", lineage: "S3", configDir: f.accountDirectory("other"),
                         holders: [(502, InventoryFixture.fingerprint)], account: "other")
        let probe = FakeProcessProbe(alive: [501, 502], starts: [501: try recordedStart(), 502: try recordedStart()])
        #expect(table(f, probe).admit(directory: work(f)) == .refusedLiveLease(run: "run-1", lineage: "S2", kind: "wait"))
        #expect(table(f, probe).admit(directory: URL(fileURLWithPath: f.accountDirectory("spare"))) == .allow)
    }

    @Test func missingDirectoryAllowsAndFileInItsPlaceIsUndecidable() throws {
        let f = try fixture()
        #expect(table(f).admit(directory: work(f)) == .allow)
        let leases = f.environment.leasesDirectory
        try FileManager.default.createDirectory(at: leases.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: leases)
        #expect(table(f).admit(directory: work(f)) == .refusedUndecidable(.notADirectory(path: leases.path)))
    }

    /// 상태 루트에 cc-cmds 디렉터리 자체가 없는 기기와 빈 임대 디렉터리를 가진 기기는 같은 판정을 받고, 둘 다
    /// 허용·비어 있음이다.
    @Test func absentCcCmdsDirectoryJudgesLikeAnEmptyLeaseDirectory() throws {
        let absent = try fixture()
        #expect(!FileManager.default.fileExists(atPath: absent.environment.ccCmdsStateDirectory.path))
        let empty = try fixture()
        try FileManager.default.createDirectory(at: empty.environment.leasesDirectory,
                                                withIntermediateDirectories: true)
        for f in [absent, empty] {
            #expect(table(f).admit(directory: work(f)) == .allow)
            #expect(table(f).admit(group: group(f, "u3", "u4")) == .allow)
            #expect(table(f).admit(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound,
                                   heldBy: group(f, "u3")) == .allow)
            #expect(table(f).classify(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound) == .free)
        }
        #expect(!FileManager.default.fileExists(atPath: absent.environment.ccCmdsStateDirectory.path))
    }

    // MARK: - 그룹 판정

    private func group(_ f: InventoryFixture, _ ids: String...) -> [BorrowGroupMember] {
        ids.map { BorrowGroupMember(id: $0, configDir: f.accountDirectory($0)) }
    }

    @Test func leaseKeepsTheValidatedAccount() throws {
        let f = try fixture()
        try f.writeLease(run: "run-1", lineage: "S2", configDir: f.accountDirectory("work"), holders: [(501, "x")],
                         account: "u3")
        guard case .table(let leases) = table(f).read() else { Issue.record("표가 읽혀야 한다"); return }
        #expect(leases.map(\.account) == ["u3"])
    }

    /// 디렉터리는 그룹 밖이어도 계정 id 가 그룹 안이면 거부한다.
    @Test func groupAdmitRefusesOnAccountAlone() throws {
        let f = try fixture()
        try f.writeLease(run: "run-1", lineage: "S2", configDir: "/elsewhere/.claude-x",
                         holders: [(501, InventoryFixture.fingerprint)], account: "u4")
        let probe = FakeProcessProbe(alive: [501], starts: [501: try recordedStart()])
        #expect(table(f, probe).admit(group: group(f, "u3", "u4"))
                == .refusedLiveLease(run: "run-1", lineage: "S2", kind: "grant"))
        #expect(table(f, probe).admit(group: group(f, "u3")) == .allow)
    }

    /// 계정 id 는 그룹 밖이어도 디렉터리가 구성원의 것이면 거부한다. 끝 슬래시 철자 차이도 같은 자리다.
    @Test func groupAdmitRefusesOnDirectoryAlone() throws {
        let f = try fixture()
        try f.writeLease(run: "run-1", lineage: "S3", configDir: f.accountDirectory("u4") + "/",
                         holders: [(502, InventoryFixture.fingerprint)], kind: "wait", account: "renamed")
        let probe = FakeProcessProbe(alive: [502], starts: [502: try recordedStart()])
        #expect(table(f, probe).admit(group: group(f, "u3", "u4"))
                == .refusedLiveLease(run: "run-1", lineage: "S3", kind: "wait"))
        #expect(table(f, probe).admit(group: group(f, "u3")) == .allow)
    }

    @Test func groupAdmitIgnoresDeadHoldersAndClosesOnUndecidable() throws {
        let f = try fixture()
        try f.writeLease(run: "run-1", lineage: "S2", configDir: f.accountDirectory("u3"),
                         holders: [(501, InventoryFixture.fingerprint)], account: "u3")
        #expect(table(f, FakeProcessProbe(alive: [])).admit(group: group(f, "u3")) == .allow)
        let broken = try put(f, "run-1+s9.lease", "{not json", modified: InventoryFixture.bootEpoch + 60)
        #expect(table(f).admit(group: group(f, "u3")) == .refusedUndecidable(.entryUnreadable(path: broken.path)))
    }

    // MARK: - 묵은 grant 분류

    /// 분류와 견딤의 경계. 고정물 수정 시각은 이 앞뒤로 둔다.
    private static let bound = InventoryFixture.bootEpoch + 1000

    /// 살아 있는 보유자 하나를 가진 임대를 쓰고 수정 시각을 `modified` 로 둔다.
    @discardableResult
    private func drop(_ f: InventoryFixture, lineage: String, account: String, configDir: String? = nil,
                      kind: String = "grant", modified: Int64) throws -> URL {
        let file = try f.writeLease(run: "run-1", lineage: lineage, configDir: configDir ?? f.accountDirectory(account),
                                    holders: [(501, InventoryFixture.fingerprint)], kind: kind, account: account)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(modified))],
                                              ofItemAtPath: file.path)
        return file
    }

    private func liveProbe() throws -> FakeProcessProbe {
        FakeProcessProbe(alive: [501], starts: [501: try recordedStart()])
    }

    @Test func classifyNamesFreeAgedYoungWaitAndUndecidable() throws {
        let f = try fixture()
        let probe = try liveProbe()
        #expect(table(f, probe).classify(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound) == .free)

        try drop(f, lineage: "S2", account: "u3", modified: Self.bound - 1)
        #expect(table(f, probe).classify(group: group(f, "u3", "u4"), toleratingGrantsWrittenBy: Self.bound)
                == .agedGrants(members: group(f, "u3")))
        #expect(table(f, probe).classify(group: group(f, "u3"), toleratingGrantsWrittenBy: nil) == .youngGrant)

        // 수정 시각이 경계와 같으면 묵지 않았다.
        try drop(f, lineage: "S2", account: "u3", modified: Self.bound)
        #expect(table(f, probe).classify(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound) == .youngGrant)

        try drop(f, lineage: "S2", account: "u3", modified: Self.bound - 1)
        try drop(f, lineage: "S3", account: "u4", kind: "wait", modified: Self.bound - 1)
        #expect(table(f, probe).classify(group: group(f, "u3", "u4"), toleratingGrantsWrittenBy: Self.bound) == .liveWait)

        let broken = try put(f, "run-1+s9.lease", "{not json", modified: InventoryFixture.bootEpoch + 60)
        #expect(table(f, probe).classify(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound) == .undecidable)
        try FileManager.default.removeItem(at: broken)
    }

    /// 종류가 `grant`·`wait` 가 아닌 살아 있는 기록은 판정 불가다.
    @Test func unknownLiveKindIsUndecidable() throws {
        let f = try fixture()
        try drop(f, lineage: "S2", account: "u3", kind: "hold", modified: Self.bound - 1)
        #expect(table(f, try liveProbe()).classify(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound)
                == .undecidable)
    }

    /// 수정 시각을 모르는 기록(심볼릭 링크)은 묵었다고 보지 않고, 견디지도 않는다.
    @Test func unknownModificationTimeIsNeverTolerated() throws {
        let f = try fixture()
        let target = try drop(f, lineage: "S2", account: "u3", modified: Self.bound - 1)
        let moved = target.deletingLastPathComponent().appendingPathComponent("record.json")
        try FileManager.default.moveItem(at: target, to: moved)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: moved)
        let probe = try liveProbe()
        #expect(table(f, probe).classify(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound) == .youngGrant)
        #expect(table(f, probe).admit(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound,
                                      heldBy: group(f, "u3"))
                == .refusedLiveLease(run: "run-1", lineage: "S2", kind: "grant"))
    }

    /// 경계를 받은 판정은 실어 온 구성원이 자기 디렉터리로 쥔 묵은 grant 만 견딘다.
    @Test func admitToleratesOnlyAgedGrantsOfCarriedHolders() throws {
        let f = try fixture()
        let probe = try liveProbe()
        try drop(f, lineage: "S2", account: "u3", modified: Self.bound - 1)
        #expect(table(f, probe).admit(group: group(f, "u3", "u4"), toleratingGrantsWrittenBy: Self.bound,
                                      heldBy: group(f, "u3")) == .allow)
        #expect(table(f, probe).admit(group: group(f, "u3", "u4"), toleratingGrantsWrittenBy: Self.bound,
                                      heldBy: group(f, "u4"))
                == .refusedLiveLease(run: "run-1", lineage: "S2", kind: "grant"))
        #expect(table(f, probe).admit(group: group(f, "u3", "u4"))
                == .refusedLiveLease(run: "run-1", lineage: "S2", kind: "grant"))

        try drop(f, lineage: "S2", account: "u3", configDir: "/elsewhere/.claude-x", modified: Self.bound - 1)
        #expect(table(f, probe).admit(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound,
                                      heldBy: group(f, "u3"))
                == .refusedLiveLease(run: "run-1", lineage: "S2", kind: "grant"))
    }

    // MARK: - 나열 집합

    /// 라우터의 글롭 `*.lease` 에 오르지 않는 이름은 깨져 있어도 보지 않는다.
    @Test func namesOutsideTheRouterListingAreIgnoredEvenWhenBroken() throws {
        let f = try fixture()
        try put(f, "run-1+s2.lease.quarantine", "{not json")
        try put(f, ".run-1+s2.lease.tmp.4242", "{not json")
        try put(f, ".run-1+s3.lease", "{not json")
        try put(f, "run-1-S2.json", "{not json")
        try FileManager.default.createDirectory(at: f.environment.leasesDirectory.appendingPathComponent(".lock"),
                                                withIntermediateDirectories: true)
        #expect(table(f).read() == .table([]))
    }

    /// 읽지 못한 파일은 부팅 전에 쓰였으면 건너뛰고, 부팅 뒤이거나 부팅 시각을 모르면 표 전체를 판정 불가로 닫는다.
    @Test func unparsedLeaseDependsOnBootTime() throws {
        let f = try fixture()
        let boot = InventoryFixture.bootEpoch
        let stale = try put(f, "run-1+s2.lease", "{not json", modified: boot - 60)
        #expect(table(f).read() == .table([]))
        #expect(table(f, boot: nil).read() == .undecidable(.entryUnreadable(path: stale.path)))

        try put(f, "run-1+s2.lease", "{not json", modified: boot + 60)
        #expect(table(f).read() == .undecidable(.entryUnreadable(path: stale.path)))
        try put(f, "run-1+s2.lease", " \n", modified: boot + 60)
        #expect(table(f).read() == .undecidable(.entryUnreadable(path: stale.path)))
    }

    // MARK: - 기록 검증

    @Test func invalidRecordsCarryTheRouterToken() throws {
        let f = try fixture()
        let dir = f.accountDirectory("work")
        let name = RouterLeaseTable.key(run: "run-1", lineage: "S2") + ".lease"
        let valid = InventoryFixture.leaseRecord(run: "run-1", lineage: "S2", configDir: dir, holders: [(501, "x")])
        let cases: [(String, String, String)] = [
            (name, valid.replacingOccurrences(of: "cc-cmds-lease v1", with: "cc-cmds-lease v2"), "schema"),
            (name, InventoryFixture.leaseRecord(run: "run-1", lineage: "S2", configDir: dir, holders: []), "holders"),
            ("run-1+s9.lease", valid, "key-mismatch"),
            (name, valid.replacingOccurrences(of: "\"admitted_as\":\"known\"", with: "\"admitted_as\":\"maybe\""),
             "grant-fields"),
        ]
        for (file, text, why) in cases {
            try? FileManager.default.removeItem(at: f.environment.leasesDirectory)
            let url = try put(f, file, text)
            #expect(table(f).read() == .undecidable(.invalidRecord(path: url.path, why: why)), "\(why)")
        }
    }

    @Test func keyEncodingMatchesTheRouter() {
        #expect(RouterLeaseTable.encode("S1#implement") == "%531%23implement")
        #expect(RouterLeaseTable.encode("a+b") == "a%2Bb")
        #expect(RouterLeaseTable.encode("run-1_x.y~z") == "run-1_x.y~z")
        #expect(RouterLeaseTable.encode("계") == "%EA%B3%84")
        #expect(RouterLeaseTable.key(run: "R", lineage: "a/b") == "%52+a%2Fb")
    }

    private func fixture() throws -> InventoryFixture { try InventoryFixture(trash: trash) }

    // MARK: - 실행 임대 표와 함께 읽기

    private static let runnerID = "0123456789abcdef0123456789abcdef"
    private static let runnerPid = 601
    private static let runnerStart = InventoryFixture.bootEpoch + 100

    /// 운영 팩토리로 만든 표. 실행 임대 디렉터리는 픽스처 상태 루트 아래다.
    private func production(_ f: InventoryFixture, _ probe: FakeProcessProbe = FakeProcessProbe(),
                            boot: Int64? = InventoryFixture.bootEpoch) -> RouterLeaseTable {
        RouterLeaseTable.production(f.environment, probe: probe, bootEpoch: { boot })
    }

    /// 실행 임대 보유자가 살아 있고, `extra` 의 라우터 보유자도 지문 시각으로 살아 있는 관측.
    private func runnerProbe(alsoRouter extra: [pid_t] = []) throws -> FakeProcessProbe {
        var starts: [pid_t: Int64] = [pid_t(Self.runnerPid): Self.runnerStart]
        for pid in extra { starts[pid] = try recordedStart() }
        return FakeProcessProbe(alive: Set([pid_t(Self.runnerPid)] + extra), starts: starts)
    }

    @discardableResult
    private func runnerLease(_ f: InventoryFixture, account: String = "work", configDir: String? = nil,
                             label: String? = nil) throws -> URL {
        try f.writeRunnerLease(id: Self.runnerID, account: account, configDir: configDir ?? f.accountDirectory(account),
                               holders: [(Self.runnerPid, Self.runnerStart)], label: label)
    }

    @Test func liveRunnerLeaseRefusesDirectoryAdmit() throws {
        let f = try fixture()
        try runnerLease(f, label: "nightly")
        let probe = try runnerProbe()
        #expect(production(f, probe).admit(directory: work(f)) == .refusedRunnerLease(id: Self.runnerID, label: "nightly"))
        #expect(production(f, probe).admit(directory: URL(fileURLWithPath: f.accountDirectory("spare"))) == .allow)
        // 맨 초기화(실행 임대 표 없음)는 실행 임대를 보지 않는다.
        #expect(table(f, probe).admit(directory: work(f)) == .allow)
    }

    /// 경계와 보유자를 주어 라우터 `grant` 는 견디는 입장도 실행 임대에는 거부한다. 계정 id 와 디렉터리 둘 다 겨냥이다.
    @Test func groupAdmitRefusesRunnerLeaseEvenWhereAgedGrantsAreTolerated() throws {
        let f = try fixture()
        try drop(f, lineage: "S2", account: "u3", modified: Self.bound - 1)
        let probe = try runnerProbe(alsoRouter: [501])
        #expect(production(f, probe).admit(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound,
                                           heldBy: group(f, "u3")) == .allow)

        try runnerLease(f, account: "u3", configDir: "/elsewhere/.claude-x")
        #expect(production(f, probe).admit(group: group(f, "u3", "u4"), toleratingGrantsWrittenBy: Self.bound,
                                           heldBy: group(f, "u3"))
                == .refusedRunnerLease(id: Self.runnerID, label: nil))
        #expect(production(f, probe).admit(group: group(f, "u4")) == .allow)

        try runnerLease(f, account: "renamed", configDir: f.accountDirectory("u4") + "/")
        #expect(production(f, probe).admit(group: group(f, "u4")) == .refusedRunnerLease(id: Self.runnerID, label: nil))
        #expect(production(f, probe).admit(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound,
                                           heldBy: group(f, "u3")) == .allow)
    }

    /// 실행 임대는 경계보다 오래 묵었어도 쥔 것이다.
    @Test func classifyNamesAgedRunnerLeaseHeld() throws {
        let f = try fixture()
        let old = Self.bound - 500
        let record = InventoryFixture.runnerLeaseRecord(id: Self.runnerID, account: "u3",
                                                        configDir: f.accountDirectory("u3"),
                                                        holders: [(Self.runnerPid, Self.runnerStart)])
            .replacingOccurrences(of: "\"acquired_at_epoch\":1790416800", with: "\"acquired_at_epoch\":\(old)")
        try f.writeRunnerFile(Self.runnerID + ".json", record + "\n", modified: Date(timeIntervalSince1970: TimeInterval(old)))
        let probe = try runnerProbe(alsoRouter: [501])
        #expect(production(f, probe).classify(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound) == .runnerHeld)
        try drop(f, lineage: "S2", account: "u3", modified: Self.bound - 1)
        #expect(production(f, probe).classify(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound) == .runnerHeld)
        #expect(production(f, probe).classify(group: group(f, "u4"), toleratingGrantsWrittenBy: Self.bound) == .free)
    }

    /// 표를 막는 결함은 그 경로와 실행 임대 표의 사람용 문구(파일 결함이면 격리 명령)를 담는다.
    @Test func brokenRunnerTableIsUndecidableWithThePath() throws {
        let dir = "/elsewhere/.claude-x"
        let valid = InventoryFixture.runnerLeaseRecord(id: Self.runnerID, configDir: dir, holders: [(601, 1)])
        let empty = InventoryFixture.runnerLeaseRecord(id: Self.runnerID, configDir: dir, holders: [])
        let other = "fedcba9876543210fedcba9876543210"
        let cases: [(name: String, text: String, why: String)] = [
            (Self.runnerID + ".json", valid.replacingOccurrences(of: "cc-lane-run-lease v1", with: "cc-lane-run-lease v2"),
             "schema"),
            (other + ".json", valid, "id-mismatch"),
            (Self.runnerID + ".json", empty, "holders"),
        ]
        for (name, text, why) in cases {
            let f = try fixture()
            let url = try f.writeRunnerFile(name, text + "\n")
            let fault = RunnerLeaseFault.invalidRecord(path: url.path, why: why)
            #expect(fault.describe.contains("mv '\(url.path)'"), "\(why)")
            #expect(production(f).admit(directory: work(f))
                    == .refusedUndecidable(.runnerTable(path: url.path, why: fault.describe)), "\(why)")
            #expect(production(f).admit(group: group(f, "u3")) == .refusedUndecidable(.runnerTable(path: url.path,
                                                                                                    why: fault.describe)))
            #expect(production(f).classify(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound) == .undecidable)
        }

        let boot = InventoryFixture.bootEpoch
        let late = try fixture()
        let unread = try late.writeRunnerFile(Self.runnerID + ".json", "{not json",
                                              modified: Date(timeIntervalSince1970: TimeInterval(boot + 60)))
        let unreadFault = RunnerLeaseFault.entryUnreadable(path: unread.path)
        #expect(production(late).admit(directory: work(late))
                == .refusedUndecidable(.runnerTable(path: unread.path, why: unreadFault.describe)))
        #expect(production(late).classify(group: group(late, "u3"), toleratingGrantsWrittenBy: Self.bound) == .undecidable)

        // 부팅 전에 쓰인 읽을 수 없는 파일은 건너뛴다.
        let early = try fixture()
        try early.writeRunnerFile(Self.runnerID + ".json", "{not json",
                                  modified: Date(timeIntervalSince1970: TimeInterval(boot - 60)))
        #expect(production(early).admit(directory: work(early)) == .allow)
        #expect(production(early).classify(group: group(early, "u3"), toleratingGrantsWrittenBy: Self.bound) == .free)

        let notDirectory = try fixture()
        let leases = notDirectory.environment.runnerLeasesDirectory
        try FileManager.default.createDirectory(at: leases.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: leases)
        let placeFault = RunnerLeaseFault.notADirectory(path: leases.path)
        #expect(production(notDirectory).admit(directory: work(notDirectory))
                == .refusedUndecidable(.runnerTable(path: leases.path, why: placeFault.describe)))
        #expect(production(notDirectory).classify(group: group(notDirectory, "u3"), toleratingGrantsWrittenBy: Self.bound)
                == .undecidable)
    }

    /// 보유자가 죽었거나 같은 pid 의 시작 시각이 기록과 다르면 풀린 임대다.
    @Test func deadOrReusedRunnerHolderReleases() throws {
        let f = try fixture()
        try runnerLease(f, account: "u3")
        let pid = pid_t(Self.runnerPid)
        for probe in [FakeProcessProbe(alive: []),
                      FakeProcessProbe(alive: [pid], starts: [pid: Self.runnerStart + 1])] {
            #expect(production(f, probe).admit(directory: URL(fileURLWithPath: f.accountDirectory("u3"))) == .allow)
            #expect(production(f, probe).admit(group: group(f, "u3")) == .allow)
            #expect(production(f, probe).classify(group: group(f, "u3"), toleratingGrantsWrittenBy: Self.bound) == .free)
        }
    }

    /// 실행 임대 디렉터리가 없거나 비면 운영 팩토리는 맨 초기화와 같은 판정·분류를 낸다.
    @Test func productionJudgesLikeTheBareTableWithoutRunnerLeases() throws {
        let absent = try fixture()
        let empty = try fixture()
        try FileManager.default.createDirectory(at: empty.environment.runnerLeasesDirectory,
                                                withIntermediateDirectories: true)
        for f in [absent, empty] {
            try drop(f, lineage: "S2", account: "u3", modified: Self.bound - 1)
            try drop(f, lineage: "S3", account: "u4", kind: "wait", modified: Self.bound - 1)
            try drop(f, lineage: "S4", account: "u5", modified: Self.bound + 1)
            let probe = try liveProbe()
            let bare = table(f, probe)
            let prod = production(f, probe)
            #expect(prod.read() == bare.read())
            for id in ["u3", "u4", "u5", "u6"] {
                let directory = URL(fileURLWithPath: f.accountDirectory(id))
                #expect(prod.admit(directory: directory) == bare.admit(directory: directory), "\(id)")
                #expect(prod.admit(group: group(f, id)) == bare.admit(group: group(f, id)), "\(id)")
                #expect(prod.admit(group: group(f, id), toleratingGrantsWrittenBy: Self.bound, heldBy: group(f, id))
                        == bare.admit(group: group(f, id), toleratingGrantsWrittenBy: Self.bound, heldBy: group(f, id)))
                #expect(prod.classify(group: group(f, id), toleratingGrantsWrittenBy: Self.bound)
                        == bare.classify(group: group(f, id), toleratingGrantsWrittenBy: Self.bound), "\(id)")
            }
        }
    }

    /// `read()` 는 라우터 표만 돌려준다 — 라우터 표만 세는 대여 판정은 실행 임대를 보지 않는다.
    @Test func readReturnsOnlyRouterRecords() throws {
        let f = try fixture()
        try drop(f, lineage: "S2", account: "u3", modified: Self.bound - 1)
        try runnerLease(f, account: "u4")
        let probe = try runnerProbe(alsoRouter: [501])
        guard case .table(let leases) = production(f, probe).read() else { Issue.record("표가 읽혀야 한다"); return }
        #expect(leases.map(\.account) == ["u3"])
        #expect(production(f, probe).read() == table(f, probe).read())

        // 실행 임대 표가 깨져도 라우터 판독은 그대로다.
        try f.writeRunnerFile(Self.runnerID + ".json", "{not json",
                              modified: Date(timeIntervalSince1970: TimeInterval(InventoryFixture.bootEpoch + 60)))
        #expect(production(f, probe).read() == table(f, probe).read())
    }

    /// 운영 코드는 임대 표를 운영 팩토리로만 만든다 — 멤버별 초기화는 표 자신의 파일에만 나타난다.
    @Test func onlyTheTableFileUsesTheMemberwiseInitializer() throws {
        let needle = "RouterLeaseTable" + "(leasesDirectory:"
        let sources = packageRootDirectory().appendingPathComponent("Sources", isDirectory: true)
        let enumerator = try #require(FileManager.default.enumerator(atPath: sources.path))
        var count = 0
        var users: Set<String> = []
        while let relative = enumerator.nextObject() as? String {
            guard relative.hasSuffix(".swift") else { continue }
            count += 1
            let text = try String(contentsOf: sources.appendingPathComponent(relative), encoding: .utf8)
            if text.contains(needle) { users.insert(relative) }
        }
        #expect(count > 100)
        #expect(users == ["CCLaneKit/Inventory/RouterLeaseTable.swift"])
    }
}
