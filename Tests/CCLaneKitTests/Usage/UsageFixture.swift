import Testing
import Foundation
@testable import CCLaneKit

/// 사용량 발행기 시험의 임시 홈. 인벤토리·계정 디렉터리·사용량 파일·트래커 plist 가 전부 이 디렉터리
/// 아래이므로 어떤 경로도 사용자의 실제 설정 디렉터리·키체인·인벤토리·트래커 plist 에 닿지 않는다.
struct UsageFixture {
    let inventory: InventoryFixture
    let environment: UsageEnvironment

    /// 고정 시계. 트래커 시각은 전부 이 값에서 상대로 잡는다.
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static var nowEpoch: Double { now.timeIntervalSince1970 }

    /// 합성 조직 uuid 둘. 실제 조직이 아니다.
    static let orgA = "00000000-0000-4000-8000-000000000001"
    static let orgB = "00000000-0000-4000-8000-000000000002"
    /// `orgA` 의 sha256 앞 16 hex. 구현이 아니라 `shasum -a 256` 으로 따로 계산한 값이다.
    static let orgAHash = "11e594f481958c10"

    init(trash: FixtureTrash) throws {
        inventory = try InventoryFixture(trash: trash)
        environment = try UsageEnvironment.resolve(home: inventory.home, xdgConfigHome: nil, xdgStateHome: nil,
                                                   trackerPlist: inventory.home + "/tracker/usage.plist")
    }

    var usageFile: URL { environment.usageFile }
    var trackerPlist: URL { environment.trackerPlist }

    func publisher(interval: Int64 = 60) -> UsagePublisher {
        UsagePublisher(environment: environment, publishIntervalSeconds: interval)
    }

    /// 계정 디렉터리를 만들고, 조직이 주어지면 로그인한 모양의 `.claude.json` 을 둔다.
    @discardableResult
    func account(_ name: String, org: String?) throws -> String {
        let directory = inventory.prefix + name
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        if let org {
            let text = "{\"numStartups\": 3, \"oauthAccount\": {\"organizationUuid\": \"\(org)\", "
                + "\"emailAddress\": \"fixture@example.invalid\"}}\n"
            try Data(text.utf8).write(to: AccountIdentity.file(configDir: directory))
        }
        return directory
    }

    /// 인벤토리 파일. 계정은 `(id, config_dir)` 순서 그대로 싣는다.
    func writeInventory(_ accounts: [(id: String, configDir: String)]) throws {
        try inventory.write(InventoryFixture.document(accounts.map {
            InventoryFixture.account($0.id, $0.configDir, unattended: "enabled")
        }))
    }

    func writeTracker(_ profilesJSON: String, asBase64String: Bool = false, modifiedAgo: Double = 10) throws {
        try writeTrackerFile(Self.plist(profilesJSON, asBase64String: asBase64String),
                             modifiedAt: Self.nowEpoch - modifiedAgo)
    }

    /// `profiles_v3` 에 plist 값을 그대로 싣는 트래커. 값이 `nil` 이면 키를 싣지 않는다.
    func writeTrackerValue(_ value: Any?, format: PropertyListSerialization.PropertyListFormat = .binary,
                           modifiedAt: Double) throws {
        var root: [String: Any] = ["other": 1]
        if let value { root[TrackerIngest.profilesKey] = value }
        try writeTrackerFile(PropertyListSerialization.data(fromPropertyList: root, format: format, options: 0),
                             modifiedAt: modifiedAt)
    }

    /// 트래커 자리에 원시 파일 바이트를 쓰고 mtime 을 맞춘다. mtime 은 소수 초도 그대로 둔다.
    func writeTrackerFile(_ bytes: Data, modifiedAt: Double) throws {
        try FileManager.default.createDirectory(at: trackerPlist.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try bytes.write(to: trackerPlist)
        try setTrackerModified(modifiedAt)
    }

    func setTrackerModified(_ epoch: Double) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: epoch)],
                                              ofItemAtPath: trackerPlist.path)
    }

    func usageBytes() throws -> Data? {
        try StoreIO.readData(at: usageFile)
    }

    // MARK: - 트래커 픽스처

    /// 트래커 plist. `profiles_v3` 는 JSON 바이트를 데이터로, 또는 그 base64 문자열로 싣는다.
    static func plist(_ profilesJSON: String, asBase64String: Bool = false) throws -> Data {
        let payload = Data(profilesJSON.utf8)
        let value: Any = asBase64String ? payload.base64EncodedString() : payload
        return try PropertyListSerialization.data(
            fromPropertyList: ["profiles_v3": value, "otherKey": "untouched"], format: .binary, options: 0)
    }

    /// 유닉스 epoch 를 트래커 시각(2001-01-01 기준 초)으로.
    static func cocoa(_ epoch: Double) -> Double { epoch - 978_307_200 }

    /// 프로필 한 행의 JSON. 퍼센트는 **토큰 그대로** 싣는다 — 십진 변환의 정확성을 토큰 단위로 보기 위해서다.
    static func profile(org: String? = orgA, name: String = "fixture", weekly: String = "45",
                        session: String? = "12.5", weeklyResetIn: Double? = 86_400, sessionResetIn: Double? = 3600,
                        updatedAgo: Double? = 60) -> String {
        var usage = ["\"weeklyPercentage\": \(weekly)"]
        if let session { usage.append("\"sessionPercentage\": \(session)") }
        if let weeklyResetIn { usage.append("\"weeklyResetTime\": \(cocoaToken(nowEpoch + weeklyResetIn))") }
        if let sessionResetIn { usage.append("\"sessionResetTime\": \(cocoaToken(nowEpoch + sessionResetIn))") }
        if let updatedAgo { usage.append("\"lastUpdated\": \(cocoaToken(nowEpoch - updatedAgo))") }
        let orgField = org.map { "\"organizationId\": \"\($0)\", " } ?? ""
        return "{\"name\": \"\(name)\", \(orgField)\"claudeUsage\": {\(usage.joined(separator: ", "))}}"
    }

    // MARK: - 리셋권 계약 고정 입력

    /// 합성 조직 uuid 둘 더. 계약 고정 입력의 네 계정이 서로 다른 조직에 있어야 한다.
    static let orgC = "00000000-0000-4000-8000-000000000003"
    static let orgD = "00000000-0000-4000-8000-000000000004"

    /// 계약 고정 입력의 계정 순서와 조직. `spare` 는 로그인 기록이 없다.
    static let contractAccounts: [(id: String, org: String?)] = [
        ("work", orgA), ("busy", orgB), ("late", orgC), ("full", orgD), ("spare", nil),
    ]

    /// 계약 고정 입력의 창 값을 주는 트래커 행. 갱신은 전부 60초 전, 5시간 리셋은 전부 1시간 뒤다.
    static let contractProfiles: [String] = [
        profile(org: orgA, name: "work", weekly: "35", session: "12.5", weeklyResetIn: 86_400),
        profile(org: orgB, name: "busy", weekly: "30", session: "40", weeklyResetIn: 7200),
        profile(org: orgC, name: "late", weekly: "70", session: "10", weeklyResetIn: 345_600),
        profile(org: orgD, name: "full", weekly: "99", session: "20", weeklyResetIn: 432_000),
    ]

    /// 계약 고정 입력의 계정 디렉터리·인벤토리·트래커를 쓴다. 리셋권 기록은 호출자가 둔다.
    func writeContractInputs() throws {
        var inventory: [(id: String, configDir: String)] = []
        for account in Self.contractAccounts {
            inventory.append((account.id, try self.account(account.id, org: account.org)))
        }
        try writeInventory(inventory)
        try writeTracker("[" + Self.contractProfiles.joined(separator: ", ") + "]")
    }

    // MARK: - 이력·대조 행·관측 로그

    var historyDirectory: URL { environment.usageHistoryDirectory }
    var weeklyResetsFile: URL { environment.weeklyResetsFile }
    var routeObserveFile: URL { environment.routeObserveFile }
    var weeklyResetStateFile: URL { environment.weeklyResetStateFile }
    var weeklyResetMissesFile: URL { environment.weeklyResetMissesFile }

    /// 주간 리셋 기억 파일 자리에 원시 바이트를 둔다.
    func writeWeeklyResetState(_ bytes: Data) throws {
        try FileManager.default.createDirectory(at: weeklyResetStateFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try bytes.write(to: weeklyResetStateFile)
    }

    /// 관측 로그 계약 픽스처의 바이트.
    static func routeObserveContract() throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/UsageContract/route-observe.jsonl"))
    }

    /// 라우터 관측 로그 자리에 바이트를 쓴다.
    func writeRouteObserve(_ bytes: Data) throws {
        try FileManager.default.createDirectory(at: routeObserveFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try bytes.write(to: routeObserveFile)
    }

    /// usage.json 자리에 손으로 쓴 직전 문서를 둔다.
    func writeUsage(_ text: String) throws {
        try FileManager.default.createDirectory(at: usageFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: usageFile)
    }

    /// 직전 usage.json 의 계정 한 항목. 주간 창만 싣는다.
    static func usageAccount(_ id: String, orgHash: String?, weekly: String?, resetsAt: Double,
                             observedAt: Double) -> String {
        let org = orgHash.map { "\"\($0)\"" } ?? "null"
        let window = weekly.map {
            "{\"utilization\": \($0), \"resets_at_epoch\": \(token(resetsAt)), "
                + "\"observed_at_epoch\": \(token(observedAt)), \"source\": \"tracker\"}"
        } ?? "null"
        return "{\"id\": \"\(id)\", \"config_dir\": \"/fixture/\(id)\", \"org_hash\": \(org), "
            + "\"windows\": {\"five_hour\": null, \"seven_day\": \(window)}}"
    }

    static func usageDocument(writtenAt: Int64, accounts: [String]) -> String {
        "{\"schema\": \"cc-lane-usage v1\", \"written_at_epoch\": \(writtenAt), \"publish_interval_s\": 60, "
            + "\"accounts\": [\(accounts.joined(separator: ", "))]}\n"
    }

    /// 이력 디렉터리의 날짜 파일에 원시 바이트를 쓴다.
    func writeHistory(day: UTCDay, _ text: String) throws {
        try FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: historyDirectory.appendingPathComponent(day.fileName))
    }

    /// 리셋권 기록을 쓴다.
    func writeResetPasses(_ passes: [ResetPass]) throws {
        var draft = ResetPassDraft.empty()
        draft.passes = passes.map(\.object)
        try FileManager.default.createDirectory(at: environment.resetPassFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(CanonJSON.encode(draft.root, .pretty)).write(to: environment.resetPassFile)
    }

    // MARK: - 대여

    /// 대여에 등록된 cc(예약·무인 꺼짐·`auto`, 조직 A)와 무인 계정 u1(조직 B)의 계정 디렉터리와 인벤토리.
    /// 둘 다 로그인한 모양이다.
    func writeLendingInventory() throws {
        let cc = try account("cc", org: Self.orgA)
        let u1 = try account("u1", org: Self.orgB)
        try inventory.write(InventoryFixture.document([
            InventoryFixture.account("cc", cc, reserved: true, lending: "\"auto\""),
            InventoryFixture.account("u1", u1, unattended: "enabled"),
        ]))
    }

    /// cc 와 u1 의 트래커 행. 퍼센트는 토큰 그대로다.
    func writeLendingTracker(ccWeekly: String = "45", ccSession: String = "12.5", ccWeeklyResetIn: Double = 86_400,
                             u1Weekly: String = "30", u1Session: String = "10") throws {
        let cc = Self.profile(org: Self.orgA, name: "cc", weekly: ccWeekly, session: ccSession,
                              weeklyResetIn: ccWeeklyResetIn)
        let u1 = Self.profile(org: Self.orgB, name: "u1", weekly: u1Weekly, session: u1Session)
        try writeTracker("[\(cc), \(u1)]")
    }

    /// 가짜 대여 원천. 차용 스위치는 켜졌고, 인터록은 임시 홈의 인벤토리를 제품 판독으로 읽고, 홈 조직은 조직
    /// A 다. 자동 대여 효력은 기본으로 있다 — 기존 대여 시험의 기대를 그대로 두고, 효력 없음 시나리오만 거짓을
    /// 넘긴다. 바인딩 슬러그는 기본으로 모르고, 차용 기록은 기본으로 없고, 슬러그의 조직은 기본으로 모른다.
    /// 볼트·라우터 임대 표에 닿지 않는다. `homeOrgReads` 를 주면 바인딩을 읽을 때마다 하나씩 센다.
    func lendingSources(homeOrg: String? = orgAHash,
                        bindingSlug: String? = nil,
                        borrowRecord: BorrowRecordRead = .absent,
                        homeOrgForSlug: @escaping @Sendable (String) -> String? = { _ in nil },
                        homeOrgReads: ReadCounter? = nil,
                        autoLendingEffective: @escaping @Sendable () -> Bool = { true },
                        lentLive: @escaping @Sendable (String) -> Int64? = { _ in 0 }) -> LendingSources {
        let environment = inventory.environment
        return LendingSources(borrowEnabled: { true }, autoLendingEffective: autoLendingEffective,
                              borrowInventory: { BorrowInventoryFile(environment: environment).accounts() },
                              binding: {
                                  homeOrgReads?.increment()
                                  return LendingSources.Binding(slug: bindingSlug, homeOrg: homeOrg)
                              },
                              borrowRecord: { borrowRecord }, homeOrgForSlug: homeOrgForSlug, lentLive: lentLive)
    }

    func publisher(interval: Int64 = 60, sources: LendingSources) -> UsagePublisher {
        UsagePublisher(environment: environment, publishIntervalSeconds: interval, lendingSources: sources)
    }

    var lendingStateFile: URL { environment.lendingStateFile }

    func lendingState() -> LendingStateRead {
        LendingStateStore(file: lendingStateFile).read()
    }

    /// 상태 파일 자리에 원시 바이트를 둔다.
    func writeLendingState(_ bytes: Data) throws {
        try FileManager.default.createDirectory(at: lendingStateFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try bytes.write(to: lendingStateFile)
    }

    /// 발행된 usage.json 의 계정 행 하나. 없으면 `nil`.
    func publishedRow(_ id: String) throws -> JSONObject? {
        guard case .object(let envelope) = try CanonJSON.parse(try #require(try usageBytes())),
              case .present(.array(let accounts)) = envelope.get("accounts")
        else { return nil }
        for case .object(let account) in accounts {
            if case .present(.string(let rowID)) = account.get("id"), rowID.value == id { return account }
        }
        return nil
    }

    /// 발행된 계정 행의 `lending` 객체. 키가 없으면 `nil`.
    func publishedLending(_ id: String) throws -> JSONObject? {
        guard case .present(.object(let lending))? = try publishedRow(id)?.get("lending") else { return nil }
        return lending
    }

    // MARK: - 5시간 한도

    var fiveHourLimitStateFile: URL { environment.fiveHourLimitStateFile }

    /// 5시간 한도 판정 기억 파일 자리에 원시 바이트를 둔다.
    func writeFiveHourLimitState(_ bytes: Data) throws {
        try FileManager.default.createDirectory(at: fiveHourLimitStateFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try bytes.write(to: fiveHourLimitStateFile)
    }

    /// 조직 해시마다 판정 하나를 실은 판정 기억(진행 중 구간 없음).
    static func fiveHourLimitState(_ states: [(orgHash: String, state: String)]) -> Data {
        let orgs = states.map {
            "{\"org_hash\": \"\($0.orgHash)\", \"state\": \"\($0.state)\", \"decided_at\": null, \"run\": null}"
        }
        return Data(("{\"schema\": \"cc-lane-five-hour-limit-state v1\", \"orgs\": [\(orgs.joined(separator: ", "))]}\n")
            .utf8)
    }

    /// 대여에 등록된 cc(예약·무인 꺼짐·`auto`)와 무인 계정들의 계정 디렉터리와 인벤토리. 계정마다 조직(`nil` 이면
    /// 로그인 기록 없음)과 `five_hour_limit` 값의 JSON 조각(`nil` 이면 키 없음)을 준다.
    func writeFiveHourLimitInventory(ccOrg: String?, ccLimit: String? = nil,
                                     others: [(id: String, org: String?, limit: String?)]) throws {
        let cc = try account("cc", org: ccOrg)
        var rows = [InventoryFixture.account("cc", cc, reserved: true, lending: "\"auto\"", fiveHourLimit: ccLimit)]
        for other in others {
            let directory = try account(other.id, org: other.org)
            rows.append(InventoryFixture.account(other.id, directory, unattended: "enabled", fiveHourLimit: other.limit))
        }
        try inventory.write(InventoryFixture.document(rows))
    }

    /// 발행된 계정 행의 `five_hour_limit` 를 `(state, source)` 로. 키가 없으면 `nil`.
    func publishedFiveHourLimit(_ id: String) throws -> (state: String, source: String)? {
        guard case .present(.object(let limit))? = try publishedRow(id)?.get("five_hour_limit"),
              case .present(.string(let state)) = limit.get("state"),
              case .present(.string(let source)) = limit.get("source")
        else { return nil }
        return (state.value, source.value)
    }

    /// 발행된 계정 행의 `exhausted_until_epoch`. `null` 이면 `nil`.
    func publishedExhaustedUntil(_ id: String) throws -> Double? {
        guard case .present(.number(let value))? = try publishedRow(id)?.get("exhausted_until_epoch") else {
            return nil
        }
        return value.doubleValue
    }
}

/// 원천 호출 횟수. 발행기가 한 회차에 원천을 몇 번 읽는지 단언한다.
final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.lock()
        defer { lock.unlock() }
        value += 1
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

extension UsageFixture {

    private static func token(_ value: Double) -> String {
        value == value.rounded() ? String(Int64(value)) : String(value)
    }

    private static func cocoaToken(_ epoch: Double) -> String {
        let value = cocoa(epoch)
        return value == value.rounded() ? String(Int64(value)) : String(value)
    }
}
