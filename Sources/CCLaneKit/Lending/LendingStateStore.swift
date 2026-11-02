import Darwin
import Foundation

/// cc 7일 창의 10분 간격 표본. 사용률은 bp 정수다.
struct LendingSample: Equatable, Sendable {
    let at: Int64
    /// 5시간 창을 몰랐으면 `nil`.
    let u5: Int64?
    let u7: Int64
    /// 7일 창의 리셋 시각(내림한 epoch 초).
    let resetsAt: Int64
    /// 그 발행에 살아 있는 대여 임대가 있었거나, 임대 표를 판정할 수 없어 있었는지 모르는가. 참이면 예측에서
    /// 뺀다.
    let lent: Bool
}

/// 대여 중 cc 5시간 창이 소진된 사건. `untilEpoch` 까지 대여를 닫는다.
struct LendingTrip: Equatable, Sendable {
    let eventEpoch: Int64
    let untilEpoch: Int64
}

/// 살아 있는 대여 임대가 이어진 구간. 임대 표를 판정할 수 없던 발행도 이 구간으로 센다.
struct LendingInterval: Equatable, Sendable {
    var from: Int64
    var to: Int64
}

/// 발행 한 번이 대여 상태에 보태는 관측.
struct LendingObservation: Equatable, Sendable {
    let now: Int64
    let publishIntervalSeconds: Int64
    let fiveHour: LendingWindow?
    let sevenDay: LendingWindow?
    /// 살아 있는 대여 임대 수. 임대 표를 판정할 수 없으면 `nil`.
    let lentLive: Int64?
    /// cc 행이 5시간 한도 없음인가. 참이면 5시간 창 소진으로 트립와이어를 세우지 않는다.
    var fiveHourUnlimited = false
}

/// 발행기의 대여 상태(`lending-state.json`, 스키마 `cc-lane-lending-state v1`).
///
/// 표본·무인 여유 이력·마지막 결정·트립와이어·대여 구간·홈 트리거 수준을 마지막으로 본 시각을 든다. 발행기가
/// `usage.json` 잠금 구간 안에서만 읽고 쓴다.
struct LendingState: Equatable, Sendable {
    var samples: [LendingSample] = []
    /// 무인 여유 조건의 이력 상태. 처음은 닫힘이다.
    var headroomOpen = false
    /// 마지막 결정 객체. 없으면 `null`.
    var lastDecision: JSONValue = .null
    var trip: LendingTrip?
    var lentIntervals: [LendingInterval] = []
    /// cc 행의 어느 창이든 홈 트리거 확인 문턱 이상으로 발행한 마지막 시각.
    var homeTriggerSeenEpoch: Int64?

    static let empty = LendingState()
    static let schema = "cc-lane-lending-state v1"

    /// 표본 간격과 보관 기간, 대여 구간 보관 기간, 리셋 시각을 모르는 트립와이어의 길이(초).
    static let sampleSpacingSeconds: Int64 = 600
    static let sampleRetentionSeconds: Int64 = 8 * 86_400
    static let intervalRetentionSeconds: Int64 = 86_400
    static let tripFallbackSeconds: Int64 = 18_000

    /// 관측 하나를 보탠 상태. 순수 함수다.
    ///
    /// 마지막 표본에서 600초 이상 지났으면 표본을 덧붙이고 8일보다 오래된 표본을 버린다. 살아 있는 대여가
    /// 있거나 임대 표를 판정할 수 없으면 그 표본을 대여 표본으로 남기고, 이어지는 대여 구간을 지금까지 늘리거나
    /// 새로 연다(직전 구간의 끝이 지평 `3 × 발행 간격` 안이면 이어진다). cc 의 어느 창이든 홈 트리거 확인 문턱
    /// 이상이면 그 시각을 남긴다. 기한이 지난 트립와이어를 지우고, 대여가 살아 있다고 판정된 발행에서 5시간
    /// 창이 소진됐으면 다음 5시간 리셋까지의 트립와이어를 세운다. cc 행이 5시간 한도 없음이면 트립와이어를
    /// 세우지 않는다 — 표본의 u5 와 홈 트리거 확인은 그대로 남긴다.
    func advanced(_ observation: LendingObservation) -> LendingState {
        var next = self
        let now = observation.now
        let lent = (observation.lentLive ?? 0) > 0
        let excluded = observation.lentLive.map { $0 > 0 } ?? true
        if let seven = observation.sevenDay, let resets = seven.resetsAtEpoch,
           next.samples.last.map({ now - $0.at >= Self.sampleSpacingSeconds }) ?? true {
            next.samples.append(LendingSample(at: now, u5: observation.fiveHour?.bp, u7: seven.bp,
                                              resetsAt: Int64(resets.rounded(.down)), lent: excluded))
        }
        next.samples.removeAll { now - $0.at > Self.sampleRetentionSeconds }
        if excluded {
            let reach = BorrowPolicyConfig.horizon(interval: observation.publishIntervalSeconds) ?? 0
            if let last = next.lentIntervals.indices.last, now >= next.lentIntervals[last].to,
               now - next.lentIntervals[last].to <= reach {
                next.lentIntervals[last].to = now
            } else {
                next.lentIntervals.append(LendingInterval(from: now, to: now))
            }
        }
        next.lentIntervals.removeAll { now - $0.to > Self.intervalRetentionSeconds }
        let confirm = BorrowPolicyConfig.homeConfirm
        if (observation.fiveHour?.utilization).map({ $0 >= confirm.fiveHour }) == true
            || (observation.sevenDay?.utilization).map({ $0 >= confirm.sevenDay }) == true {
            next.homeTriggerSeenEpoch = now
        }
        if let trip = next.trip, trip.untilEpoch <= now { next.trip = nil }
        if lent, next.trip == nil, !observation.fiveHourUnlimited, let five = observation.fiveHour,
           five.utilization >= BorrowPolicyConfig.saturationThreshold {
            let until = five.resetsAtEpoch.map { Int64($0.rounded(.up)) } ?? now + Self.tripFallbackSeconds
            next.trip = LendingTrip(eventEpoch: now, untilEpoch: until)
        }
        return next
    }

    // MARK: 직렬화

    var value: JSONValue {
        var root = JSONObject()
        root.set("schema", .mint(Self.schema))
        root.set("samples", .array(samples.map { sample in
            var object = JSONObject()
            object.set("at", .mint(sample.at))
            object.set("u5", sample.u5.map { .mint($0) } ?? .null)
            object.set("u7", .mint(sample.u7))
            object.set("resets_at", .mint(sample.resetsAt))
            object.set("lent", .mint(sample.lent))
            return .object(object)
        }))
        root.set("headroom_open", .mint(headroomOpen))
        root.set("last_decision", lastDecision)
        root.set("trip", trip.map { trip in
            var object = JSONObject()
            object.set("event_epoch", .mint(trip.eventEpoch))
            object.set("until_epoch", .mint(trip.untilEpoch))
            return .object(object)
        } ?? .null)
        root.set("lent_intervals", .array(lentIntervals.map { interval in
            var object = JSONObject()
            object.set("from", .mint(interval.from))
            object.set("to", .mint(interval.to))
            return .object(object)
        }))
        root.set("home_trigger_seen_epoch", homeTriggerSeenEpoch.map { .mint($0) } ?? .null)
        return .object(root)
    }

    var bytes: Data {
        var out = CanonJSON.encode(value, .pretty)
        out.append(0x0A)
        return Data(out)
    }

    /// 스키마와 모든 필드의 형이 맞을 때만 만든다. 모르는 키는 무시한다.
    init?(_ value: JSONValue) {
        guard case .object(let root) = value,
              case .present(.string(let schema)) = root.get("schema"), schema.value == Self.schema,
              case .present(.array(let samples)) = root.get("samples"),
              case .present(.bool(let headroomOpen)) = root.get("headroom_open"),
              case .present(let lastDecision) = root.get("last_decision"),
              case .present(let trip) = root.get("trip"),
              case .present(.array(let intervals)) = root.get("lent_intervals"),
              case .present(let seen) = root.get("home_trigger_seen_epoch")
        else { return nil }
        switch lastDecision {
        case .object, .null: self.lastDecision = lastDecision
        default: return nil
        }
        var decodedSamples: [LendingSample] = []
        for item in samples {
            guard case .object(let object) = item,
                  let at = Self.integer(object.get("at")),
                  case .present(let u5Value) = object.get("u5"),
                  let u7 = Self.integer(object.get("u7")),
                  let resetsAt = Self.integer(object.get("resets_at")),
                  case .present(.bool(let lent)) = object.get("lent")
            else { return nil }
            let u5: Int64?
            switch u5Value {
            case .null: u5 = nil
            case .number(let number):
                guard let integer = number.int64Value else { return nil }
                u5 = integer
            default: return nil
            }
            decodedSamples.append(LendingSample(at: at, u5: u5, u7: u7, resetsAt: resetsAt, lent: lent))
        }
        switch trip {
        case .null:
            self.trip = nil
        case .object(let object):
            guard let event = Self.integer(object.get("event_epoch")),
                  let until = Self.integer(object.get("until_epoch"))
            else { return nil }
            self.trip = LendingTrip(eventEpoch: event, untilEpoch: until)
        default:
            return nil
        }
        var decodedIntervals: [LendingInterval] = []
        for item in intervals {
            guard case .object(let object) = item,
                  let from = Self.integer(object.get("from")),
                  let to = Self.integer(object.get("to"))
            else { return nil }
            decodedIntervals.append(LendingInterval(from: from, to: to))
        }
        switch seen {
        case .null:
            self.homeTriggerSeenEpoch = nil
        case .number(let number):
            guard let integer = number.int64Value else { return nil }
            self.homeTriggerSeenEpoch = integer
        default:
            return nil
        }
        self.samples = decodedSamples
        self.headroomOpen = headroomOpen
        self.lentIntervals = decodedIntervals
    }

    init() {}

    private static func integer(_ slot: Slot) -> Int64? {
        guard case .present(.number(let value)) = slot else { return nil }
        return value.int64Value
    }
}

/// 상태 파일 판독의 결과.
enum LendingStateRead: Equatable, Sendable {
    /// 파일이 없다. 처음 발행이거나 등록 직후다.
    case absent
    case present(LendingState)
    /// 읽지 못했거나 JSON 이 아니거나 형이 맞지 않는다.
    case unreadable(reason: String)
}

/// 대여 상태 파일의 판독과 원자적 기록.
///
/// **자체 잠금을 잡지 않는다.** 판독·결정·기록이 한 구간이어야 겹친 두 발행이 서로의 변경을 지우지 않으므로,
/// 발행기가 쥔 `usage.json` 잠금 구간 안에서만 부른다.
struct LendingStateStore: Sendable {
    let file: URL

    /// 판독 상한. 8일치 표본이 백 KiB 남짓이라 이보다 크면 깨진 파일이다.
    static let readLimit = 4 * 1024 * 1024

    func read() -> LendingStateRead {
        var info = stat()
        if lstat(file.path, &info) != 0, errno == ENOENT { return .absent }
        let data: Data
        switch BoundedFileRead.read(file, limit: Self.readLimit) {
        case .contents(let contents): data = contents
        case .oversize: return .unreadable(reason: "판독 상한 초과")
        case .unavailable: return .unreadable(reason: "읽기 실패")
        }
        guard let root = try? CanonJSON.parse(data) else { return .unreadable(reason: "JSON 이 아니다") }
        guard let state = LendingState(root) else { return .unreadable(reason: "형이 맞지 않는다") }
        return .present(state)
    }

    func write(_ state: LendingState) throws(StoreError) {
        do {
            try StoreIO.writeAtomic(state.bytes, to: file, permissions: .ownerReadWrite)
        } catch let error as StoreError {
            throw error
        } catch {
            throw .writeFailed(errno: EIO)
        }
    }
}
