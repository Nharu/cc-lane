import Foundation

/// 주간 리셋 대조 행(`weekly-resets.jsonl`), 스키마 `cc-lane-weekly-reset v1`.
///
/// 발행기가 usage.json 을 바꿔 쓰기 전에 같은 잠금 아래에서 직전 문서를 읽어 두고, 쓰기가 끝난 뒤 이 기록자를
/// 부른다. 기록자는 그룹마다 마지막으로 관측한 주간 리셋 시각(R)·사용률·관측 시각·구성 계정을 기억 파일
/// (`weekly-reset-state.json`)에 두고, 기억된 R 이 이번 발행 시각 이하이고 행 파일에 `(group, R)` 행이 아직
/// 없으면 한 행을 덧붙인다. 그래서 리셋 전후로 그룹 창이 관측되지 않았거나, 발행이 끊긴 사이에 리셋이 지났거나,
/// 계정이 리셋 시각에 다른 조직으로 관측되던 경우에도 리셋 전 마지막 관측으로 행이 한 번 쓰인다. R 이 같은지는
/// 허용 오차로 가른다(`sameReset`). 리셋 직전 잔여는 기억된 관측에서, W7 은 라우터 관측 로그에서 읽는다 —
/// cc-lane 은 W7 을 다시 계산하지 않는다. 관측 로그는 쓸 행이 있을 때만 읽는다.
///
/// 그룹은 라우터와 같은 규칙이다 — 조직 해시가 있으면 `org:<hash>`, 없으면 `acct:<id>`. 그룹의 주간 창은
/// 구성 계정 가운데 관측 시각이 가장 늦은 것(같으면 사용률이 큰 것)이다. 행 파일은 정리하지 않고, 기억은
/// 리셋 시각이 보존 기한보다 오래된 항목을 지운다.
///
/// 새로 관측한 리셋이 기억된 리셋보다 1.5주 넘게 뒤면 그 사이의 리셋 하나가 관측 없이 지나 행을 쓰지 못한 것이다.
/// 그때는 경고 줄과 함께 그 그룹의 사건 한 줄을 놓친 리셋 기록(`weekly-reset-misses.jsonl`, 스키마
/// `cc-lane-weekly-reset-miss v1`)에 덧붙인다 — 발행 로그는 순환으로 지워지지만 이 기록은 정리하지 않는다. 줄은
/// 그룹·구성 계정·바꾸기 전 기억된 리셋 시각(`last_reset_at`)·새로 관측한 리셋 시각(`next_reset_at`)·발행 시각
/// (`detected_at`)이고, 놓친 리셋은 두 리셋 시각 사이에 있다. 같은 그룹이고 두 리셋 시각이 각각 같은 리셋인 줄이
/// 이미 있으면 쓰지 않으므로, 기억 쓰기가 실패해 다음 발행이 같은 놓침을 다시 세어도 줄은 하나다.
///
/// 실패는 던지지 않는다 — 경고 문자열로 돌려주고, 발행의 성공과 usage.json 은 그대로다.
struct WeeklyResetRecorder: Sendable {
    let rowsFile: URL
    let observeLog: RouteObserveLog
    /// 그룹별 리셋 기억. 발행기가 쥔 usage.json 잠금 구간 안에서만 읽고 쓴다.
    let stateFile: URL
    /// 놓친 리셋 기록. 발행기가 쥔 usage.json 잠금 구간 안에서만 읽고 덧붙인다.
    let missesFile: URL

    static let schema = "cc-lane-weekly-reset v1"
    static let missSchema = "cc-lane-weekly-reset-miss v1"
    /// 직전 usage.json 과 행 파일의 판독 상한(16 MiB).
    static let readLimit = 16 * 1024 * 1024
    /// 새로 관측한 리셋 시각이 기억된 것보다 이만큼(1.5주) 넘게 뒤면 그 사이의 리셋 하나가 관측 없이 지난 것이다.
    /// 정상으로 한 주 지난 리셋은 약 1주 뒤이고, 한 번을 건너뛰면 약 2주 뒤다.
    static let missedResetSeconds: Double = 907_200
    /// 기억의 보존 기한(42일). 사용량 이력의 보존 기간과 같다.
    static let retentionSeconds: Double = 42 * 86_400

    /// 그룹 하나의 주간 리셋 관측. 기억의 항목이고, 리셋을 넘으면 행 하나가 된다.
    struct Due: Equatable, Sendable {
        let group: String
        let resetAt: Double
        /// 그룹의 계정 id, 관측한 직전 문서 순서.
        let members: [String]
        let utilization: Double
        let observedAt: Double
    }

    /// 덮어쓰기 전 usage.json. 없거나 읽지 못하거나 스키마가 다르면 `nil` 이고, 그 발행에서는 기억만 본다.
    static func previousDocument(at file: URL) -> BorrowUsageSnapshot? {
        guard case .contents(let data) = BoundedFileRead.read(file, limit: readLimit) else { return nil }
        return BorrowUsageSnapshot.decode(data)
    }

    /// 직전 문서에서 주간 창과 리셋 시각이 관측된 그룹들. 그룹은 직전 문서에 처음 나온 순서다. 고른 창이
    /// 없거나 그 창에 리셋 시각이 없는 그룹은 이번에 관측되지 않은 것이라 싣지 않는다.
    static func observed(previous: BorrowUsageSnapshot) -> [Due] {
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
            guard let window = chosen[group], let reset = window.resetsAtEpoch,
                  let utilization = window.utilization, let observed = window.observedAtEpoch
            else { return nil }
            return Due(group: group, resetAt: reset, members: members[group] ?? [], utilization: utilization,
                       observedAt: observed)
        }
    }

    /// 기억을 읽고, 직전 문서의 관측을 합치고(놓친 리셋은 기록에 남긴다), 쓸 행을 정해 덧붙인 뒤, 오래된 항목을
    /// 지우고 기억을 쓴다. 돌려주는 것은 경고 줄이고, 순서는 기억 판독·놓친 리셋·놓친 리셋 기록·행 파일·기억 쓰기다.
    ///
    /// 후보는 합치기 전과 합친 뒤 기억 양쪽에서 모은다. 합친 뒤만 보면 기억 파일이 없던 첫 발행에서도 직전 문서의
    /// 리셋을 잡고, 합치기 전도 보면 지난 발행이 행을 쓰지 못한 채 직전 문서가 이미 다음 리셋을 보일 때 한 번 더
    /// 잡는다. 같은 리셋은 `sameReset` 과 행 파일 대조로 한 번만 쓴다.
    func record(previous: BorrowUsageSnapshot?, now: Int64) -> [String] {
        var warnings: [String] = []
        let store = WeeklyResetStateStore(file: stateFile)
        var memory: [Due] = []
        var readBytes: Data?
        var absent = false
        switch store.read() {
        case .absent:
            absent = true
        case .present(let state, let bytes):
            memory = state.groups
            readBytes = bytes
        case .unreadable:
            warnings.append("주간 리셋 기억 파일을 읽지 못했다(\(stateFile.path))")
        }
        let moment = Double(now)
        var candidates = memory.filter { $0.resetAt <= moment }
        var misses: [(last: Due, next: Due)] = []
        if let previous {
            for seen in Self.observed(previous: previous) {
                if let index = memory.firstIndex(where: { $0.group == seen.group }) {
                    if seen.resetAt - memory[index].resetAt > Self.missedResetSeconds {
                        misses.append((memory[index], seen))
                    }
                    memory[index] = seen
                } else {
                    memory.append(seen)
                }
            }
        }
        for due in memory where due.resetAt <= moment {
            if !candidates.contains(where: { $0.group == due.group && Self.sameReset($0.resetAt, due.resetAt) }) {
                candidates.append(due)
            }
        }
        if !misses.isEmpty {
            warnings.append("주간 리셋을 관측하지 못하고 지난 그룹 \(misses.count)개 — 대조 행을 쓰지 못했다(\(rowsFile.path))")
            if let warning = appendMisses(misses, now: now) {
                warnings.append(warning)
            }
        }
        if !candidates.isEmpty, let warning = append(candidates, now: now) {
            warnings.append(warning)
        }
        memory.removeAll { $0.resetAt < moment - Self.retentionSeconds }
        let state = WeeklyResetState(groups: memory)
        if state.bytes != readBytes, !(absent && memory.isEmpty) {
            do throws(StoreError) {
                try store.write(state)
            } catch {
                warnings.append("주간 리셋 기억 파일을 쓰지 못했다(\(stateFile.path))")
            }
        }
        return warnings
    }

    /// 행 파일에 아직 없는 후보마다 행을 덧붙인다. 돌려주는 것은 실패의 경고 줄이다.
    private func append(_ candidates: [Due], now: Int64) -> String? {
        let existing: [(group: String, resetAt: Double)]
        switch BoundedFileRead.read(rowsFile, limit: Self.readLimit) {
        case .contents(let data):
            existing = Self.recorded(data)
        case .unavailable where !FileManager.default.fileExists(atPath: rowsFile.path):
            existing = []
        case .unavailable, .oversize:
            return "주간 리셋 대조 행 파일을 읽지 못했다(\(rowsFile.path))"
        }
        let fresh = candidates.filter { due in
            !existing.contains { $0.group == due.group && Self.sameReset($0.resetAt, due.resetAt) }
        }
        guard !fresh.isEmpty else { return nil }
        let lines = observeLog.read()
        var bytes = Data()
        for due in fresh {
            bytes.append(contentsOf: CanonJSON.encode(.object(Self.row(due, now: now, observe: lines)), .compact))
            bytes.append(0x0A)
        }
        do {
            try StoreIO.ensureDirectory(at: rowsFile.deletingLastPathComponent())
        } catch {
            return "주간 리셋 대조 행 디렉터리를 만들지 못했다(\(rowsFile.deletingLastPathComponent().path))"
        }
        if let code = JSONLineAppend.append(bytes, to: rowsFile) {
            return "주간 리셋 대조 행 덧붙이기 실패 errno=\(code)(\(rowsFile.path))"
        }
        return nil
    }

    /// 기록에 아직 없는 놓친 리셋마다 한 줄을 덧붙인다. 돌려주는 것은 실패의 경고 줄이다. 읽지 못하면 쓰지 않는다.
    private func appendMisses(_ misses: [(last: Due, next: Due)], now: Int64) -> String? {
        let existing: [(group: String, lastResetAt: Double, nextResetAt: Double)]
        switch BoundedFileRead.read(missesFile, limit: Self.readLimit) {
        case .contents(let data):
            existing = Self.recordedMisses(data)
        case .unavailable where !FileManager.default.fileExists(atPath: missesFile.path):
            existing = []
        case .unavailable, .oversize:
            return "놓친 리셋 기록 파일을 읽지 못했다(\(missesFile.path))"
        }
        let fresh = misses.filter { miss in
            !existing.contains {
                $0.group == miss.next.group && Self.sameReset($0.lastResetAt, miss.last.resetAt)
                    && Self.sameReset($0.nextResetAt, miss.next.resetAt)
            }
        }
        guard !fresh.isEmpty else { return nil }
        var bytes = Data()
        for miss in fresh {
            var object = JSONObject()
            object.set("schema", .mint(Self.missSchema))
            object.set("group", .mint(miss.next.group))
            object.set("members", .array(miss.next.members.map { .mint($0) }))
            object.set("last_reset_at", UsageDocument.number(miss.last.resetAt) ?? .null)
            object.set("next_reset_at", UsageDocument.number(miss.next.resetAt) ?? .null)
            object.set("detected_at", .mint(now))
            bytes.append(contentsOf: CanonJSON.encode(.object(object), .compact))
            bytes.append(0x0A)
        }
        do {
            try StoreIO.ensureDirectory(at: missesFile.deletingLastPathComponent())
        } catch {
            return "놓친 리셋 기록 디렉터리를 만들지 못했다(\(missesFile.deletingLastPathComponent().path))"
        }
        if let code = JSONLineAppend.append(bytes, to: missesFile) {
            return "놓친 리셋 기록 덧붙이기 실패 errno=\(code)(\(missesFile.path))"
        }
        return nil
    }

    /// 놓친 리셋 기록에 이미 있는 `(group, last_reset_at, next_reset_at)`. 스키마가 다르거나 깨진 줄은 건너뛴다.
    static func recordedMisses(_ data: Data) -> [(group: String, lastResetAt: Double, nextResetAt: Double)] {
        data.split(separator: 0x0A, omittingEmptySubsequences: true).compactMap { line in
            guard case .object(let object)? = try? CanonJSON.parse(Data(line)),
                  case .present(.string(let schema)) = object.get("schema"), schema.value == missSchema,
                  case .present(.string(let group)) = object.get("group"),
                  case .present(.number(let last)) = object.get("last_reset_at"),
                  let lastValue = last.doubleValue, lastValue.isFinite,
                  case .present(.number(let next)) = object.get("next_reset_at"),
                  let nextValue = next.doubleValue, nextValue.isFinite
            else { return nil }
            return (group.value, lastValue, nextValue)
        }
    }

    /// 리셋 직전 잔여(bp). 사용률을 만분율로 반올림해 10000 에서 뺀다.
    static func leftoverBp(_ utilization: Double) -> Int64 {
        10_000 - Int64((utilization * 10_000).rounded())
    }

    /// 행 한 줄. 키 순서는 이 함수가 고정한다.
    static func row(_ due: Due, now: Int64, observe: [RouteObserveLine]) -> JSONObject {
        var object = JSONObject()
        object.set("schema", .mint(schema))
        object.set("group", .mint(due.group))
        object.set("reset_at", UsageDocument.number(due.resetAt) ?? .null)
        object.set("detected_at", .mint(now))
        object.set("members", .array(due.members.map { .mint($0) }))
        object.set("leftover_bp", .mint(leftoverBp(due.utilization)))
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

/// 그룹별 주간 리셋 기억(`weekly-reset-state.json`), 스키마 `cc-lane-weekly-reset-state v1`.
///
/// 항목은 그룹마다 하나이고 순서는 처음 관측된 순서다. 숫자는 `UsageDocument.number` 로 적어 되읽은 값이 비트까지
/// 같으므로, 기억에서 쓴 행의 잔여와 관측 시각은 직전 문서에서 쓴 행과 같은 값이다.
struct WeeklyResetState: Equatable, Sendable {
    static let schema = "cc-lane-weekly-reset-state v1"

    var groups: [WeeklyResetRecorder.Due]

    init(groups: [WeeklyResetRecorder.Due]) {
        self.groups = groups
    }

    var value: JSONValue {
        var root = JSONObject()
        root.set("schema", .mint(Self.schema))
        root.set("groups", .array(groups.map { due in
            var object = JSONObject()
            object.set("group", .mint(due.group))
            object.set("reset_at", UsageDocument.number(due.resetAt) ?? .null)
            object.set("members", .array(due.members.map { .mint($0) }))
            object.set("utilization", UsageDocument.number(due.utilization) ?? .null)
            object.set("observed_at", UsageDocument.number(due.observedAt) ?? .null)
            return .object(object)
        }))
        return .object(root)
    }

    var bytes: Data {
        var out = CanonJSON.encode(value, .pretty)
        out.append(0x0A)
        return Data(out)
    }

    /// 스키마와 모든 항목의 형이 맞을 때만 만든다. 모르는 키는 무시한다.
    init?(_ value: JSONValue) {
        guard case .object(let root) = value,
              case .present(.string(let schema)) = root.get("schema"), schema.value == Self.schema,
              case .present(.array(let items)) = root.get("groups")
        else { return nil }
        var decoded: [WeeklyResetRecorder.Due] = []
        for item in items {
            guard case .object(let object) = item,
                  case .present(.string(let group)) = object.get("group"),
                  let resetAt = Self.number(object.get("reset_at")),
                  case .present(.array(let memberItems)) = object.get("members"),
                  let utilization = Self.number(object.get("utilization")),
                  let observedAt = Self.number(object.get("observed_at"))
            else { return nil }
            var members: [String] = []
            for member in memberItems {
                guard case .string(let id) = member else { return nil }
                members.append(id.value)
            }
            decoded.append(WeeklyResetRecorder.Due(group: group.value, resetAt: resetAt, members: members,
                                                   utilization: utilization, observedAt: observedAt))
        }
        groups = decoded
    }

    private static func number(_ slot: Slot) -> Double? {
        guard case .present(.number(let value)) = slot, let double = value.doubleValue, double.isFinite else {
            return nil
        }
        return double
    }
}

/// 기억 파일 판독의 결과.
enum WeeklyResetStateRead: Equatable, Sendable {
    /// 파일이 없다. 처음 발행이다.
    case absent
    /// 읽은 기억과 그 원시 바이트. 바이트는 바뀐 것이 없을 때 다시 쓰지 않으려고 함께 든다.
    case present(WeeklyResetState, bytes: Data)
    /// 읽지 못했거나 JSON 이 아니거나 형이 맞지 않는다.
    case unreadable(reason: String)
}

/// 기억 파일의 판독과 원자적 기록.
///
/// **자체 잠금을 잡지 않는다.** 판독·합치기·기록이 한 구간이어야 겹친 두 발행이 서로의 기억을 지우지 않으므로,
/// 발행기가 쥔 `usage.json` 잠금 구간 안에서만 부른다.
struct WeeklyResetStateStore: Sendable {
    let file: URL

    /// 판독 상한(1 MiB). 그룹 수십 개의 항목이라 이보다 크면 깨진 파일이다.
    static let readLimit = 1024 * 1024

    func read() -> WeeklyResetStateRead {
        var info = stat()
        if lstat(file.path, &info) != 0, errno == ENOENT { return .absent }
        let data: Data
        switch BoundedFileRead.read(file, limit: Self.readLimit) {
        case .contents(let contents): data = contents
        case .oversize: return .unreadable(reason: "판독 상한 초과")
        case .unavailable: return .unreadable(reason: "읽기 실패")
        }
        guard let root = try? CanonJSON.parse(data) else { return .unreadable(reason: "JSON 이 아니다") }
        guard let state = WeeklyResetState(root) else { return .unreadable(reason: "형이 맞지 않는다") }
        return .present(state, bytes: data)
    }

    func write(_ state: WeeklyResetState) throws(StoreError) {
        do {
            try StoreIO.writeAtomic(state.bytes, to: file, permissions: .ownerReadWrite)
        } catch let error as StoreError {
            throw error
        } catch {
            throw .writeFailed(errno: EIO)
        }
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
