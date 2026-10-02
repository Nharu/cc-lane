import Testing
import Foundation
@testable import CCLaneKit

/// 기증자 할당량 그룹 구성. 픽스처는 이 파일 안의 리터럴이고, 기대 집합은 라우터의 그룹 규칙
/// (`org_hash` 가 비어 있지 않은 문자열이면 `org:<hash>`, 아니면 `acct:<id>`)으로 손으로 셈한 것이다.
@Suite struct QuotaGroupMapTests {
    private let trash = FixtureTrash()

    static let orgA = OrgHash(organizationUUID: "fixture-org-a")
    static let orgB = OrgHash(organizationUUID: "fixture-org-b")
    static let orgHome = OrgHash(organizationUUID: "fixture-org-home")

    static func dir(_ id: String) -> String { "/fixture/.claude-\(id)" }

    /// 공유 픽스처의 `usage.json`. 행마다 라우터가 매기는 그룹 키를 주석으로 단다.
    static var usageText: String {
        """
        {"schema": "cc-lane-usage v1", "written_at_epoch": 1790416800, "publish_interval_s": 300, "accounts": [
          {"id": "u1", "config_dir": "\(dir("u1"))", "org_hash": "\(orgA.value)", "login": "ok"},
          {"id": "u2", "config_dir": "\(dir("u2"))", "org_hash": "\(orgA.value)", "login": "ok"},
          {"id": "u3", "config_dir": "\(dir("u3"))", "org_hash": null, "login": "unknown"},
          {"id": "u4", "config_dir": "\(dir("u4"))", "org_hash": "\(orgB.value)", "login": "ok"},
          {"id": "u5", "config_dir": "\(dir("u5"))", "org_hash": "", "login": "logged-out"},
          {"id": "u7", "config_dir": "\(dir("u7"))", "org_hash": null, "login": "unknown"},
          {"id": "work", "config_dir": "\(dir("work"))", "org_hash": "\(orgHome.value)", "login": "ok"}
        ]}
        """
        // 그룹 키: u1·u2 → org:A, u3 → acct:u3, u4 → org:B, u5 → acct:u5(빈 해시), u7 → acct:u7, work → org:home
    }

    /// 지금 디렉터리에서 읽히는 신원. u2 는 로그아웃(조직 모름), u6 은 아직 발행에 오르지 않은 계정이다.
    static let identities: [String: OrgHash] = [
        dir("u1"): orgA, dir("u4"): orgB, dir("u5"): orgA, dir("u6"): orgA, dir("u7"): orgA,
        dir("work"): orgHome,
    ]

    static func identity(_ configDir: String) -> OrgHash? { identities[configDir] }

    static var inventory: [InventoryAccount] {
        ["u1", "u2", "u3", "u4", "u5", "u6", "u7", "work"].compactMap { id in
            guard case .object(let object)? = try? CanonJSON.parse(Data(InventoryFixture.account(id, dir(id)).utf8))
            else { return nil }
            return InventoryAccount(object)
        }
    }

    static func member(_ id: String) -> BorrowGroupMember { BorrowGroupMember(id: id, configDir: dir(id)) }

    private func build(donor: String, usage: QuotaGroupMap.UsageInput? = nil)
        -> Result<[BorrowGroupMember], BorrowRefusal> {
        QuotaGroupMap.build(donor: Self.member(donor),
                            usage: usage ?? QuotaGroupMap.decodeUsage(Data(Self.usageText.utf8)),
                            inventory: Self.inventory, identity: Self.identity)
    }

    // MARK: - 기대 집합

    @Test func fixtureInventoryIsComplete() {
        #expect(Self.inventory.count == 8)
    }

    /// 라우터 그룹 {u1, u2} 에 신원이 조직 A 인 u5·u6·u7 이 더해진다. 조직이 다른 u4, 조직을 모르는 u3,
    /// 홈은 들지 않는다.
    @Test func donorGroupIsRouterGroupWidenedByIdentity() {
        #expect(build(donor: "u1") == .success(["u1", "u2", "u5", "u6", "u7"].map(Self.member)))
    }

    @Test func routerGroupAloneMatchesTheRouterRule() throws {
        guard case .rows(let rows) = QuotaGroupMap.decodeUsage(Data(Self.usageText.utf8)) else {
            Issue.record("행이 읽혀야 한다"); return
        }
        let donorKey = QuotaGroupMap.groupKey(try #require(rows.first { $0.id == "u1" }))
        #expect(donorKey == "org:\(Self.orgA.value)")
        #expect(rows.filter { QuotaGroupMap.groupKey($0) == donorKey }.map(\.id) == ["u1", "u2"])
        #expect(rows.map(QuotaGroupMap.groupKey) == [
            "org:\(Self.orgA.value)", "org:\(Self.orgA.value)", "acct:u3", "org:\(Self.orgB.value)", "acct:u5",
            "acct:u7", "org:\(Self.orgHome.value)",
        ])
    }

    /// 신원 합집합은 넓히기만 한다 — 신원을 모두 지워도 라우터 그룹은 그대로 남는다.
    @Test func identityUnionOnlyWidens() {
        let routerOnly = QuotaGroupMap.build(donor: Self.member("u1"),
                                             usage: QuotaGroupMap.decodeUsage(Data(Self.usageText.utf8)),
                                             inventory: Self.inventory, identity: { _ in nil })
        #expect(routerOnly == .success(["u1", "u2"].map(Self.member)))
        guard case .success(let narrow) = routerOnly, case .success(let wide) = build(donor: "u1") else {
            Issue.record("둘 다 성공해야 한다"); return
        }
        #expect(Set(narrow).isSubset(of: Set(wide)))
    }

    /// 행에 조직이 없는 기증자는 라우터에서 계정 단위다. 신원이 조직을 알면 그 조직의 인벤토리 계정이 더해진다.
    @Test func donorKnownOnlyByIdentityStillGroups() {
        #expect(build(donor: "u7") == .success(["u1", "u5", "u6", "u7"].map(Self.member)))
    }

    /// 두 출처의 기증자 조직이 다르면 둘 다 쓴다.
    @Test func disagreeingDonorOrgsAreBothUsed() {
        let identity: (String) -> OrgHash? = { $0 == Self.dir("u4") ? Self.orgA : Self.identity($0) }
        let result = QuotaGroupMap.build(donor: Self.member("u4"),
                                         usage: QuotaGroupMap.decodeUsage(Data(Self.usageText.utf8)),
                                         inventory: Self.inventory, identity: identity)
        #expect(result == .success(["u1", "u4", "u5", "u6", "u7"].map(Self.member)))
    }

    // MARK: - 거부

    @Test func donorWithUnknownOrgIsRefused() {
        #expect(build(donor: "u3") == .failure(.donorGroupUnknown))
    }

    @Test func unusableUsageIsRefused() throws {
        let valid = Self.usageText
        let cases: [(String, String)] = [
            ("JSON 아님", "not json"),
            ("배열", "[]"),
            ("스키마 불일치", valid.replacingOccurrences(of: "cc-lane-usage v1", with: "cc-lane-usage v2")),
            ("스키마 없음", valid.replacingOccurrences(of: "\"schema\": \"cc-lane-usage v1\", ", with: "")),
            ("accounts 비배열", "{\"schema\": \"cc-lane-usage v1\", \"accounts\": {}}"),
            ("accounts 없음", "{\"schema\": \"cc-lane-usage v1\"}"),
            ("객체 아닌 행", "{\"schema\": \"cc-lane-usage v1\", \"accounts\": [1]}"),
        ]
        for (why, text) in cases {
            #expect(QuotaGroupMap.decodeUsage(Data(text.utf8)) == .unusable, "\(why)")
            #expect(build(donor: "u1", usage: QuotaGroupMap.decodeUsage(Data(text.utf8))) == .failure(.usageUnusable),
                    "\(why)")
        }
    }

    @Test func absentAndOversizeUsageFilesAreUnusable() throws {
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-quota-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        let file = root.appendingPathComponent("usage.json")
        #expect(QuotaGroupMap.readUsage(at: file) == .unusable)
        try Data(Self.usageText.utf8).write(to: file)
        guard case .rows(let rows) = QuotaGroupMap.readUsage(at: file) else { Issue.record("행이 읽혀야 한다"); return }
        #expect(rows.count == 7)
        try Data(repeating: 0x20, count: QuotaGroupMap.usageReadLimit + 1).write(to: file)
        #expect(QuotaGroupMap.readUsage(at: file) == .unusable)
    }

    /// 신선도는 묻지 않는다 — 오래된 발행본도 그룹을 낸다.
    @Test func staleUsageIsStillUsable() {
        let stale = Self.usageText.replacingOccurrences(of: "1790416800", with: "1")
        #expect(build(donor: "u1", usage: QuotaGroupMap.decodeUsage(Data(stale.utf8)))
                == .success(["u1", "u2", "u5", "u6", "u7"].map(Self.member)))
    }
}
