import Foundation

/// 기증자의 할당량 그룹 `L` 을 만든다. 순수 판정이고 쓰지 않는다.
///
/// `L` 은 세 출처의 합집합이다.
/// - (a) `usage.json` 행을 라우터의 그룹 규칙대로 묶었을 때 기증자와 같은 그룹인 행. 라우터와 같은
///   단위를 보장하는 것은 이 출처뿐이다 — 라우터는 발행된 `usage.json` 에서 그룹을 유도한다.
/// - (b) 인벤토리 계정 가운데 지금 디렉터리에서 읽은 신원의 조직이 기증자 조직과 같은 것. 발행이
///   아직 따라오지 못한 조직 변화를 덮는다. 넓히기만 하고 (a) 의 어느 구성원도 빼지 않는다.
/// - (c) 기증자 자신.
///
/// 조직을 두 출처 모두에서 모르는 다른 계정은 `L` 밖이다. 라우터가 조직이 없는 행을 계정 단위로
/// 떨어뜨리는 것과 같다.
///
/// `usage.json` 의 키 철자는 이 파일이 따로 안다. 발행 쪽 형은 인코드 전용이라 되읽을 디코더가 없고,
/// 디코더를 그쪽에 더하면 선언 범위가 넓어지는 데 비해 얻는 것은 철자 몇 개다.
enum QuotaGroupMap {
    static let usageSchema = "cc-lane-usage v1"
    /// 판독 상한. 계정 수십 개의 발행본은 수십 KiB 이므로 넉넉하다. 넘으면 쓸 수 없는 것으로 본다.
    static let usageReadLimit = 4 * 1024 * 1024

    /// `usage.json` 계정 행에서 그룹 판정이 쓰는 값.
    struct UsageRow: Equatable, Sendable {
        let id: String
        /// 문자열이 아니면 `nil`. 인벤토리의 디렉터리로 메운다.
        let configDir: String?
        /// 비어 있지 않은 문자열일 때만 있다. 라우터의 조직 맵과 같은 조건이다.
        let orgHash: String?
    }

    enum UsageInput: Equatable, Sendable {
        /// 없음, 읽기 실패, 상한 초과, JSON 아님, 스키마 불일치, `accounts` 가 배열이 아님.
        case unusable
        case rows([UsageRow])
    }

    static func readUsage(at url: URL) -> UsageInput {
        guard case .contents(let data) = BoundedFileRead.read(url, limit: usageReadLimit) else { return .unusable }
        return decodeUsage(data)
    }

    /// 유효성은 라우터와 같다 — 객체, 스키마 일치, `accounts` 배열. 신선도는 묻지 않는다.
    static func decodeUsage(_ data: Data) -> UsageInput {
        guard case .object(let root)? = try? CanonJSON.parse(data),
              case .present(.string(let schema)) = root.get("schema"), schema.value == usageSchema,
              case .present(.array(let entries)) = root.get("accounts")
        else { return .unusable }
        var rows: [UsageRow] = []
        for entry in entries {
            // 객체가 아닌 행은 라우터의 jq 판독을 깨뜨린다. 그런 문서로 그룹을 만들지 않는다.
            guard case .object(let object) = entry else { return .unusable }
            // id 가 없는 행은 어느 계정도 가리키지 않는다.
            guard case .present(.string(let id)) = object.get("id") else { continue }
            var configDir: String?
            if case .present(.string(let dir)) = object.get("config_dir") { configDir = dir.value }
            var orgHash: String?
            if case .present(.string(let hash)) = object.get("org_hash"), !hash.value.isEmpty { orgHash = hash.value }
            rows.append(UsageRow(id: id.value, configDir: configDir, orgHash: orgHash))
        }
        return .rows(rows)
    }

    /// 라우터의 그룹 키 — 조직 해시가 있으면 `org:<hash>`, 없으면 `acct:<id>`.
    static func groupKey(_ row: UsageRow) -> String {
        if let orgHash = row.orgHash { return "org:" + orgHash }
        return "acct:" + row.id
    }

    /// `identity` 는 계정 디렉터리에서 조직 해시를 읽는다. 시험은 픽스처 신원을 넣는다.
    static func build(donor: BorrowGroupMember, usage: UsageInput, inventory: [InventoryAccount],
                      identity: (String) -> OrgHash? = { AccountIdentity.read(configDir: $0).orgHash })
        -> Result<[BorrowGroupMember], BorrowRefusal> {
        guard case .rows(let rows) = usage else { return .failure(.usageUnusable) }

        let donorRow = rows.first { $0.id == donor.id }
        let donorKey = donorRow.map(groupKey) ?? "acct:" + donor.id

        // 기증자 조직. 두 출처가 서로 다르면 둘 다 쓴다 — 어느 쪽이 맞는지 모르는 채로 하나를 고르면
        // 다른 쪽 조직의 계정이 배제에서 빠지고, 둘 다 쓰면 잃는 것은 차용 후보 몇이다.
        var donorOrgs: Set<String> = []
        if let hash = donorRow?.orgHash { donorOrgs.insert(hash) }
        if let hash = identity(donor.configDir) { donorOrgs.insert(hash.value) }
        guard !donorOrgs.isEmpty else { return .failure(.donorGroupUnknown) }

        let inventoryDirs = Dictionary(inventory.map { ($0.id, $0.configDir) }, uniquingKeysWith: { first, _ in first })
        var members: Set<BorrowGroupMember> = [donor]
        for row in rows where groupKey(row) == donorKey {
            guard let dir = row.configDir ?? inventoryDirs[row.id] else { continue }
            members.insert(BorrowGroupMember(id: row.id, configDir: dir))
        }
        for account in inventory {
            guard let hash = identity(account.configDir), donorOrgs.contains(hash.value) else { continue }
            members.insert(BorrowGroupMember(id: account.id, configDir: account.configDir))
        }
        return .success(members.sorted { ($0.id, $0.configDir) < ($1.id, $1.configDir) })
    }
}
