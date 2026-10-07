import Foundation

/// 타이밍 규칙의 값. 리뷰를 거친 값 하나씩이며 호출자가 바꿀 수 없다.
enum TimingRules {
    /// 소프트 트리거. 서로 다른 관측 두 번으로 확인한다.
    static let softTrigger: Double = 0.90
    /// 하드 트리거. 한 번으로 선다.
    static let hardTrigger: Double = 0.97
    /// 후보의 두 창은 이 값 미만이어야 한다.
    static let hysteresis: Double = 0.70
    /// 스왑이나 실패 뒤 소프트 트리거가 기다리는 시간(초).
    static let cooldownSeconds: Int64 = 900
    /// 하드 트리거가 쿨다운을 앞지를 수 있는 시점(초).
    static let hardCooldownSeconds: Int64 = 120
    /// 바인딩이 이만큼 유지된 뒤에야 소프트 트리거로 옮긴다(초).
    static let minDwellSeconds: Int64 = 1800
    /// 대상 백오프의 첫 단계와 상한(초).
    static let targetBackoffBaseSeconds: Int64 = 900
    static let targetBackoffCapSeconds: Int64 = 4 * 3600
    /// exit 3 뒤의 지속 대상 백오프(초).
    static let sustainedTargetBackoffSeconds: Int64 = 86400
    /// 제출 백오프의 첫 단계와 상한(초). 두 배씩 늘어난다.
    static let submitBackoffBaseSeconds: Int64 = 30
    static let submitBackoffCapSeconds: Int64 = 600

    /// 단계 `steps`(1부터)의 지연. 넘침 없이 상한에서 멈춘다.
    static func doubling(base: Int64, cap: Int64, steps: Int) -> Int64 {
        var delay = base
        var remaining = max(steps, 1) - 1
        while remaining > 0 && delay < cap {
            delay = delay > cap / 2 ? cap : delay * 2
            remaining -= 1
        }
        return min(delay, cap)
    }
}

/// 마지막 스케줄러 스왑.
struct SchedulerSwapRecord: Sendable, Equatable, Codable {
    let epoch: Int64
    let from: String
    let to: String
}

/// 지금 바인딩을 처음 본 시각. 최소 체류를 잰다.
struct BindingSeen: Sendable, Equatable, Codable {
    let slug: String
    let generation: Int
    let sinceEpoch: Int64

    enum CodingKeys: String, CodingKey {
        case slug, generation
        case sinceEpoch = "since_epoch"
    }
}

/// 백오프 한 줄.
struct Backoff: Sendable, Equatable, Codable {
    let steps: Int
    let untilEpoch: Int64

    enum CodingKeys: String, CodingKey {
        case steps
        case untilEpoch = "until_epoch"
    }
}

/// 제출 전 선기록. 결과 기록이 지운다.
struct AttemptingRow: Sendable, Equatable, Codable {
    let target: String
    let fromSlug: String
    let laneGeneration: Int
    let atEpoch: Int64

    enum CodingKeys: String, CodingKey {
        case target
        case fromSlug = "from_slug"
        case laneGeneration = "lane_generation"
        case atEpoch = "at_epoch"
    }
}

/// 디스크에 남는 타이밍 봉투. 확인 카운터는 여기 없다 — 저장하지 않는다.
struct TimingEnvelope: Sendable, Equatable, Codable {
    var lastSchedulerSwap: SchedulerSwapRecord?
    /// 쿨다운의 기준 시각. 스왑과 실패가 모두 이 값을 옮긴다.
    var cooldownFromEpoch: Int64?
    var bindingSeen: BindingSeen?
    var targetBackoff: [String: Backoff]
    var submitBackoff: Backoff?
    var attempting: AttemptingRow?
    /// 「한 창에 한 번」 알림 원장. 열쇠 → 기준 epoch.
    var noticeLedger: [String: Int64]

    enum CodingKeys: String, CodingKey {
        case lastSchedulerSwap = "last_scheduler_swap"
        case cooldownFromEpoch = "cooldown_from_epoch"
        case bindingSeen = "binding_seen"
        case targetBackoff = "target_backoff"
        case submitBackoff = "submit_backoff"
        case attempting
        case noticeLedger = "notice_ledger"
    }

    init(lastSchedulerSwap: SchedulerSwapRecord? = nil, cooldownFromEpoch: Int64? = nil,
         bindingSeen: BindingSeen? = nil, targetBackoff: [String: Backoff] = [:],
         submitBackoff: Backoff? = nil, attempting: AttemptingRow? = nil,
         noticeLedger: [String: Int64] = [:]) {
        self.lastSchedulerSwap = lastSchedulerSwap
        self.cooldownFromEpoch = cooldownFromEpoch
        self.bindingSeen = bindingSeen
        self.targetBackoff = targetBackoff
        self.submitBackoff = submitBackoff
        self.attempting = attempting
        self.noticeLedger = noticeLedger
    }

    static let empty = TimingEnvelope()

    /// 손상되거나 스키마가 맞지 않은 봉투를 대신하는 값. 쿨다운과 체류를 지금부터 다시 시작하고,
    /// 모든 인벤토리 id 에 백오프 한 단계를 주며, 알림 원장을 비운다.
    ///
    /// 체류는 `bindingSeen` 을 비워 다시 시작한다 — 다음 바인딩 관측이 그 시각을 체류의 시작으로
    /// 적는다.
    static func afterCorruption(now: Int64, inventoryIDs: [String]) -> TimingEnvelope {
        var envelope = TimingEnvelope(cooldownFromEpoch: now)
        for id in inventoryIDs { envelope.bumpTargetBackoff(id, now: now) }
        return envelope
    }

    /// 지금보다 늦은 epoch 를 지금으로 읽는다. 벽시계가 뒤로 간 뒤 봉투가 미래를 가리키면
    /// 쿨다운과 백오프가 그만큼 늘어나기 때문이다.
    func normalized(now: Int64) -> TimingEnvelope {
        func clamp(_ value: Int64) -> Int64 { min(value, now) }
        var out = self
        if let swap = lastSchedulerSwap {
            out.lastSchedulerSwap = SchedulerSwapRecord(epoch: clamp(swap.epoch), from: swap.from, to: swap.to)
        }
        out.cooldownFromEpoch = cooldownFromEpoch.map(clamp)
        if let seen = bindingSeen {
            out.bindingSeen = BindingSeen(slug: seen.slug, generation: seen.generation, sinceEpoch: clamp(seen.sinceEpoch))
        }
        if let attempting {
            out.attempting = AttemptingRow(target: attempting.target, fromSlug: attempting.fromSlug,
                                           laneGeneration: attempting.laneGeneration, atEpoch: clamp(attempting.atEpoch))
        }
        out.noticeLedger = noticeLedger.mapValues(clamp)
        return out
    }

    // MARK: - 갱신

    /// 지금 바인딩을 본다. 바뀌었으면 체류를 지금부터 잰다.
    mutating func observeBinding(slug: String, generation: Int, now: Int64) {
        if let seen = bindingSeen, seen.slug == slug, seen.generation == generation { return }
        bindingSeen = BindingSeen(slug: slug, generation: generation, sinceEpoch: now)
    }

    /// 스왑을 기록한다. 쿨다운을 옮기고 대상 백오프를 지운다.
    mutating func recordSwap(from: String, to: String, generation: Int, at epoch: Int64) {
        lastSchedulerSwap = SchedulerSwapRecord(epoch: epoch, from: from, to: to)
        cooldownFromEpoch = epoch
        bindingSeen = BindingSeen(slug: to, generation: generation, sinceEpoch: epoch)
        targetBackoff[to] = nil
        submitBackoff = nil
    }

    mutating func startCooldown(at epoch: Int64) {
        cooldownFromEpoch = max(cooldownFromEpoch ?? epoch, epoch)
    }

    mutating func bumpTargetBackoff(_ id: String, now: Int64) {
        let steps = (targetBackoff[id]?.steps ?? 0) + 1
        let delay = TimingRules.doubling(base: TimingRules.targetBackoffBaseSeconds,
                                         cap: TimingRules.targetBackoffCapSeconds, steps: steps)
        targetBackoff[id] = Backoff(steps: steps, untilEpoch: now + delay)
    }

    mutating func sustainTargetBackoff(_ id: String, now: Int64) {
        let steps = (targetBackoff[id]?.steps ?? 0) + 1
        targetBackoff[id] = Backoff(steps: steps, untilEpoch: now + TimingRules.sustainedTargetBackoffSeconds)
    }

    mutating func bumpSubmitBackoff(now: Int64) {
        let steps = (submitBackoff?.steps ?? 0) + 1
        let delay = TimingRules.doubling(base: TimingRules.submitBackoffBaseSeconds,
                                         cap: TimingRules.submitBackoffCapSeconds, steps: steps)
        submitBackoff = Backoff(steps: steps, untilEpoch: now + delay)
    }

    mutating func clearSubmitBackoff() { submitBackoff = nil }

    // MARK: - 판정

    /// 쿨다운이 막는가. 하드 트리거는 더 짧은 쿨다운만 기다린다.
    func cooldownBlocks(_ trigger: TriggerKind, now: Int64) -> Bool {
        guard let from = cooldownFromEpoch else { return false }
        let wait = trigger == .hard ? TimingRules.hardCooldownSeconds : TimingRules.cooldownSeconds
        return now - from < wait
    }

    /// 최소 체류가 막는가. 지금 바인딩을 처음 본 시각에서 잰다.
    func dwellBlocks(slug: String, generation: Int, now: Int64) -> Bool {
        guard let seen = bindingSeen, seen.slug == slug, seen.generation == generation else { return true }
        return now - seen.sinceEpoch < TimingRules.minDwellSeconds
    }

    func submitBackoffBlocks(now: Int64) -> Bool {
        guard let backoff = submitBackoff else { return false }
        return now < backoff.untilEpoch
    }

    func targetBackedOff(_ id: String, now: Int64) -> Bool {
        guard let backoff = targetBackoff[id] else { return false }
        return now < backoff.untilEpoch
    }
}

/// 소프트 트리거 확인. **저장하지 않는다** — 메모리에만 있고 깨어나면 비운다.
///
/// 두 확인은 서로 다른 `observed_at_epoch` 에서 와야 하고 둘 다 마지막 깨어남보다 늦어야 한다.
/// 발행자는 바뀌지 않은 트래커 관측을 다시 발행하므로, 문서가 바뀌었다는 것만으로는 확인이 아니다.
struct TriggerConfirmation: Sendable, Equatable {
    private(set) var observedEpochs: Set<Double> = []

    init() {}

    var count: Int { observedEpochs.count }

    mutating func reset() { observedEpochs.removeAll() }

    /// 트리거 창의 관측 하나를 센다. 깨어남 이전의 관측은 세지 않는다.
    mutating func record(observedAt: Double, wakeEpoch: Double) {
        guard observedAt > wakeEpoch else { return }
        observedEpochs.insert(observedAt)
    }
}
