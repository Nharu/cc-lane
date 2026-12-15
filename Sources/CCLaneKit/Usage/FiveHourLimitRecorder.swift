import Darwin
import Foundation

/// 조직의 5시간 한도 판정.
enum FiveHourLimitState: String, CaseIterable, Sendable {
    /// 5시간 한도가 없다 — 성공한 응답이 5시간 창을 보고하지 않는 채 주간이 올랐다.
    case unlimited
    /// 5시간 한도가 있다 — 성공한 응답의 5시간 창에 리셋 시각이 있었다.
    case limited
    /// 아직 판정할 근거가 없다.
    case unknown
}

/// 조직마다 5시간 한도 여부를 판정하고 기억 파일(`five-hour-limit-state.json`)에 둔다.
///
/// 입력은 계정마다의 마지막 성공 관측(관측 시각, 5시간 창 있음·`null`, 주간 창)이다. 수집이 실패한 계정은 마지막
/// 성공을 원래 관측 시각으로 다시 싣는데, 조직마다 이미 센 마지막 관측 시각을 기억해 그 시각 이하의 관측은
/// 다시 세지 않는다 — 같은 관측이 새 관측이 되지 않는다. 성공한 적이 없는 계정은 관측이 아니다.
///
/// 근거는 이렇다. 5시간 창 객체에 리셋 시각이 있으면 `limited` 다. 리셋 시각이 없는 5시간 객체는 어느 쪽
/// 근거도 아니다. 5시간 창이 `null` 인 성공 관측이 이어지는 구간을 조직마다 기억하고, 그 구간 안에서 같은
/// 주간 회차의 주간 사용률이 200bp 이상 오르면 `unlimited` 다. 구간의 간격은 관측 시각으로 잰다.
///
/// 발행기가 쥔 `usage.json` 잠금 구간 안에서 잠금 안 발행 문서의 계정을 받아 부른다. 조직 판정은 그 조직
/// 계정들의 성공 관측을 관측 시각 순으로 합친 한 줄의 관측열로 하고, 같은 시각의 관측은 문서 순서로 처음 것
/// 하나만 센다. 조직 항목은 지우지 않는다.
///
/// 기억 파일을 읽지 못하면 경고 한 줄을 내고 그 회차의 판정은 모두 모름이다. 그 회차의 관측으로 새 기억을 쓰기
/// 전에 읽지 못한 파일을 같은 디렉터리의 `<이름>.corrupt` 로 옮겨 남긴다 — 사람이 되돌려 이전 판정을 되살릴 수
/// 있게. 옮기지 못하면 새 기억을 쓰지 않는다. 실패는 던지지 않는다.
struct FiveHourLimitRecorder: Sendable {
    /// 조직별 판정 기억. 발행기가 쥔 usage.json 잠금 구간 안에서만 읽고 쓴다.
    let stateFile: URL

    /// 구간을 잇는 관측 간격의 상한(초). 판독기가 `oauth-usage` 출처 창을 살아 있다고 보는 TTL 과 같다.
    static let continuitySeconds: Double = 1_800
    /// 같은 주간 회차로 보는 주간 리셋 시각의 허용 오차(초).
    static let weeklyResetToleranceSeconds: Double = 120
    /// `unlimited` 로 판정하는 구간 안 주간 상승(bp).
    static let riseThresholdBp: Int64 = 200

    /// 손상 파일을 옮겨 둘 자리.
    var corruptFile: URL {
        stateFile.deletingLastPathComponent().appendingPathComponent(stateFile.lastPathComponent + ".corrupt")
    }

    /// 판정 한 회차의 결과.
    struct Outcome: Equatable, Sendable {
        /// 조직 해시별 판정. 기억을 읽거나 쓰지 못한 회차는 비어 있고, 없는 조직은 모름으로 읽는다.
        let states: [String: FiveHourLimitState]
        let warnings: [String]

        func state(of orgHash: String?) -> FiveHourLimitState {
            orgHash.flatMap { states[$0] } ?? .unknown
        }
    }

    /// 판정기의 입력 하나 — 계정 하나의 마지막 성공 관측.
    struct Observation: Equatable, Sendable {
        let orgHash: String
        let observedAt: Double
        /// 성공한 응답의 5시간 창. 응답이 `null` 로 줬으면 `nil` 이다.
        let fiveHour: UsageWindow?
        let sevenDay: UsageWindow?
    }

    /// 문서 계정 가운데 성공 관측이 있고 조직을 아는 것을 관측으로. 순서는 문서 순서다.
    static func observations(_ accounts: [UsageAccount]) -> [Observation] {
        accounts.compactMap { account in
            guard let org = account.orgHash?.value, let succeeded = account.collection.succeededAtEpoch else {
                return nil
            }
            return Observation(orgHash: org, observedAt: Double(succeeded), fiveHour: account.fiveHour,
                               sevenDay: account.sevenDay)
        }
    }

    /// 기억을 읽고, 계정의 성공 관측으로 조직마다 판정을 갱신하고, 바뀐 기억을 쓴다.
    func record(_ accounts: [UsageAccount], now: Int64) -> Outcome {
        record(observations: Self.observations(accounts), now: now)
    }

    func record(observations: [Observation], now: Int64) -> Outcome {
        var warnings: [String] = []
        let store = FiveHourLimitStateStore(file: stateFile)
        var memory: [FiveHourLimitState.Entry] = []
        var readBytes: Data?
        var absent = false
        var readable = true
        switch store.read() {
        case .absent:
            absent = true
        case .present(let state, let bytes):
            memory = state.orgs
            readBytes = bytes
        case .unreadable(let reason):
            readable = false
            warnings.append("5시간 한도 판정 기억 파일을 읽지 못했다(\(stateFile.path), \(reason)) — "
                            + "이번 회차의 자동 판정은 모두 unknown 이다")
        }
        var orgs: [String] = []
        var byOrg: [String: [Observation]] = [:]
        for observation in observations {
            if byOrg[observation.orgHash] == nil { orgs.append(observation.orgHash) }
            byOrg[observation.orgHash, default: []].append(observation)
        }
        for org in orgs {
            let found = memory.firstIndex(where: { $0.orgHash == org })
            let counted = found.flatMap { memory[$0].lastObservedAt }
            // 안정 정렬이라 같은 시각의 관측은 문서 순서를 지키고, 그 가운데 처음 것만 센다.
            var fresh: [Observation] = []
            for observation in (byOrg[org] ?? []).sorted(by: { $0.observedAt < $1.observedAt }) {
                if let counted, observation.observedAt <= counted { continue }
                if let last = fresh.last, last.observedAt == observation.observedAt { continue }
                fresh.append(observation)
            }
            guard !fresh.isEmpty else { continue }
            let index: Int
            if let found {
                index = found
            } else {
                memory.append(FiveHourLimitState.Entry(orgHash: org, state: .unknown, decidedAt: nil, run: nil))
                index = memory.count - 1
            }
            for observation in fresh {
                memory[index] = Self.observe(memory[index], observation, now: now)
            }
        }
        let state = FiveHourLimitStateDocument(orgs: memory)
        var written = true
        if state.bytes != readBytes, !(absent && memory.isEmpty) {
            if !readable, !preserveUnreadable() {
                warnings.append("5시간 한도 판정 기억 파일을 \(corruptFile.path) 로 옮기지 못해 새 기억을 쓰지 않았다")
                written = false
            } else {
                do throws(StoreError) {
                    try store.write(state)
                } catch {
                    warnings.append("5시간 한도 판정 기억 파일을 쓰지 못했다(\(stateFile.path)) — "
                                    + "이번 회차의 자동 판정은 모두 unknown 이다")
                    written = false
                }
            }
        }
        guard readable, written else { return Outcome(states: [:], warnings: warnings) }
        var states: [String: FiveHourLimitState] = [:]
        for entry in memory { states[entry.orgHash] = entry.state }
        return Outcome(states: states, warnings: warnings)
    }

    /// 읽지 못한 기억 파일을 손상 자리로 옮긴다. 이미 있던 손상 파일은 바뀐다.
    private func preserveUnreadable() -> Bool {
        Darwin.rename(stateFile.path, corruptFile.path) == 0
    }

    /// 아직 세지 않은 성공 관측 하나로 조직 항목을 갱신한다. 그 관측 시각을 센 시각으로 남긴다.
    static func observe(_ entry: FiveHourLimitState.Entry, _ observation: Observation,
                        now: Int64) -> FiveHourLimitState.Entry {
        var next = entry
        next.lastObservedAt = observation.observedAt
        if let fiveHour = observation.fiveHour {
            // 리셋 시각이 없는 5시간 객체는 어느 쪽 근거도 아니다 — 판정과 구간을 그대로 둔다.
            guard fiveHour.resetsAtEpoch != nil else { return next }
            next.state = .limited
            next.run = nil
        } else if let sevenDay = observation.sevenDay, let weeklyReset = sevenDay.resetsAtEpoch {
            advance(&next, observedAt: observation.observedAt, weekly: sevenDay.utilization,
                    weeklyReset: weeklyReset)
        } else {
            // 주간 회차를 모르면 구간을 이을 수 없다.
            next.run = nil
        }
        if next.state != entry.state { next.decidedAt = now }
        return next
    }

    /// 5시간 창이 `null` 인 성공 관측 하나로 구간을 잇거나 새로 연다.
    private static func advance(_ entry: inout FiveHourLimitState.Entry, observedAt: Double, weekly: Double,
                                weeklyReset: Double) {
        let fresh = FiveHourLimitState.Run(startWeeklyUtilization: weekly, weeklyResetAt: weeklyReset,
                                           startedAt: observedAt, lastZeroObservedAt: observedAt)
        guard var run = entry.run,
              observedAt - run.lastZeroObservedAt <= continuitySeconds,
              abs(weeklyReset - run.weeklyResetAt) <= weeklyResetToleranceSeconds,
              basisPoints(weekly) >= basisPoints(run.startWeeklyUtilization)
        else {
            entry.run = fresh
            return
        }
        run.lastZeroObservedAt = observedAt
        entry.run = run
        if basisPoints(weekly) - basisPoints(run.startWeeklyUtilization) >= riseThresholdBp {
            entry.state = .unlimited
        }
    }

    /// 사용률을 bp(사용률 × 10000 을 반올림한 정수)로.
    static func basisPoints(_ utilization: Double) -> Int64 {
        Int64((utilization * 10_000).rounded())
    }
}

extension FiveHourLimitState {
    /// 조직 하나의 판정과 진행 중인 구간.
    struct Entry: Equatable, Sendable {
        let orgHash: String
        var state: FiveHourLimitState
        /// 판정이 마지막으로 바뀐 발행 시각. 기록용이고 판정에 쓰지 않는다.
        var decidedAt: Int64?
        var run: Run?
        /// 이미 센 마지막 성공 관측의 시각. 이 시각 이하의 관측은 다시 세지 않는다.
        var lastObservedAt: Double? = nil
    }

    /// 5시간 창이 `null` 인 성공 관측이 이어지는 구간.
    struct Run: Equatable, Sendable {
        /// 구간을 연 관측의 주간 사용률.
        let startWeeklyUtilization: Double
        /// 구간을 연 관측의 주간 리셋 시각.
        let weeklyResetAt: Double
        /// 구간을 연 관측 시각.
        let startedAt: Double
        /// 구간의 마지막 관측 시각.
        var lastZeroObservedAt: Double
    }
}

/// 조직별 5시간 한도 판정 기억(`five-hour-limit-state.json`), 스키마 `cc-lane-five-hour-limit-state v1`.
///
/// 항목은 조직마다 하나이고 순서는 처음 관측된 순서다. 숫자는 `UsageDocument.number` 로 적어 되읽은 값이 비트까지
/// 같다. `last_observed_at` 이 없는 항목은 센 관측이 없는 것으로 읽는다.
struct FiveHourLimitStateDocument: Equatable, Sendable {
    static let schema = "cc-lane-five-hour-limit-state v1"

    var orgs: [FiveHourLimitState.Entry]

    init(orgs: [FiveHourLimitState.Entry]) {
        self.orgs = orgs
    }

    var value: JSONValue {
        var root = JSONObject()
        root.set("schema", .mint(Self.schema))
        root.set("orgs", .array(orgs.map { entry in
            var object = JSONObject()
            object.set("org_hash", .mint(entry.orgHash))
            object.set("state", .mint(entry.state.rawValue))
            object.set("decided_at", entry.decidedAt.map { .mint($0) } ?? .null)
            object.set("run", entry.run.map { run in
                var span = JSONObject()
                span.set("start_seven_day_utilization", UsageDocument.number(run.startWeeklyUtilization) ?? .null)
                span.set("seven_day_resets_at", UsageDocument.number(run.weeklyResetAt) ?? .null)
                span.set("started_at", UsageDocument.number(run.startedAt) ?? .null)
                span.set("last_zero_observed_at", UsageDocument.number(run.lastZeroObservedAt) ?? .null)
                return .object(span)
            } ?? .null)
            object.set("last_observed_at", entry.lastObservedAt.flatMap(UsageDocument.number) ?? .null)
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
              case .present(.array(let items)) = root.get("orgs")
        else { return nil }
        var decoded: [FiveHourLimitState.Entry] = []
        for item in items {
            guard case .object(let object) = item,
                  case .present(.string(let org)) = object.get("org_hash"),
                  case .present(.string(let stateText)) = object.get("state"),
                  let state = FiveHourLimitState(rawValue: stateText.value)
            else { return nil }
            let decidedAt: Int64?
            switch object.get("decided_at") {
            case .present(.null):
                decidedAt = nil
            case .present(.number(let number)):
                guard let integer = number.int64Value else { return nil }
                decidedAt = integer
            default:
                return nil
            }
            let run: FiveHourLimitState.Run?
            switch object.get("run") {
            case .present(.null):
                run = nil
            case .present(.object(let span)):
                guard let start = Self.number(span.get("start_seven_day_utilization")),
                      let reset = Self.number(span.get("seven_day_resets_at")),
                      let started = Self.number(span.get("started_at")),
                      let last = Self.number(span.get("last_zero_observed_at"))
                else { return nil }
                run = FiveHourLimitState.Run(startWeeklyUtilization: start, weeklyResetAt: reset, startedAt: started,
                                             lastZeroObservedAt: last)
            default:
                return nil
            }
            let lastObservedAt: Double?
            switch object.get("last_observed_at") {
            case .absent, .present(.null):
                lastObservedAt = nil
            case .present(.number):
                guard let value = Self.number(object.get("last_observed_at")) else { return nil }
                lastObservedAt = value
            default:
                return nil
            }
            decoded.append(FiveHourLimitState.Entry(orgHash: org.value, state: state, decidedAt: decidedAt, run: run,
                                                    lastObservedAt: lastObservedAt))
        }
        orgs = decoded
    }

    private static func number(_ slot: Slot) -> Double? {
        guard case .present(.number(let value)) = slot, let double = value.doubleValue, double.isFinite else {
            return nil
        }
        return double
    }
}

/// 판정 기억 파일 판독의 결과.
enum FiveHourLimitStateRead: Equatable, Sendable {
    /// 파일이 없다.
    case absent
    /// 읽은 기억과 그 원시 바이트. 바이트는 바뀐 것이 없을 때 다시 쓰지 않으려고 함께 든다.
    case present(FiveHourLimitStateDocument, bytes: Data)
    /// 읽지 못했거나 JSON 이 아니거나 형이 맞지 않는다.
    case unreadable(reason: String)
}

/// 판정 기억 파일의 판독과 원자적 기록.
///
/// **자체 잠금을 잡지 않는다.** 판독·갱신·기록이 한 구간이어야 겹친 두 발행이 서로의 판정을 지우지 않으므로,
/// 발행기가 쥔 `usage.json` 잠금 구간 안에서만 부른다.
struct FiveHourLimitStateStore: Sendable {
    let file: URL

    /// 판독 상한(1 MiB). 조직 수십 개의 항목이라 이보다 크면 깨진 파일이다.
    static let readLimit = 1024 * 1024

    func read() -> FiveHourLimitStateRead {
        var info = stat()
        if lstat(file.path, &info) != 0, errno == ENOENT { return .absent }
        let data: Data
        switch BoundedFileRead.read(file, limit: Self.readLimit) {
        case .contents(let contents): data = contents
        case .oversize: return .unreadable(reason: "판독 상한 초과")
        case .unavailable: return .unreadable(reason: "읽기 실패")
        }
        guard let root = try? CanonJSON.parse(data) else { return .unreadable(reason: "JSON 이 아니다") }
        guard let state = FiveHourLimitStateDocument(root) else { return .unreadable(reason: "형이 맞지 않는다") }
        return .present(state, bytes: data)
    }

    func write(_ state: FiveHourLimitStateDocument) throws(StoreError) {
        do {
            try StoreIO.writeAtomic(state.bytes, to: file, permissions: .ownerReadWrite)
        } catch let error as StoreError {
            throw error
        } catch {
            throw .writeFailed(errno: EIO)
        }
    }
}
