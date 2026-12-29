import Foundation

/// 대여 결정의 상수. bp 는 1만분율 정수다.
enum LendingPolicyConfig {
    static let fullBp: Int64 = 10_000
    /// 예측 r 의 바닥(bp/h).
    static let floorRateBpPerHour = 50.0
    static let weekHours = 168.0
    /// 이보다 리셋이 멀면 자동 정책은 열지 않는다(시간).
    static let horizonHours = 36.0
    /// 강제 열기가 P 를 면제하는 리셋까지의 한계(시간).
    static let forcedWaiverHours = 15.0
    /// 표본이 이만큼 쌓여야 자동 정책이 연다(초).
    static let historySeconds: Int64 = 43_200
    static let shortWindowSeconds: Int64 = 43_200
    static let longWindowSeconds: Int64 = 86_400
    /// 창 항의 표본 칸 너비(초).
    static let bucketSeconds: Int64 = 600
    static let marginFloorBp: Int64 = 1500
    static let lendableFloorBp: Int64 = 500
    /// 5시간 창 상한. 사람 사용과 진행 중 대여를 함께 센다.
    static let fiveHourCapBp: Int64 = 5000
    /// 무인 여유 이력: 닫힘이면 이 값 미만에서 열고, 열림이면 `headroomCloseAtBp` 이상에서 닫는다.
    static let headroomOpenBelowBp: Int64 = 3000
    static let headroomCloseAtBp: Int64 = 5000
    /// 창 관측 나이 상한(초) — 판독기가 `oauth-usage` 출처에 주는 TTL. 계정별 수집 간격이 600~1200초라 그보다
    /// 짧은 한도는 수집 주기마다 창을 낡음으로 깜박이게 한다.
    static let staleSeconds = Double(BorrowPolicyConfig.windowAgeSeconds)
}

/// 결정이 보는 cc 창 하나.
struct LendingWindow: Equatable, Sendable {
    let utilization: Double
    let resetsAtEpoch: Double?
    let observedAtEpoch: Double

    var bp: Int64 { LendingPolicy.basisPoints(utilization) }
}

extension LendingWindow {
    init(_ window: UsageWindow) {
        self.init(utilization: window.utilization, resetsAtEpoch: window.resetsAtEpoch,
                  observedAtEpoch: window.observedAtEpoch)
    }
}

/// 결정이 닫힌 이유. 열림 조건 표의 순서다.
enum LendingReason: String, Sendable, CaseIterable {
    case overrideClose = "override-close"
    case overrideUnreadable = "override-unreadable"
    /// 덮어쓰기가 `auto` 인데 자동 대여 스위치와 현재 판 동의가 함께 있지 않다.
    case autoLendingOff = "auto-lending-off"
    case tripWire = "trip-wire"
    case netDisarmed = "net-disarmed"
    case noDonor = "no-donor"
    case windowUnknown = "window-unknown"
    case windowStale = "window-stale"
    case orgMismatch = "org-mismatch"
    case horizon
    case historyShort = "history-short"
    case headroom
    case nothingToLend = "nothing-to-lend"
    case fiveHourCap = "five-hour-cap"
}

/// `LendingPolicy.decide` 의 입력. 판독은 호출자가 끝내 두고, 여기에는 값만 있다.
struct LendingInput: Equatable, Sendable {
    let now: Int64
    let fiveHour: LendingWindow?
    let sevenDay: LendingWindow?
    /// 레인에 cc 계정 자신의 자격이 들었는가. 차용 중이거나 다른 계정이 묶였거나 위치를 정하지 못하면 거짓이다.
    let ccHoldsOwn: Bool
    /// 효력 있는 덮어쓰기(``LendingOverride/effective(now:)`` 를 거친 값).
    let override: LendingOverride
    /// 자동 대여 효력 — 자동 대여 스위치와 현재 판 동의가 함께 있는가. 덮어쓰기가 `auto` 일 때만 본다.
    let autoLendingEffective: Bool
    /// 이번 발행의 관측을 이미 보탠 상태.
    let state: LendingState
    let lentLive: Int64
    let netArmed: Bool
    let donorReady: Bool
    /// 무인 여유 H_u(bp).
    let unattendedHeadroomBp: Int64
    /// cc 행이 5시간 한도 없음인가. 참이면 열림 조건에서 5시간 창 요구·5시간 신선도·5시간 상한을 뺀다.
    var fiveHourUnlimited = false
}

/// cc 행의 `lending` 객체.
struct LendingDecision: Equatable, Sendable {
    enum State: String, Sendable {
        case open
        case closed
    }

    let state: State
    let reason: LendingReason?
    let mode: String
    let untilEpoch: Int64?
    let pWaived: Bool
    let evaluatedAtEpoch: Int64
    let resetsAtEpoch: Int64?
    let keepBp: Int64
    let ceilingBp: Int64
    let lendableBp: Int64
    let rateBpPerHour: Int64
    let rateSource: String?
    let pBp: Int64
    let mBp: Int64
    let netArmed: Bool
    let donorReady: Bool
    let lentLive: Int64
    let tripUntilEpoch: Int64?
    /// 이 결정과 함께 상태에 남길 무인 여유 이력. 발행하지 않는다.
    let headroomOpen: Bool

    /// 키 순서를 이 함수가 고정한다.
    var value: JSONValue {
        var object = JSONObject()
        object.set("state", .mint(state.rawValue))
        object.set("reason", reason.map { .mint($0.rawValue) } ?? .null)
        object.set("mode", .mint(mode))
        object.set("until_epoch", untilEpoch.map { .mint($0) } ?? .null)
        object.set("p_waived", .mint(pWaived))
        object.set("evaluated_at_epoch", .mint(evaluatedAtEpoch))
        object.set("resets_at_epoch", resetsAtEpoch.map { .mint($0) } ?? .null)
        object.set("keep_bp", .mint(keepBp))
        object.set("ceiling_bp", .mint(ceilingBp))
        object.set("lendable_bp", .mint(lendableBp))
        object.set("rate_bp_per_h", .mint(rateBpPerHour))
        object.set("rate_source", rateSource.map { .mint($0) } ?? .null)
        object.set("p_bp", .mint(pBp))
        object.set("m_bp", .mint(mBp))
        object.set("net_armed", .mint(netArmed))
        object.set("donor_ready", .mint(donorReady))
        object.set("lent_live", .mint(lentLive))
        object.set("trip_until_epoch", tripUntilEpoch.map { .mint($0) } ?? .null)
        return .object(object)
    }
}

/// 몰아 쓰기 재생의 한 시점. 대여가 열린 시각만 남긴다.
struct LendingReplayPoint: Equatable, Sendable {
    let at: Int64
    let decision: LendingDecision
    /// ceiling 까지 빌려 준 뒤 사람이 몰아 쓰기 속도로 리셋까지 쓴 끝 수준(bp).
    let endLevelBp: Int64
}

/// 대여 결정. 해석된 값 위의 순수 계산이고 I/O 가 없다.
enum LendingPolicy {
    /// 사용률 분율을 bp 정수로. 사람 몫이 커지는 쪽(올림)으로 맞추되, 곱셈의 부동소수 잡음은 올리지 않는다.
    static func basisPoints(_ utilization: Double) -> Int64 {
        let scaled = utilization * Double(LendingPolicyConfig.fullBp)
        guard scaled.isFinite else { return LendingPolicyConfig.fullBp }
        return Int64((scaled - 1e-6).rounded(.up))
    }

    // MARK: - 결정

    static func decide(_ input: LendingInput) -> LendingDecision {
        let now = input.now
        let forced: Bool
        let untilEpoch: Int64?
        if case .open(let until, _) = input.override {
            (forced, untilEpoch) = (true, until)
        } else {
            (forced, untilEpoch) = (false, nil)
        }
        let unattended = input.unattendedHeadroomBp
        let headroomOpen = input.state.headroomOpen
            ? unattended < LendingPolicyConfig.headroomCloseAtBp
            : unattended < LendingPolicyConfig.headroomOpenBelowBp
        let trip = input.state.trip.flatMap { $0.untilEpoch > now ? $0 : nil }

        let numbers = keepNumbers(input, forced: forced)
        let reason = firstFailing(input, numbers: numbers, forced: forced, headroomOpen: headroomOpen,
                                  tripActive: trip != nil)
        return LendingDecision(
            state: reason == nil ? .open : .closed,
            reason: reason,
            mode: input.override.modeToken,
            untilEpoch: untilEpoch,
            pWaived: numbers?.pWaived ?? false,
            evaluatedAtEpoch: now,
            resetsAtEpoch: numbers?.resetsAtEpoch,
            keepBp: numbers?.keep ?? 0,
            ceilingBp: numbers?.ceiling ?? 0,
            lendableBp: numbers?.lendable ?? 0,
            rateBpPerHour: numbers.map { Int64($0.rate.rounded(.up)) } ?? 0,
            rateSource: numbers?.rateSource,
            pBp: numbers?.p ?? 0,
            mBp: numbers?.m ?? 0,
            netArmed: input.netArmed,
            donorReady: input.donorReady,
            lentLive: input.lentLive,
            tripUntilEpoch: trip?.untilEpoch,
            headroomOpen: headroomOpen)
    }

    /// cc 7일 창으로 계산한 keep 의 구성. 창이나 리셋을 모르면 `nil`.
    struct KeepNumbers: Equatable, Sendable {
        let resetsAtEpoch: Int64
        let hoursToReset: Double
        let u7: Int64
        let rate: Double
        let rateSource: String
        let pWaived: Bool
        let historyShort: Bool
        let p: Int64
        let m: Int64
        var keep: Int64 { p + m }
        var ceiling: Int64 { LendingPolicyConfig.fullBp - keep }
        var lendable: Int64 { ceiling - u7 }
    }

    static func keepNumbers(_ input: LendingInput, forced: Bool) -> KeepNumbers? {
        guard let seven = input.sevenDay, let resets = seven.resetsAtEpoch, resets.isFinite else { return nil }
        let now = input.now
        let seconds = max(0, resets - Double(now))
        let hours = seconds / 3600
        let u7 = seven.bp
        let pWaived = forced && hours <= LendingPolicyConfig.forcedWaiverHours
        let week = currentWeekSamples(input.state, resetsAt: resets)
        let intervals = input.state.lentIntervals
        // 표본 이력은 대여 표본도 대여 구간 안의 표본도 아닌 것으로 센다.
        let valid = week.filter { !isLent($0, intervals: intervals) }

        var terms: [(source: String, value: Double)] = []
        let elapsed = LendingPolicyConfig.weekHours - hours
        if elapsed > 0 { terms.append(("r_week", Double(u7) / elapsed)) }
        if let slope = slope(week, lentIntervals: intervals, now: now,
                             window: LendingPolicyConfig.shortWindowSeconds) {
            terms.append(("r_12h", slope))
        }
        if let slope = slope(week, lentIntervals: intervals, now: now,
                             window: LendingPolicyConfig.longWindowSeconds) {
            terms.append(("r_24h", slope))
        }
        terms.append(("floor", LendingPolicyConfig.floorRateBpPerHour))
        var best = terms[0]
        for term in terms.dropFirst() where term.value > best.value { best = term }

        let p = pWaived ? 0 : Int64((best.value * seconds / 3600).rounded(.up))
        let m = max(LendingPolicyConfig.marginFloorBp, (p + 1) / 2)
        let historyShort = !valid.contains { now - $0.at >= LendingPolicyConfig.historySeconds }
        return KeepNumbers(resetsAtEpoch: Int64(resets.rounded(.down)), hoursToReset: hours, u7: u7,
                           rate: best.value, rateSource: best.source, pWaived: pWaived, historyShort: historyShort,
                           p: p, m: m)
    }

    /// 지금 7일 창과 같은 리셋(120초 안)인 표본. 대여 표본도 들어 있다.
    static func currentWeekSamples(_ state: LendingState, resetsAt: Double) -> [LendingSample] {
        state.samples.filter { abs(Double($0.resetsAt) - resetsAt) <= BorrowPolicyConfig.resetToleranceSeconds }
    }

    /// 대여 표본이거나 대여 구간 안의 표본인가.
    static func isLent(_ sample: LendingSample, intervals: [LendingInterval]) -> Bool {
        sample.lent || intervals.contains { sample.at >= $0.from && sample.at <= $0.to }
    }

    /// 창 안 표본의 u7 기울기(bp/h).
    ///
    /// 연속한 두 표본의 상승을 더하고 그 시간으로 나눈다. 어느 한쪽이 대여 표본이거나 두 표본 사이가 대여
    /// 구간과 겹치는 쌍은 상승과 시간 모두에서 뺀다 — 첫 표본과 끝 표본의 차이로 재면 사이에 낀 대여 구간의
    /// 소모가 대화형 속도에 남는다. 창 안 10분 칸 가운데 대여가 아닌 표본이 있는 칸이 절반보다 적거나, 남는
    /// 쌍이 없으면 `nil`.
    static func slope(_ samples: [LendingSample], lentIntervals: [LendingInterval] = [], now: Int64,
                      window: Int64) -> Double? {
        let inWindow = samples.filter { now - $0.at >= 0 && now - $0.at <= window }.sorted { $0.at < $1.at }
        let count = window / LendingPolicyConfig.bucketSeconds
        let buckets = Set(inWindow.filter { !isLent($0, intervals: lentIntervals) }.map {
            min((now - $0.at) / LendingPolicyConfig.bucketSeconds, count - 1)
        })
        guard Int64(buckets.count) * 2 >= count else { return nil }
        var rise: Int64 = 0
        var span: Int64 = 0
        for (earlier, later) in zip(inWindow, inWindow.dropFirst())
        where later.at > earlier.at && !earlier.lent && !later.lent
            && !lentIntervals.contains(where: { $0.from <= later.at && $0.to >= earlier.at }) {
            rise += later.u7 - earlier.u7
            span += later.at - earlier.at
        }
        guard span > 0 else { return nil }
        // 시간으로 먼저 나누면 정수 bp/h 기울기가 부동소수 잡음으로 한 단계 올림될 수 있다.
        return Double(rise * 3600) / Double(span)
    }

    /// 열림 조건 표를 순서대로 보아 처음 거짓인 조건의 이유. 모두 참이면 `nil`.
    ///
    /// 덮어쓰기가 `close`·`unreadable` 이면 그 사유가 가장 먼저다. `auto`(파일 없음, 기한이 지난 강제 열기,
    /// `lending auto` 로 지운 경우 모두)이면 자동 대여 효력이 있을 때만 다음 조건으로 넘어가고, 기한 안의 강제
    /// 열기는 사람이 명령으로 연 것이라 효력과 무관하게 넘어간다.
    ///
    /// cc 행이 5시간 한도 없음이면 5시간 창이 없어도 창을 아는 것으로 보고, 5시간 창의 신선도와 5시간 상한을
    /// 따지지 않는다. 7일 창의 요구와 신선도는 그대로다.
    private static func firstFailing(_ input: LendingInput, numbers: KeepNumbers?, forced: Bool,
                                     headroomOpen: Bool, tripActive: Bool) -> LendingReason? {
        switch input.override {
        case .close: return .overrideClose
        case .unreadable: return .overrideUnreadable
        case .auto: if !input.autoLendingEffective { return .autoLendingOff }
        case .open: break
        }
        if tripActive { return .tripWire }
        if !input.netArmed { return .netDisarmed }
        if !input.donorReady { return .noDonor }
        let five = input.fiveHourUnlimited ? nil : input.fiveHour
        guard input.fiveHourUnlimited || five != nil, let numbers else { return .windowUnknown }
        let now = Double(input.now)
        let fiveStale = five.map { now - $0.observedAtEpoch > LendingPolicyConfig.staleSeconds } ?? false
        if let seven = input.sevenDay,
           fiveStale || now - seven.observedAtEpoch > LendingPolicyConfig.staleSeconds {
            return .windowStale
        }
        guard input.ccHoldsOwn else { return .orgMismatch }
        if numbers.hoursToReset > LendingPolicyConfig.horizonHours && !forced { return .horizon }
        if numbers.historyShort && !numbers.pWaived { return .historyShort }
        if !headroomOpen && !forced { return .headroom }
        if numbers.lendable < LendingPolicyConfig.lendableFloorBp && !forced { return .nothingToLend }
        if let five, five.bp >= LendingPolicyConfig.fiveHourCapBp { return .fiveHourCap }
        return nil
    }

    // MARK: - 기증 후보와 무인 여유

    /// 체류 근사의 길이 `dwellSeconds + 3 × 발행 간격`(초).
    static func dwellWindowSeconds(publishIntervalSeconds: Int64) -> Int64 {
        BorrowPolicyConfig.dwellSeconds + BorrowPolicyConfig.horizonIntervals * publishIntervalSeconds
    }

    /// 차용이 지금 기증자를 찾을 수 있는가 — 후보 선별의 사용량 부분.
    ///
    /// 무인 허용, 예약 아님, 레인에 든 계정(`occupant`)의 그룹과 홈 조직 그룹 밖, 두 창을 알고 5시간·7일이 후보 하한 미만인 계정
    /// 가운데 `login == ok` 인 것이 하나라도 있으면 참이다. 임대 대기가 지명한 그룹과 센서스는 보지 않는다 —
    /// 차용 자신이 다시 검사한다. 차용의 거절 체류는 읽지 않고, cc 를 홈 트리거 수준으로 마지막으로 발행한
    /// 시각에서 체류 근사 길이가 지나기 전에는 거짓으로 둔다.
    static func donorReady(inventory: [InventoryAccount], snapshot: BorrowUsageSnapshot?, loggedIn: Set<String>,
                           laneConfigDir: String?, occupant: LaneOccupant, homeOrg: String?, now: Int64,
                           homeTriggerSeenEpoch: Int64?, publishIntervalSeconds: Int64) -> Bool {
        if let seen = homeTriggerSeenEpoch,
           now - seen < dwellWindowSeconds(publishIntervalSeconds: publishIntervalSeconds) {
            return false
        }
        guard let snapshot else { return false }
        let groups = BorrowPolicy.excludedGroups(
            snapshot: snapshot, laneRow: snapshot.laneRow(occupant, laneConfigDir: laneConfigDir), homeOrg: homeOrg,
            waits: [], inventory: inventory)
        let screen = BorrowPolicy.screenCandidates(inventory: inventory, snapshot: snapshot, now: now,
                                                   excludedGroups: groups, excludedIDs: [])
        return screen.ranked.contains { loggedIn.contains($0.id) }
    }

    /// 무인 여유 H_u = 무인 허용이고 예약이 아니며 7일 창을 아는 계정들의 (10000 − u7) 합. 파일이 낡았으면 0
    /// 이고, 창의 앎은 관측 나이를 출처 TTL 로 잰다.
    static func unattendedHeadroomBp(inventory: [InventoryAccount], snapshot: BorrowUsageSnapshot?,
                                     now: Int64) -> Int64 {
        guard let snapshot, BorrowPolicy.freshHorizon(snapshot, now: now) != nil else { return 0 }
        var total: Int64 = 0
        for account in inventory where account.unattended == .enabled && !account.interactiveReserved {
            guard let row = snapshot.row(id: account.id),
                  let seven = BorrowPolicy.known(row.sevenDay, now: now)
            else { continue }
            total += max(0, LendingPolicyConfig.fullBp - basisPoints(seven.utilization))
        }
        return total
    }

    // MARK: - 재생

    /// 표본 열을 시각 순으로 결정에 넣는다.
    ///
    /// 평가 시각마다 그 시각까지의 표본을 상태로, 마지막 표본을 cc 7일 창(그 시각에 관측)으로 삼아 `template`
    /// 의 나머지 입력(자동 대여 효력 포함)과 함께 `decide` 를 부른다. 열린 시각마다 ceiling 까지 빌려 준 뒤
    /// 사람이 `burstRateBpPerHour` 로 리셋까지 쓴 끝 수준을 낸다.
    static func replay(series: [LendingSample], evaluateAt times: [Int64], template: LendingInput,
                       burstRateBpPerHour: Double) -> [LendingReplayPoint] {
        let ordered = series.sorted { $0.at < $1.at }
        var points: [LendingReplayPoint] = []
        for now in times.sorted() {
            let samples = ordered.filter { $0.at <= now }
            guard let current = samples.last else { continue }
            var state = template.state
            state.samples = samples
            let sevenDay = LendingWindow(utilization: Double(current.u7) / Double(LendingPolicyConfig.fullBp),
                                         resetsAtEpoch: Double(current.resetsAt), observedAtEpoch: Double(now))
            let fiveHour = template.fiveHour.map {
                LendingWindow(utilization: $0.utilization, resetsAtEpoch: $0.resetsAtEpoch,
                              observedAtEpoch: Double(now))
            }
            let input = LendingInput(now: now, fiveHour: fiveHour, sevenDay: sevenDay,
                                     ccHoldsOwn: template.ccHoldsOwn,
                                     override: template.override.effective(now: now),
                                     autoLendingEffective: template.autoLendingEffective, state: state,
                                     lentLive: template.lentLive, netArmed: template.netArmed,
                                     donorReady: template.donorReady,
                                     unattendedHeadroomBp: template.unattendedHeadroomBp,
                                     fiveHourUnlimited: template.fiveHourUnlimited)
            let decision = decide(input)
            guard decision.state == .open else { continue }
            let seconds = max(0, Double(current.resetsAt) - Double(now))
            let burst = Int64((burstRateBpPerHour * seconds / 3600).rounded(.up))
            points.append(LendingReplayPoint(at: now, decision: decision, endLevelBp: decision.ceilingBp + burst))
        }
        return points
    }
}
