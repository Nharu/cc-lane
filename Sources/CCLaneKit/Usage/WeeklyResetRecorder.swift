import Foundation

/// 주간 리셋 대조 행(`weekly-resets.jsonl`), 스키마 `cc-lane-weekly-reset v1`.
///
/// 발행기가 usage.json 을 바꿔 쓰기 전에 같은 잠금 아래에서 직전 문서를 읽어 두고, 쓰기가 끝난 뒤 이 기록자를
/// 부른다. 직전 문서의 그룹 주간 창 `resets_at`(R)이 이번 발행 시각 이하이고 행 파일에 `(group, R)` 행이
/// 아직 없으면 한 행을 덧붙인다. R 이 같은지는 허용 오차로 가른다(`sameReset`). 리셋 직전 잔여는 그 직전 문서에서, W7 은 라우터 관측 로그에서 읽는다 —
/// cc-lane 은 W7 을 다시 계산하지 않는다. 관측 로그는 쓸 행이 있을 때만 읽는다.
///
/// 그룹은 라우터와 같은 규칙이다 — 조직 해시가 있으면 `org:<hash>`, 없으면 `acct:<id>`. 그룹의 주간 창은
/// 구성 계정 가운데 관측 시각이 가장 늦은 것(같으면 사용률이 큰 것)이다. 행 파일은 정리하지 않는다.
///
/// 실패는 던지지 않는다 — 경고 문자열로 돌려주고, 발행의 성공과 usage.json 은 그대로다.
struct WeeklyResetRecorder: Sendable {
    let rowsFile: URL
    let observeLog: RouteObserveLog

    static let schema = "cc-lane-weekly-reset v1"
    /// 직전 usage.json 과 행 파일의 판독 상한(16 MiB).
    static let readLimit = 16 * 1024 * 1024

    /// 리셋을 넘은 그룹 하나.
    struct Due: Equatable, Sendable {
        let group: String
        let resetAt: Double
        /// 그룹의 계정 id, 직전 문서 순서.
        let members: [String]
        let utilization: Double
        let observedAt: Double
    }

    /// 덮어쓰기 전 usage.json. 없거나 읽지 못하거나 스키마가 다르면 `nil` 이고, 그 발행에서는 행을 쓰지 않는다.
    static func previousDocument(at file: URL) -> BorrowUsageSnapshot? {
        guard case .contents(let data) = BoundedFileRead.read(file, limit: readLimit) else { return nil }
        return BorrowUsageSnapshot.decode(data)
    }

    /// 직전 문서에서 리셋을 넘은 그룹들. 그룹은 직전 문서에 처음 나온 순서다.
    static func due(previous: BorrowUsageSnapshot, now: Int64) -> [Due] {
        var order: [String] = []
        var members: [String: [String]] = [:]
        var chosen: [String: BorrowUsageWindow] = [:]
        for row in previous.rows {
            guard let id = row.id else { continue }
            let group = BorrowPolicy.groupKey(orgHash: row.orgHash, id: id)
            if members[group] == nil { order.append(group) }
            members[group, default: []].append(id)
            guard let window = row.sevenDay, let observed = window.observedAtEpoch,
                  let utilization = window.utilization
            else { continue }
            if let current = chosen[group], let currentObserved = current.observedAtEpoch {
                let later = observed > currentObserved
                    || (observed == currentObserved && utilization > (current.utilization ?? -.infinity))
                if !later { continue }
            }
            chosen[group] = window
        }
        return order.compactMap { group in
            guard let window = chosen[group], let reset = window.resetsAtEpoch, reset <= Double(now),
                  let utilization = window.utilization, let observed = window.observedAtEpoch
            else { return nil }
            return Due(group: group, resetAt: reset, members: members[group] ?? [], utilization: utilization,
                       observedAt: observed)
        }
    }

    /// 쓸 행을 정하고 덧붙인다. 돌려주는 것은 경고 줄이다.
    func record(previous: BorrowUsageSnapshot?, now: Int64) -> [String] {
        guard let previous else { return [] }
        let candidates = Self.due(previous: previous, now: now)
        guard !candidates.isEmpty else { return [] }
        let existing: [(group: String, resetAt: Double)]
        switch BoundedFileRead.read(rowsFile, limit: Self.readLimit) {
        case .contents(let data):
            existing = Self.recorded(data)
        case .unavailable where !FileManager.default.fileExists(atPath: rowsFile.path):
            existing = []
        case .unavailable, .oversize:
            return ["주간 리셋 대조 행 파일을 읽지 못했다(\(rowsFile.path))"]
        }
        let fresh = candidates.filter { due in
            !existing.contains { $0.group == due.group && Self.sameReset($0.resetAt, due.resetAt) }
        }
        guard !fresh.isEmpty else { return [] }
        let lines = observeLog.read()
        var bytes = Data()
        for due in fresh {
            bytes.append(contentsOf: CanonJSON.encode(.object(Self.row(due, now: now, observe: lines)), .compact))
            bytes.append(0x0A)
        }
        do {
            try StoreIO.ensureDirectory(at: rowsFile.deletingLastPathComponent())
        } catch {
            return ["주간 리셋 대조 행 디렉터리를 만들지 못했다(\(rowsFile.deletingLastPathComponent().path))"]
        }
        if let code = JSONLineAppend.append(bytes, to: rowsFile) {
            return ["주간 리셋 대조 행 덧붙이기 실패 errno=\(code)(\(rowsFile.path))"]
        }
        return []
    }

    /// 행 한 줄. 키 순서는 이 함수가 고정한다.
    static func row(_ due: Due, now: Int64, observe: [RouteObserveLine]) -> JSONObject {
        var object = JSONObject()
        object.set("schema", .mint(schema))
        object.set("group", .mint(due.group))
        object.set("reset_at", UsageDocument.number(due.resetAt) ?? .null)
        object.set("detected_at", .mint(now))
        object.set("members", .array(due.members.map { .mint($0) }))
        object.set("leftover_bp", .mint(10_000 - Int64((due.utilization * 10_000).rounded())))
        object.set("leftover_observed_at", UsageDocument.number(due.observedAt) ?? .null)
        let w7 = RouteObserveLog.lastW7(observe, group: due.group, resetAt: due.resetAt)
        object.set("w7_bp", w7.map { .mint($0.w7Bp) } ?? .null)
        object.set("w7_at", w7.map { .mint($0.at) } ?? .null)
        object.set("w7_kind", w7?.kind.map { .mint($0) } ?? .null)
        return object
    }

    /// 두 리셋 시각이 같은 주간 리셋인가. 리셋 시각은 발행마다 추적기에서 다시 읽혀 같은 리셋도 1초 미만으로
    /// 흔들리고, 다른 리셋은 한 주 떨어져 있으므로 두 발행 확인과 같은 허용 오차로 가른다. 이미 행이 있으면 그 행의
    /// `reset_at` 이 그 리셋의 키로 남는다.
    static func sameReset(_ a: Double, _ b: Double) -> Bool {
        abs(a - b) <= BorrowPolicyConfig.resetToleranceSeconds
    }

    /// 행 파일에 이미 있는 `(group, reset_at)`. 깨진 줄은 건너뛴다.
    static func recorded(_ data: Data) -> [(group: String, resetAt: Double)] {
        WeeklyResetRow.parse(data).map { ($0.group, $0.resetAt) }
    }
}

/// 행 파일에서 읽은 한 행. 대조 명령과 기록자가 같은 판독을 쓴다.
struct WeeklyResetRow: Equatable, Sendable {
    let group: String
    let resetAt: Double
    let detectedAt: Int64?
    let members: [String]
    let leftoverBp: Int64?
    let leftoverObservedAt: Double?
    let w7Bp: Int64?
    let w7At: Int64?
    let w7Kind: String?

    /// 스키마가 다르거나 `group`·`reset_at` 이 없는 줄은 건너뛴다.
    static func parse(_ data: Data) -> [WeeklyResetRow] {
        data.split(separator: 0x0A, omittingEmptySubsequences: true).compactMap { line in
            guard case .object(let object)? = try? CanonJSON.parse(Data(line)),
                  case .present(.string(let schema)) = object.get("schema"),
                  schema.value == WeeklyResetRecorder.schema,
                  case .present(.string(let group)) = object.get("group"),
                  let resetAt = number(object.get("reset_at"))
            else { return nil }
            var members: [String] = []
            if case .present(.array(let items)) = object.get("members") {
                members = items.compactMap { item in
                    guard case .string(let value) = item else { return nil }
                    return value.value
                }
            }
            var kind: String?
            if case .present(.string(let value)) = object.get("w7_kind") { kind = value.value }
            return WeeklyResetRow(group: group.value, resetAt: resetAt,
                                  detectedAt: integer(object.get("detected_at")), members: members,
                                  leftoverBp: integer(object.get("leftover_bp")),
                                  leftoverObservedAt: number(object.get("leftover_observed_at")),
                                  w7Bp: integer(object.get("w7_bp")), w7At: integer(object.get("w7_at")),
                                  w7Kind: kind)
        }
    }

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
}
