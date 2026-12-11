import Testing
import Foundation
@testable import CCLaneKit

/// `intent/admit` 한 단계. 그룹 입력은 ``QuotaGroupMapTests`` 의 공유 픽스처이고, 임대 표는 임시 홈
/// 아래에서 라우터가 쓰는 모양으로 둔다.
@Suite struct BorrowAdmissionTests {
    private let trash = FixtureTrash()

    static let donor = BorrowDonor(id: "u1", configDir: QuotaGroupMapTests.dir("u1"), triggerWindow: .fiveHour,
                                   homeWindows: BorrowHomeWindows(
                                       fiveHour: BorrowWindowReading(utilizationBP: 9_900, resetsAtEpoch: 1_790_420_000),
                                       sevenDay: .unknown))
    static let laneConfigDir = "/fixture/.claude-cc"
    static let epoch: Int64 = 1_790_416_800

    private struct Rig {
        let fixture: InventoryFixture
        let usageFile: URL
        let start: Int64

        /// 살아 있는 보유자 하나를 가진 임대를 라우터 모양으로 쓴다. `modified` 가 있으면 파일 수정 시각을
        /// 그 시각으로 둔다.
        func dropLease(lineage: String, configDir: String, account: String, kind: String = "grant",
                       modified: Int64? = nil) {
            guard let file = try? fixture.writeLease(run: "run-1", lineage: lineage, configDir: configDir,
                                                     holders: [(501, InventoryFixture.fingerprint)], kind: kind,
                                                     account: account),
                  let modified else { return }
            try? FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(modified))], ofItemAtPath: file.path)
        }

        var probe: FakeProcessProbe { FakeProcessProbe(alive: [501], starts: [501: start]) }

        func admission(_ store: any BorrowRecordStoring, usageFile: URL? = nil,
                       afterRename: @escaping @Sendable () -> Void = {}) -> BorrowAdmission {
            BorrowAdmission(store: store,
                            leases: RouterLeaseTable(leasesDirectory: fixture.environment.leasesDirectory, probe: probe,
                                                     bootEpoch: { InventoryFixture.bootEpoch }),
                            usageFile: usageFile ?? self.usageFile,
                            now: { BorrowAdmissionTests.epoch }, nonce: { "0123456789abcdef0123456789abcdef" },
                            identity: { QuotaGroupMapTests.identity($0) }, afterRename: afterRename)
        }
    }

    private func rig() throws -> Rig {
        let fixture = try InventoryFixture(trash: trash)
        let usageFile = URL(fileURLWithPath: fixture.home).appendingPathComponent("usage.json")
        try Data(QuotaGroupMapTests.usageText.utf8).write(to: usageFile)
        let start = try #require(ProcessFingerprint.wallClockSeconds(InventoryFixture.fingerprint))
        return Rig(fixture: fixture, usageFile: usageFile, start: start)
    }

    private func admit(_ admission: BorrowAdmission,
                       donor: BorrowDonor = BorrowAdmissionTests.donor) -> Result<BorrowRecord, BorrowRefusal> {
        admitted(admission, donor: donor).map(\.record)
    }

    private func admitted(_ admission: BorrowAdmission,
                          donor: BorrowDonor = BorrowAdmissionTests.donor) -> Result<BorrowAdmission.Admitted, BorrowRefusal> {
        admission.admit(laneConfigDir: Self.laneConfigDir, home: "work", donor: donor,
                        inventory: QuotaGroupMapTests.inventory)
    }

    static let expectedGroup = ["u1", "u2", "u5", "u6", "u7"].map(QuotaGroupMapTests.member)

    // MARK: - 성공

    @Test func admitWritesIntentWithTheFixedGroup() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        guard case .success(let record) = admit(r.admission(store)) else { Issue.record("허용되어야 한다"); return }
        #expect(record.phase == .intent(.admit))
        #expect(record.donor == BorrowRecordDonor(id: "u1", configDir: QuotaGroupMapTests.dir("u1"),
                                                  group: Self.expectedGroup))
        #expect(record.home == "work" && record.triggerWindow == .fiveHour)
        #expect(record.homeWindows == Self.donor.homeWindows)
        #expect(record.sinceEpoch == Self.epoch && record.writtenAtEpoch == Self.epoch)
        #expect(store.writes == [record])
        #expect(!record.homeFiveHourUnlimited)
    }

    /// 기증자 인자에 실린 홈 한도 없음이 기록으로 옮겨진다.
    @Test func admitCarriesTheHomeFiveHourUnlimitedMark() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        let donor = BorrowDonor(id: Self.donor.id, configDir: Self.donor.configDir,
                                triggerWindow: Self.donor.triggerWindow, homeWindows: Self.donor.homeWindows,
                                homeFiveHourUnlimited: true)
        guard case .success(let record) = admit(r.admission(store), donor: donor) else {
            Issue.record("허용되어야 한다"); return
        }
        #expect(record.homeFiveHourUnlimited)
        #expect(store.writes == [record])
    }

    /// 파일 저장소에서도 같은 기록이 디스크에 남는다.
    @Test func admitPersistsThroughTheFileStore() throws {
        let r = try rig()
        let file = BorrowRecordFile(url: URL(fileURLWithPath: r.fixture.home).appendingPathComponent("borrow.json"))
        guard case .success(let record) = admit(r.admission(file)) else { Issue.record("허용되어야 한다"); return }
        #expect(file.read() == .valid(record))
    }

    /// `none` 기록은 차용 없음이다.
    @Test func noneRecordIsAdmitted() throws {
        let r = try rig()
        let none = BorrowRecordTests.record(.none).revertedToNone(at: 1)
        let store = InMemoryBorrowRecordStore(.valid(none))
        guard case .success = admit(r.admission(store)) else { Issue.record("허용되어야 한다"); return }
    }

    // MARK: - 쓰기 전 거부

    @Test func refusalsBeforeTheWriteLeaveTheRecordUntouched() throws {
        let r = try rig()
        let busy = InMemoryBorrowRecordStore(.valid(BorrowRecordTests.record(.borrowed(.steady))))
        #expect(admit(r.admission(busy)) == .failure(.recordBusy))
        #expect(busy.writeAttempts == 0)

        let corrupt = InMemoryBorrowRecordStore(.corrupt)
        #expect(admit(r.admission(corrupt)) == .failure(.recordCorrupt))
        #expect(corrupt.writeAttempts == 0)

        let unusable = InMemoryBorrowRecordStore()
        let missing = URL(fileURLWithPath: r.fixture.home).appendingPathComponent("absent-usage.json")
        #expect(admit(r.admission(unusable, usageFile: missing)) == .failure(.usageUnusable))
        #expect(unusable.writeAttempts == 0)

        let unknown = InMemoryBorrowRecordStore()
        let orphan = BorrowDonor(id: "u3", configDir: QuotaGroupMapTests.dir("u3"), triggerWindow: .manual,
                                 homeWindows: .unknown)
        #expect(admit(r.admission(unknown), donor: orphan) == .failure(.donorGroupUnknown))
        #expect(unknown.writeAttempts == 0)
    }

    @Test func failedRenameRefusesWithoutAWrite() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        store.failWrite(attempt: 1)
        let consulted = Flag()
        #expect(admit(r.admission(store, afterRename: { consulted.set() })) == .failure(.recordWriteFailed))
        #expect(store.writes.isEmpty)
        #expect(store.read() == .absent)
        #expect(!consulted.value, "쓰기가 실패하면 임대 판정으로 가지 않는다")
    }

    // MARK: - rename 뒤의 임대

    /// 계정 id 만 그룹에 맞는 임대가 rename 과 임대 판독 사이에 들어온다.
    @Test func leaseMatchingOnlyAnAccountIdRevertsToNone() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        let admission = r.admission(store) { r.dropLease(lineage: "S2", configDir: "/elsewhere/.claude-x", account: "u2") }
        #expect(admit(admission) == .failure(.admitRefused))
        try expectRevertedToNone(store)
    }

    /// 디렉터리만 그룹에 맞는 임대(계정 이름은 다르다)가 같은 틈에 들어온다.
    @Test func leaseMatchingOnlyADirectoryRevertsToNone() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        let admission = r.admission(store) {
            r.dropLease(lineage: "S3", configDir: QuotaGroupMapTests.dir("u6"), account: "renamed", kind: "wait")
        }
        #expect(admit(admission) == .failure(.admitRefused))
        try expectRevertedToNone(store)
    }

    /// 그룹 밖 임대는 막지 않는다.
    @Test func leaseOutsideTheGroupIsAllowed() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        let admission = r.admission(store) { r.dropLease(lineage: "S4", configDir: QuotaGroupMapTests.dir("u4"), account: "u4") }
        guard case .success = admit(admission) else { Issue.record("허용되어야 한다"); return }
        #expect(store.writes.count == 1)
    }

    @Test func undecidableLeaseTableRevertsToNone() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        let leases = r.fixture.environment.leasesDirectory
        // 부팅 뒤에 쓰인 깨진 임대 하나. 표 전체가 판정 불가가 된다.
        let admission = r.admission(store) {
            try? FileManager.default.createDirectory(at: leases, withIntermediateDirectories: true)
            let broken = leases.appendingPathComponent("run-1+s9.lease")
            try? Data("{not json".utf8).write(to: broken)
            try? FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(InventoryFixture.bootEpoch + 60))],
                ofItemAtPath: broken.path)
        }
        #expect(admit(admission) == .failure(.leaseTableUndecidable))
        try expectRevertedToNone(store)
    }

    // MARK: - rename 뒤의 실행 임대

    static let runnerID = "0123456789abcdef0123456789abcdef"
    static let runnerPid = 601
    static let runnerStart = InventoryFixture.bootEpoch + 100

    /// 운영 팩토리 표로 짠 입장. 라우터 임대 보유자와 실행 임대 보유자가 함께 살아 있다.
    private func productionAdmission(_ r: Rig, _ store: any BorrowRecordStoring,
                                     afterRename: @escaping @Sendable () -> Void) -> BorrowAdmission {
        let pid = pid_t(Self.runnerPid)
        let probe = FakeProcessProbe(alive: [501, pid], starts: [501: r.start, pid: Self.runnerStart])
        return BorrowAdmission(store: store,
                               leases: RouterLeaseTable.production(r.fixture.environment, probe: probe,
                                                                   bootEpoch: { InventoryFixture.bootEpoch }),
                               usageFile: r.usageFile, now: { BorrowAdmissionTests.epoch },
                               nonce: { "0123456789abcdef0123456789abcdef" },
                               identity: { QuotaGroupMapTests.identity($0) }, afterRename: afterRename)
    }

    /// rename 과 임대 판독 사이에 그룹 구성원을 쥔 cc-lane 실행 임대가 들어오면 라우터 임대와 같이 거부하고
    /// 기록을 `none` 으로 되돌린다. 계정 id 만 맞는 임대와 디렉터리만 맞는 임대 둘 다다.
    @Test(arguments: [("u2", "/elsewhere/.claude-x"), ("renamed", QuotaGroupMapTests.dir("u6"))])
    func runnerLeaseAfterTheRenameRevertsToNone(account: String, configDir: String) throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        let admission = productionAdmission(r, store) {
            _ = try? r.fixture.writeRunnerLease(id: Self.runnerID, account: account, configDir: configDir,
                                                holders: [(Self.runnerPid, Self.runnerStart)])
        }
        #expect(admit(admission) == .failure(.admitRefused))
        try expectRevertedToNone(store)
    }

    /// 그룹 밖 실행 임대와 보유자가 죽은 실행 임대는 막지 않는다.
    @Test func runnerLeaseOutsideTheGroupOrDeadIsAllowed() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        let admission = productionAdmission(r, store) {
            _ = try? r.fixture.writeRunnerLease(id: Self.runnerID, account: "u4", configDir: QuotaGroupMapTests.dir("u4"),
                                                holders: [(Self.runnerPid, Self.runnerStart)])
            _ = try? r.fixture.writeRunnerLease(id: "fedcba9876543210fedcba9876543210", account: "u2",
                                                configDir: QuotaGroupMapTests.dir("u2"), holders: [(777, Self.runnerStart)])
        }
        guard case .success = admit(admission) else { Issue.record("허용되어야 한다"); return }
        #expect(store.writes.count == 1)
    }

    /// 실행 임대 표가 판정 불가이면 라우터 표가 비어 있어도 판정 불가로 거부한다.
    @Test func undecidableRunnerTableRevertsToNone() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        let admission = productionAdmission(r, store) {
            _ = try? r.fixture.writeRunnerFile(Self.runnerID + ".json", "{not json", modified: Date(
                timeIntervalSince1970: TimeInterval(InventoryFixture.bootEpoch + 60)))
        }
        #expect(admit(admission) == .failure(.leaseTableUndecidable))
        try expectRevertedToNone(store)
    }

    // MARK: - 거절 뒤 체류 기준

    /// 직전 `none` 기록의 기록 시각. 지금보다 앞서 체류가 아직 돌고 있는 값이다.
    static let priorWrittenAt: Int64 = epoch - 600

    private static var priorNone: BorrowRecord {
        BorrowRecordTests.record(.none).revertedToNone(at: priorWrittenAt)
    }

    /// 성공 값은 직전 `none` 기록의 기록 시각을, 직전 기록이 없으면 0 을 체류 기준으로 싣는다.
    @Test func admittedCarriesThePriorDwellBasis() throws {
        let r = try rig()
        guard case .success(let afterNone) = admitted(r.admission(InMemoryBorrowRecordStore(.valid(Self.priorNone))))
        else { Issue.record("허용되어야 한다"); return }
        #expect(afterNone.dwellBasis == Self.priorWrittenAt)
        #expect(afterNone.record.writtenAtEpoch == Self.epoch)

        guard case .success(let fresh) = admitted(r.admission(InMemoryBorrowRecordStore())) else {
            Issue.record("허용되어야 한다"); return
        }
        #expect(fresh.dwellBasis == 0)
    }

    /// 살아 있는 임대로 거절하면 되돌린 `none` 의 기록 시각은 직전 값 그대로다.
    @Test func liveLeaseRefusalKeepsThePriorWrittenAt() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore(.valid(Self.priorNone))
        let admission = r.admission(store) { r.dropLease(lineage: "S2", configDir: "/elsewhere/.claude-x", account: "u2") }
        #expect(admit(admission) == .failure(.admitRefused))
        try expectRevertedToNone(store)
        guard case .valid(let last) = store.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(last.writtenAtEpoch == Self.priorWrittenAt)
    }

    /// 직전 기록이 없었으면 되돌린 `none` 의 기록 시각은 0 이다.
    @Test func liveLeaseRefusalWithoutAPriorRecordWritesZero() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        let admission = r.admission(store) { r.dropLease(lineage: "S2", configDir: "/elsewhere/.claude-x", account: "u2") }
        #expect(admit(admission) == .failure(.admitRefused))
        guard case .valid(let last) = store.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(last.phase == .none && last.writtenAtEpoch == 0)
    }

    /// 판정불가 거절도 직전 기록 시각을 지키고, 직전 기록이 없으면 0 을 쓴다.
    @Test(arguments: [true, false])
    func undecidableRefusalKeepsThePriorWrittenAt(hasPrior: Bool) throws {
        let r = try rig()
        let store = hasPrior ? InMemoryBorrowRecordStore(.valid(Self.priorNone)) : InMemoryBorrowRecordStore()
        let leases = r.fixture.environment.leasesDirectory
        let admission = r.admission(store) {
            try? FileManager.default.createDirectory(at: leases, withIntermediateDirectories: true)
            let broken = leases.appendingPathComponent("run-1+s9.lease")
            try? Data("{not json".utf8).write(to: broken)
            try? FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(InventoryFixture.bootEpoch + 60))],
                ofItemAtPath: broken.path)
        }
        #expect(admit(admission) == .failure(.leaseTableUndecidable))
        guard case .valid(let last) = store.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(last.phase == .none && last.writtenAtEpoch == (hasPrior ? Self.priorWrittenAt : 0))
    }

    /// 철회 쓰기가 실패하면 `intent/admit` 이 남고 거부 사유는 쓰기 실패다.
    @Test func failedRevertReportsWriteFailure() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        store.failWrite(attempt: 2)
        let admission = r.admission(store) { r.dropLease(lineage: "S2", configDir: "/elsewhere/.claude-x", account: "u2") }
        #expect(admit(admission) == .failure(.recordWriteFailed))
        guard case .valid(let left) = store.read() else { Issue.record("기록이 남아야 한다"); return }
        #expect(left.phase == .intent(.admit))
    }

    // MARK: - 묵은 grant 를 견디는 입장

    /// 컨트롤러가 틱 시작 시각에서 정한 경계.
    static let leaseBound = epoch - BorrowPolicyConfig.leaseGrantMinAgeSeconds

    /// 2단에서 고른 기증자. 경계와 센서스 idle 구성원 집합을 싣는다.
    static func agedDonor(holders: [String]) -> BorrowDonor {
        BorrowDonor(id: donor.id, configDir: donor.configDir, triggerWindow: donor.triggerWindow,
                    homeWindows: donor.homeWindows, toleratedGrantsWrittenBy: leaseBound,
                    toleratedGrantHolders: holders.map(QuotaGroupMapTests.member))
    }

    @Test func agedGrantOfACarriedHolderIsTolerated() throws {
        let r = try rig()
        r.dropLease(lineage: "S2", configDir: QuotaGroupMapTests.dir("u2"), account: "u2", modified: Self.leaseBound - 1)
        let store = InMemoryBorrowRecordStore()
        guard case .success = admit(r.admission(store), donor: Self.agedDonor(holders: ["u2"])) else {
            Issue.record("허용되어야 한다"); return
        }
        #expect(store.writes.count == 1)
    }

    /// 경계 앞에 쓰였던 grant 가 rename 과 임대 판독 사이에 다시 쓰이면 경계 이상이 되어 거부한다.
    @Test func grantRewrittenAfterTheRenameIsRefused() throws {
        let r = try rig()
        r.dropLease(lineage: "S2", configDir: QuotaGroupMapTests.dir("u2"), account: "u2", modified: Self.leaseBound - 1)
        let store = InMemoryBorrowRecordStore()
        let admission = r.admission(store) {
            r.dropLease(lineage: "S2", configDir: QuotaGroupMapTests.dir("u2"), account: "u2", modified: Self.leaseBound)
        }
        #expect(admit(admission, donor: Self.agedDonor(holders: ["u2"])) == .failure(.admitRefused))
        try expectRevertedToNone(store)
    }

    /// 실어 온 구성원 집합 밖 구성원, 다른 디렉터리를 가리키는 grant, 대기 예약은 경계가 있어도 거부한다.
    @Test(arguments: [("u5", QuotaGroupMapTests.dir("u5"), "grant"), ("u2", "/elsewhere/.claude-x", "grant"),
                      ("u2", QuotaGroupMapTests.dir("u2"), "wait")])
    func leaseOutsideTheToleranceIsRefused(account: String, configDir: String, kind: String) throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        let admission = r.admission(store) {
            r.dropLease(lineage: "S5", configDir: configDir, account: account, kind: kind,
                        modified: Self.leaseBound - 1)
        }
        #expect(admit(admission, donor: Self.agedDonor(holders: ["u2"])) == .failure(.admitRefused))
        try expectRevertedToNone(store)
    }

    /// 경계를 싣지 않은 1단 기증자는 묵은 grant 도 받지 않는다.
    @Test func leaseFreeDonorRefusesAnAgedGrant() throws {
        let r = try rig()
        let store = InMemoryBorrowRecordStore()
        let admission = r.admission(store) {
            r.dropLease(lineage: "S2", configDir: QuotaGroupMapTests.dir("u2"), account: "u2",
                        modified: Self.leaseBound - 1)
        }
        #expect(admit(admission) == .failure(.admitRefused))
        try expectRevertedToNone(store)
    }

    /// 이 필드가 생기기 전의 기록. 같은 그룹의 `intent/admit` 이다.
    static var legacyRecordText: String {
        let group = expectedGroup.map { "{\"id\": \"\($0.id)\", \"config_dir\": \"\($0.configDir)\"}" }
            .joined(separator: ", ")
        return """
        {"schema": "cc-lane-borrow v1", "state": "intent", "lane_config_dir": "\(laneConfigDir)", \
        "donor": {"id": "u1", "config_dir": "\(QuotaGroupMapTests.dir("u1"))", "group": [\(group)]}, \
        "trigger_window": "five_hour", "home_windows": {"five_hour": {"utilization_bp": 9900, \
        "resets_at_epoch": 1790420000}, "seven_day": {"utilization_bp": null, "resets_at_epoch": null}}, \
        "since_epoch": \(epoch), "nonce": "0123456789abcdef0123456789abcdef", "written_at_epoch": \(epoch), \
        "home": "work", "stage": "intent/admit", "not_before_epoch": null, "attempt": 0}

        """
    }

    /// 견딜 grant 의 경계와 구성원은 메모리에만 있다. 2단 입장 뒤의 디스크 바이트는 1단 입장의 것과 같고 키
    /// 집합도 그대로이며, 이 필드가 생기기 전 모양의 기록도 같은 값으로 읽힌다.
    @Test func toleratedGrantsAreNotPersisted() throws {
        let aged = try rig()
        aged.dropLease(lineage: "S2", configDir: QuotaGroupMapTests.dir("u2"), account: "u2",
                       modified: Self.leaseBound - 1)
        let agedFile = BorrowRecordFile(url: URL(fileURLWithPath: aged.fixture.home).appendingPathComponent("borrow.json"))
        guard case .success(let record) = admit(aged.admission(agedFile), donor: Self.agedDonor(holders: ["u2"])) else {
            Issue.record("허용되어야 한다"); return
        }
        let free = try rig()
        let freeFile = BorrowRecordFile(url: URL(fileURLWithPath: free.fixture.home).appendingPathComponent("borrow.json"))
        guard case .success = admit(free.admission(freeFile)) else { Issue.record("허용되어야 한다"); return }

        let written = try Data(contentsOf: agedFile.url)
        #expect(written == (try Data(contentsOf: freeFile.url)))
        guard case .object(let object) = try CanonJSON.parse(written),
              case .present(.object(let donor)) = object.get("donor") else { Issue.record("객체여야 한다"); return }
        #expect(object.keys == ["schema", "state", "lane_config_dir", "donor", "trigger_window", "home_windows",
                                "since_epoch", "nonce", "written_at_epoch", "home", "stage", "not_before_epoch",
                                "attempt"])
        #expect(donor.keys == ["id", "config_dir", "group"])

        let legacy = BorrowRecordFile(url: URL(fileURLWithPath: free.fixture.home).appendingPathComponent("legacy.json"))
        try StoreIO.writeAtomic(Data(Self.legacyRecordText.utf8), to: legacy.url)
        #expect(legacy.read() == .valid(record))
    }

    // MARK: - 조정자를 거친 판정

    /// 적용 단계에서 admit 만 하는 메커니즘. 거부를 조정자가 보는 결함으로 던진다 — 차용 메커니즘이
    /// 적용 안에서 admit 을 부르는 자리와 같은 모양이다.
    private struct AdmittingMechanism: MutationMechanism {
        let admission: BorrowAdmission

        func observe(_ lane: LaneID) throws -> LaneObservation { throw RebindMechanismError.unsupportedIntent }

        func apply(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws -> MutationApplyResult {
            guard case .borrow(let lane, let donor) = intent else { throw RebindMechanismError.unsupportedIntent }
            switch admission.admit(laneConfigDir: BorrowAdmissionTests.laneConfigDir, home: "work", donor: donor,
                                   inventory: QuotaGroupMapTests.inventory) {
            case .success:
                return .borrowTransitioned(BorrowTransition(lane: lane, before: .none, after: .intent(.admit),
                                                            donorID: donor.id, notBeforeEpoch: nil))
            case .failure(let refusal):
                throw MutationFault.borrowRefused(refusal)
            }
        }

        func rollback(_ lane: LaneID, spawn: BoundChildSpawner) async throws -> RollbackEffect {
            throw RebindMechanismError.unsupportedIntent
        }

        func verify(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws {}
    }

    /// rename 과 임대 판독 사이에 들어온 그룹 임대를 조정자가 `borrowRefused(.admitRefused)` 로 내고, 디스크
    /// 기록은 `none` 이며 자식은 하나도 뜨지 않는다. 계정만 맞는 임대와 디렉터리만 맞는 임대 둘 다다.
    @Test func coordinatorSurfacesTheRefusalWithNoSpawn() async throws {
        let drops: [(lineage: String, configDir: String, account: String, kind: String)] = [
            ("S2", "/elsewhere/.claude-x", "u2", "grant"),
            ("S3", QuotaGroupMapTests.dir("u6"), "renamed", "wait"),
        ]
        for drop in drops {
            let r = try rig()
            let file = BorrowRecordFile(url: URL(fileURLWithPath: r.fixture.home).appendingPathComponent("borrow.json"))
            let admission = r.admission(file) {
                r.dropLease(lineage: drop.lineage, configDir: drop.configDir, account: drop.account, kind: drop.kind)
            }
            let vault = URL(fileURLWithPath: r.fixture.home).appendingPathComponent("vault", isDirectory: true)
            try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
            let spawner = TimeoutRecordingSpawner()
            let rebind = FakeMutationMechanism()
            let coordinator = MutationCoordinator(
                vaultDirectory: vault, laneLock: try LaneLock(vaultDirectory: vault), mechanism: rebind,
                childSpawner: spawner, audit: InMemoryAuditLog(), sidecarWriter: InMemoryAtomicWriter(),
                borrow: makeBorrowWiring(mechanism: AdmittingMechanism(admission: admission), store: file, root: vault))
            let outcome = await coordinator.runBlocking(MutationRequest(
                intent: .borrow(lane: .cc, donor: Self.donor), precondition: .none, actor: .cli,
                coalescingKey: .borrow(.cc)))
            #expect(outcome == .fault(.borrowRefused(.admitRefused)), "\(drop.lineage)")
            guard case .valid(let left) = file.read() else { Issue.record("기록이 있어야 한다"); continue }
            #expect(left.phase == .none && left.donor == nil)
            #expect(spawner.timeouts.isEmpty, "spawn 0")
            #expect(rebind.read { $0.applyCount } == 0 && rebind.read { $0.rollbackCount } == 0)
        }
    }

    private func expectRevertedToNone(_ store: InMemoryBorrowRecordStore) throws {
        let writes = store.writes
        #expect(writes.map(\.phase) == [.intent(.admit), .none])
        #expect(writes.first?.donor?.group == Self.expectedGroup)
        guard case .valid(let last) = store.read() else { Issue.record("기록이 있어야 한다"); return }
        #expect(last.phase == .none && last.donor == nil)
    }
}

/// 한 번 켜지는 깃발. 훅이 불렸는지 관측한다.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set() { lock.lock(); on = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return on }
}
