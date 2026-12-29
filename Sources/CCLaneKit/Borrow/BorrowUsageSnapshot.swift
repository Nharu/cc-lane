import Foundation

/// `usage.json` 한 창의 날것 값. 셋 모두 없을 수 있다.
///
/// 앎(관측 지평·리셋 지남)은 여기서 판정하지 않는다 — 판독 시각을 아는 정책이 정한다.
struct BorrowUsageWindow: Sendable, Equatable {
    /// 분율. 클램프하지 않는다.
    let utilization: Double?
    let observedAtEpoch: Double?
    let resetsAtEpoch: Double?
}

/// `usage.json` 계정 행의 날것 값.
struct BorrowUsageRow: Sendable, Equatable {
    let id: String?
    let configDir: String?
    /// 비어 있지 않은 문자열일 때만 있다.
    let orgHash: String?
    /// 창이 `null` 이거나 객체가 아니면 `nil`.
    let fiveHour: BorrowUsageWindow?
    let sevenDay: BorrowUsageWindow?
    /// `five_hour_limit.state` 가 `unlimited` 일 때만 참. 키가 없거나 객체가 아니거나 다른 값이면 거짓이다.
    /// 참인 행은 정책이 5시간 축을 빼고 주간 축만으로 판정한다.
    var fiveHourUnlimited = false

    func window(_ kind: BorrowWindowKind) -> BorrowUsageWindow? {
        switch kind {
        case .fiveHour: return fiveHour
        case .sevenDay: return sevenDay
        }
    }
}

/// 컨트롤러가 `usage.json` 을 한 번 읽은 결과. 순수 디코더이고 TTL 을 적용하지 않는다.
///
/// 발행기의 문서 형은 인코드 전용이라 되읽을 디코더가 없다. 그래서 키 철자를 이 파일이 따로 안다.
struct BorrowUsageSnapshot: Sendable, Equatable {
    /// `written_at_epoch`. 없거나 정수가 아니면 `nil`.
    let writtenAtEpoch: Int64?
    /// `publish_interval_s`. 없거나 정수가 아니면 `nil`.
    let publishIntervalSeconds: Int64?
    let rows: [BorrowUsageRow]

    static let schema = "cc-lane-usage v1"

    /// 객체가 아니거나 스키마가 다르면 `nil` 이다. 봉투 필드와 행 필드의 결측은 `nil` 로 내보낸다.
    /// 모르는 키는 무시한다. `accounts` 가 배열이 아니면 행이 없고, 객체가 아닌 행은 건너뛴다.
    static func decode(_ data: Data) -> BorrowUsageSnapshot? {
        guard case .object(let root)? = try? CanonJSON.parse(data),
              case .present(.string(let schema)) = root.get("schema"), schema.value == Self.schema
        else { return nil }
        var rows: [BorrowUsageRow] = []
        if case .present(.array(let entries)) = root.get("accounts") {
            for entry in entries {
                guard case .object(let object) = entry else { continue }
                rows.append(row(object))
            }
        }
        return BorrowUsageSnapshot(writtenAtEpoch: integer(root.get("written_at_epoch")),
                                   publishIntervalSeconds: integer(root.get("publish_interval_s")),
                                   rows: rows)
    }

    private static func row(_ object: JSONObject) -> BorrowUsageRow {
        var fiveHour: BorrowUsageWindow?
        var sevenDay: BorrowUsageWindow?
        if case .present(.object(let windows)) = object.get("windows") {
            fiveHour = window(windows.get("five_hour"))
            sevenDay = window(windows.get("seven_day"))
        }
        let orgHash = string(object.get("org_hash")).flatMap { $0.isEmpty ? nil : $0 }
        var unlimited = false
        if case .present(.object(let limit)) = object.get("five_hour_limit") {
            unlimited = string(limit.get("state")) == "unlimited"
        }
        return BorrowUsageRow(id: string(object.get("id")), configDir: string(object.get("config_dir")),
                              orgHash: orgHash, fiveHour: fiveHour, sevenDay: sevenDay,
                              fiveHourUnlimited: unlimited)
    }

    private static func window(_ slot: Slot) -> BorrowUsageWindow? {
        guard case .present(.object(let object)) = slot else { return nil }
        return BorrowUsageWindow(utilization: number(object.get("utilization")),
                                 observedAtEpoch: number(object.get("observed_at_epoch")),
                                 resetsAtEpoch: number(object.get("resets_at_epoch")))
    }

    private static func string(_ slot: Slot) -> String? {
        guard case .present(.string(let value)) = slot else { return nil }
        return value.value
    }

    /// 유한한 JSON 숫자의 `Double`.
    private static func number(_ slot: Slot) -> Double? {
        guard case .present(.number(let value)) = slot, let double = value.doubleValue, double.isFinite else {
            return nil
        }
        return double
    }

    private static func integer(_ slot: Slot) -> Int64? {
        guard case .present(.number(let value)) = slot else { return nil }
        return value.int64Value
    }

    /// 지켜보는 cc 행. 레인 디렉터리로 먼저, 인벤토리 id `cc` 로 다음에 찾는다.
    func ccRow(laneConfigDir: String?) -> BorrowUsageRow? {
        if let laneConfigDir, let row = rows.first(where: { $0.configDir == laneConfigDir }) { return row }
        return rows.first { $0.id == LaneID.cc.rawValue }
    }

    /// 인벤토리 id 로 찾은 행.
    func row(id: String) -> BorrowUsageRow? {
        rows.first { $0.id == id }
    }

    /// 레인에 든 계정의 행. 계정을 알면 그 id 의 행이고(없으면 nil) 레인 디렉터리 행으로 대신하지 않는다 — 레인
    /// 디렉터리 행은 레인에 든 계정이 아니라 cc 계정의 사용률을 싣는다. 계정 없이 부르면 ``ccRow(laneConfigDir:)`` 다.
    func laneRow(accountID: String?, laneConfigDir: String?) -> BorrowUsageRow? {
        guard let accountID else { return ccRow(laneConfigDir: laneConfigDir) }
        return row(id: accountID)
    }

    /// 풀 판독으로 찾은 레인 행. 읽지 못했으면 어느 계정이 들었는지 몰라 행이 없다.
    func laneRow(_ occupant: LaneOccupant, laneConfigDir: String?) -> BorrowUsageRow? {
        switch occupant {
        case .bound(let slug): return laneRow(accountID: slug, laneConfigDir: laneConfigDir)
        case .unbound: return laneRow(accountID: nil, laneConfigDir: laneConfigDir)
        case .unreadable: return nil
        }
    }
}

/// 풀 파일이 답하는, 레인에 든 계정.
enum LaneOccupant: Sendable, Equatable {
    /// 바인딩의 slug.
    case bound(String)
    /// 풀은 읽었으나 그 레인의 바인딩이 없다.
    case unbound
    /// 풀 파일이 없거나 읽지 못했다.
    case unreadable

    init(pool: PoolFile?, lane: LaneID) {
        guard let pool else {
            self = .unreadable
            return
        }
        self = pool.bindings.first { $0.lane == lane.rawValue }.map { .bound($0.slug) } ?? .unbound
    }
}
