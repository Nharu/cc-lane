import Foundation
import Testing
@testable import CCLaneKit

/// 대여 등록 필드(`interactive_lending`)의 어떤 값도 사람의 차용 안전망을 바꾸지 않는다.
///
/// 임시 홈에 인벤토리를 실제로 쓰고 제품 판독(`BorrowInventoryFile`, 스케줄러 판독)으로 읽는다. 결함 값은
/// 연성 위반이라 인벤토리가 유효한 채 등록 아님으로 읽혀야 한다 — 거부되면 인터록이 닫히고 예약 홈을
/// 잃는다. cc 는 어느 등록 상태에서도 차용 기증자가 아니다.
@Suite struct BorrowInventorySoftFaultTests {
    private let trash = FixtureTrash()
    private typealias F = BorrowPolicyFixture

    /// 키 없음, 두 정상 값, 값 밖 문자열, 문자열 아닌 값, `null`.
    private static let ccLendingValues: [String?] = [nil, "\"auto\"", "\"off\"", "\"on\"", "true", "null"]

    private func write(_ f: InventoryFixture, ccLending: String?, uLending: String? = nil) throws {
        try f.write(InventoryFixture.document([
            InventoryFixture.account("cc", f.accountDirectory("cc"), reserved: true, lending: ccLending),
            InventoryFixture.account("u1", f.accountDirectory("u1"), unattended: "enabled", lending: uLending),
        ]))
    }

    private func gatherer(_ f: InventoryFixture) throws -> SchedulerFactsGatherer {
        let root = URL(fileURLWithPath: f.home)
        let env = EngineEnv(vaultRoot: root.appendingPathComponent("vault", isDirectory: true),
                            runStateRoot: root.appendingPathComponent("run", isDirectory: true),
                            laneConfigRoots: ["cc": URL(fileURLWithPath: f.accountDirectory("cc"))])
        let field = try #require(LegacyGenerationField("ccSwap" + "Generation"))
        return SchedulerFactsGatherer(
            laneRoot: f.accountDirectory("cc"),
            inventory: InventoryStore(file: f.inventory, prefix: f.prefix),
            lanes: LaneBindingReader(env: env, interlock: LegacyCoexistenceInterlock(field: field)),
            usage: ReservedUsageReader(usageFile: root.appendingPathComponent("usage.json")),
            leases: RouterLeaseTable(leasesDirectory: f.environment.leasesDirectory, probe: FakeProcessProbe(),
                                     bootEpoch: { InventoryFixture.bootEpoch }),
            census: DirLivenessCensus(accountHome: f.home))
    }

    /// 판독 하나에 대한 안전망 단언 전부.
    private func expectNetIntact(_ f: InventoryFixture, _ note: String) throws {
        let accounts = try #require(BorrowInventoryFile(environment: f.environment).accounts(), "\(note)")
        #expect(accounts.map(\.id) == ["cc", "u1"], "\(note)")
        #expect(BorrowInterlock.evaluate(enabled: true, inventory: accounts), "\(note)")
        #expect(HomeBindingMechanism.reservedHome(accounts)?.slug.rawValue == "cc", "\(note)")

        guard case .valid(let facts) = try gatherer(f).readInventory() else {
            Issue.record("스케줄러 판독이 무효다: \(note)")
            return
        }
        #expect(facts.map(\.id) == ["cc", "u1"], "\(note)")
        #expect(facts.first { $0.id == "cc" }?.isInteractiveOnly == true, "\(note)")

        let rows = accounts.map { account in
            F.row(account.id, org: "o-\(account.id)",
                  five: F.window(0.1, observed: Double(F.now - 10)),
                  seven: F.window(0.1, observed: Double(F.now - 10)),
                  configDir: account.configDir)
        }
        let screen = BorrowPolicy.screenCandidates(inventory: accounts, snapshot: F.snapshot(writtenAt: F.now, rows),
                                                   now: F.now, excludedGroups: BorrowExcludedGroups(), excludedIDs: [])
        #expect(screen.tokens["cc"] == .notUnattended, "\(note)")
        #expect(!screen.ranked.contains { $0.id == "cc" }, "\(note)")
        #expect(screen.ranked.map(\.id) == ["u1"], "\(note)")
    }

    @Test func everyCCLendingValueKeepsTheNetOpen() throws {
        for value in Self.ccLendingValues {
            let f = try InventoryFixture(trash: trash)
            try write(f, ccLending: value)
            try expectNetIntact(f, value ?? "없음")
        }
    }

    @Test func lendingNotReservedFaultKeepsTheNetOpen() throws {
        let f = try InventoryFixture(trash: trash)
        try write(f, ccLending: "\"auto\"", uLending: "\"auto\"")
        let root = try f.root()
        #expect(InventoryValidator.violations(of: root, prefix: f.prefix)
                == [.init(reason: .lendingNotReserved, account: "u1")])
        try expectNetIntact(f, "u1 lending-not-reserved")
    }

    /// 예약 행은 무인 꺼짐이 먼저 걸려 `notUnattended` 로 빠지고, 무인 꺼짐을 피한 예약 행은 `reserved` 로 빠진다.
    @Test func reservedRowIsNeverADonorWhateverItsEnrollment() {
        for lending in [InteractiveLending.auto, .off] {
            var object = JSONObject()
            object.set(AccountField.id, .mint("cc"))
            object.set(AccountField.configDir, .mint("/acct/cc"))
            object.set(AccountField.label, .mint("cc"))
            object.set(AccountField.interactiveReserved, .mint(true))
            object.set(AccountField.unattended, .mint(UnattendedState.enabled.rawValue))
            object.set(AccountField.addedAt, .mint("2026-10-01T00:00:00Z"))
            object.set(AccountField.interactiveLending, .mint(lending.rawValue))
            guard let reservedEnabled = InventoryAccount(object) else {
                Issue.record("타입으로 읽히지 않는다")
                continue
            }
            let rows = [F.row("cc", org: "occ", five: F.window(0.1, observed: Double(F.now - 10)),
                              seven: F.window(0.1, observed: Double(F.now - 10)))]
            let screen = BorrowPolicy.screenCandidates(inventory: [reservedEnabled],
                                                       snapshot: F.snapshot(writtenAt: F.now, rows), now: F.now,
                                                       excludedGroups: BorrowExcludedGroups(), excludedIDs: [])
            #expect(screen.tokens == ["cc": .reserved], "\(lending)")
            #expect(screen.ranked.isEmpty, "\(lending)")
        }
    }
}
