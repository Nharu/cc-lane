import Foundation

/// 대화형 레인 `cc` 의 스왑 정책. 사실 묶음과 봉투를 받아 결정을 돌려주는 순수 함수 둘이다.
///
/// A단계(`evaluate`)는 트리거·봉투·승인표를 보고, 「진행」일 때만 호출자가 B단계 안전 사실을
/// 읽어 `choose` 에 넘긴다. 그래서 유휴 경로에는 임대 표와 센서스 읽기가 없다.
enum InteractiveSwapPolicy {

    // MARK: - A단계

    /// 트리거·봉투·승인표를 본다. 확인 카운터는 호출자의 메모리에 있고 여기서 갱신한다.
    static func evaluate(_ facts: PolicyFacts, envelope: TimingEnvelope,
                         confirmation: inout TriggerConfirmation) -> PolicyDecision {
        let now = facts.now
        let nowEpoch = Int64(now.rounded(.down))

        guard case .valid(let inventory) = facts.inventory else {
            return .hold(.inventoryUnusable, notice: nil, window: nil)
        }

        // 트리거: 레인에 지금 든 계정의 행을 본다.
        let laneRow = laneRow(facts)
        let trigger: (kind: TriggerKind, window: TriggerWindow)
        switch triggerState(laneRow, facts: facts, confirmation: &confirmation) {
        case .hold(let reason, let window):
            return .hold(reason, notice: nil, window: window)
        case .fire(let kind, let window):
            trigger = (kind, window)
        }

        if envelope.submitBackoffBlocks(now: nowEpoch) {
            return .hold(.submitBackoff, notice: nil, window: trigger.window)
        }
        if envelope.cooldownBlocks(trigger.kind, now: nowEpoch) {
            return .hold(.cooldown, notice: nil, window: trigger.window)
        }

        // 사용량만으로 판정하는 승인 행. 풀과 레인 문서를 읽지 못한 회차는 트리거에서 이미 모름으로 보류됐다. 레인이
        // 묶이지 않은 회차는 여기서 후보 없음을 먼저 알린다.
        let boundGroup = laneRow?.orgHash
        let usable = inventory.filter { account in
            usageAdmits(account, facts: facts, envelope: envelope, boundGroup: boundGroup, now: nowEpoch)
        }
        if usable.isEmpty {
            return .hold(.noCandidate, notice: .noCandidate, window: trigger.window)
        }

        guard case .present(let poolSlugs, let laneBindings) = facts.pool else {
            return .hold(.poolUnreadable, notice: nil, window: trigger.window)
        }
        let bound: LaneBound
        switch facts.cc {
        case .unreadable:
            return .hold(.laneUnreadable, notice: nil, window: trigger.window)
        case .unbound:
            return .hold(.laneUnbound, notice: nil, window: trigger.window)
        case .bound(let value):
            bound = value
        }

        // 출발 쪽 승인: 바인딩은 예약·무인 끔 계정의 id 와 글자 그대로 같아야 한다.
        guard inventory.contains(where: { $0.id == bound.slug && $0.isInteractiveOnly }) else {
            return .hold(.laneBoundToUnreserved, notice: .laneBoundToUnreserved(slug: bound.slug),
                         window: trigger.window)
        }
        guard bound.identityMatches else {
            return .hold(.identityMismatch, notice: .identityMismatch(slug: bound.slug), window: trigger.window)
        }
        if trigger.kind == .soft,
           envelope.dwellBlocks(slug: bound.slug, generation: bound.laneGeneration, now: nowEpoch) {
            return .hold(.dwell, notice: nil, window: trigger.window)
        }

        // 배제는 풀의 바인딩 행에서 만든다. `cci` 문서를 읽지 못해도 풀이 `cci` 에 묶었다고 적은 계정은
        // 후보가 되지 않는다.
        let otherBindings = laneBindings.union([facts.cc.boundSlug, facts.cci.boundSlug].compactMap { $0 })
        let admitted = usable.filter { poolSlugs.contains($0.id) && !otherBindings.contains($0.id) }
        if admitted.isEmpty {
            return .hold(.noCandidate, notice: .noCandidate, window: trigger.window)
        }

        let ranked = admitted.compactMap { rank($0, facts: facts) }.sorted(by: precedes)
        if ranked.isEmpty {
            return .hold(.noCandidate, notice: .noCandidate, window: trigger.window)
        }
        return .proceed(candidates: ranked, from: bound, trigger: trigger.kind, window: trigger.window)
    }

    // MARK: - B단계

    /// 안전 사실로 후보를 고른다. 레인 루트가 한가하지 않으면 「세션 열림」이다.
    static func choose(_ decision: PolicyDecision, laneRoot: DirSafety,
                       candidates safety: [String: DirSafety]) -> SwapDecision {
        switch decision {
        case .hold(let reason, let notice, _):
            return .hold(reason, notice: notice)
        case .proceed(let candidates, let from, let trigger, _):
            switch laneRoot {
            case .idle:
                break
            case .live, .leased:
                return .hold(.sessionOpen, notice: .sessionOpen)
            case .undecidable:
                return .hold(.safetyUndecidable, notice: nil)
            }
            for candidate in candidates where safety[candidate.id] == .idle {
                return .swap(SwapPlan(target: candidate.id, targetConfigDir: candidate.configDir,
                                      fromSlug: from.slug, laneGeneration: from.laneGeneration,
                                      trigger: trigger))
            }
            return .hold(.noIdleCandidate, notice: nil)
        }
    }

    // MARK: - 트리거

    /// 레인에 든 계정의 행. 묶였으면 그 slug 의 행이고(없으면 nil), 묶이지 않았으면 레인 루트 디렉터리의 행이다.
    /// 풀이나 레인 문서를 읽지 못하면 어느 계정이 들었는지 몰라 nil 이다 — 레인 루트 행으로 대신하면 파킹된
    /// 계정의 사용률로 발동한다.
    private static func laneRow(_ facts: PolicyFacts) -> AccountUsageFacts? {
        guard case .present = facts.pool else { return nil }
        switch facts.cc {
        case .bound(let bound): return facts.usage.account(id: bound.slug)
        case .unbound: return facts.usage.account(configDir: facts.laneRoot)
        case .unreadable: return nil
        }
    }

    private enum TriggerState {
        case hold(HoldReason, TriggerWindow?)
        case fire(TriggerKind, TriggerWindow)
    }

    /// 정책이 보는 창. 5시간 한도 없는 계정은 주간 창만 본다 — 그 계정의 5시간 창은 발동·승인·순위에 들지 않는다.
    static func judgedKinds(_ row: AccountUsageFacts) -> [UsageWindowKind] {
        row.fiveHourUnlimited ? [.sevenDay] : UsageWindowKind.allCases
    }

    private static func triggerState(_ row: AccountUsageFacts?, facts: PolicyFacts,
                                     confirmation: inout TriggerConfirmation) -> TriggerState {
        guard let row else {
            confirmation.reset()
            return .hold(.usageUnknown, nil)
        }
        var anyUnknown = false
        var peak: (kind: UsageWindowKind, utilization: Double, resetsAt: Double?)?
        for kind in judgedKinds(row) {
            switch UsageRules.usage(row, kind, in: facts.usage, now: facts.now, wakeEpoch: facts.wakeEpoch) {
            case .known(let utilization, let resetsAt):
                if peak == nil || utilization > peak!.utilization {
                    peak = (kind, utilization, resetsAt)
                }
            case .resetElapsed:
                break
            case .unknown:
                anyUnknown = true
            }
        }

        let exhausted = row.exhaustedUntilEpoch.map { $0 > facts.now } ?? false
        if exhausted && UsageRules.fileFailure(facts.usage, now: facts.now, wakeEpoch: facts.wakeEpoch) == nil {
            let kind = peak?.kind ?? .fiveHour
            confirmation.reset()
            return .fire(.hard, TriggerWindow(account: row.id, kind: kind, resetsAt: peak?.resetsAt))
        }

        guard let peak, peak.utilization >= TimingRules.softTrigger else {
            confirmation.reset()
            return .hold(anyUnknown ? .usageUnknown : .belowTrigger, nil)
        }
        let window = TriggerWindow(account: row.id, kind: peak.kind, resetsAt: peak.resetsAt)
        if peak.utilization >= TimingRules.hardTrigger {
            return .fire(.hard, window)
        }
        if case .observed(let observation) = row.window(peak.kind), let observedAt = observation.observedAtEpoch {
            confirmation.record(observedAt: observedAt, wakeEpoch: facts.wakeEpoch)
        }
        guard confirmation.count >= 2 else { return .hold(.awaitingConfirmation, window) }
        return .fire(.soft, window)
    }

    // MARK: - 승인표

    /// 사용량·인벤토리·봉투만으로 판정하는 행.
    private static func usageAdmits(_ account: ReservedAccountFacts, facts: PolicyFacts, envelope: TimingEnvelope,
                                    boundGroup: String?, now: Int64) -> Bool {
        guard account.isInteractiveOnly else { return false }
        // 레인 루트 계정은 후보가 아니다 — 레인에 들었으면 떠날 쪽이고, 파킹됐으면 로그인 상태를 판정할 수 없다.
        guard account.configDir != facts.laneRoot else { return false }
        guard AccountSlug(account.id) != nil else { return false }
        guard !envelope.targetBackedOff(account.id, now: now) else { return false }
        guard let row = facts.usage.account(id: account.id) else { return false }
        guard row.login == LoginToken.ok.rawValue else { return false }
        guard let group = row.orgHash, let boundGroup, group != boundGroup else { return false }
        if let exhausted = row.exhaustedUntilEpoch, exhausted > facts.now { return false }
        for kind in judgedKinds(row) {
            switch UsageRules.usage(row, kind, in: facts.usage, now: facts.now, wakeEpoch: facts.wakeEpoch) {
            case .known(let utilization, _):
                guard utilization < TimingRules.hysteresis else { return false }
            case .resetElapsed:
                continue
            case .unknown:
                return false
            }
        }
        return true
    }

    /// 5시간 한도 없는 계정은 주간 창만으로 피크를 잡고 5시간 리셋은 없음(정렬에서 가장 늦음)이다.
    private static func rank(_ account: ReservedAccountFacts, facts: PolicyFacts) -> RankedCandidate? {
        guard let row = facts.usage.account(id: account.id) else { return nil }
        var peak = 0.0
        var fiveHourResetsAt: Double?
        for kind in judgedKinds(row) {
            switch UsageRules.usage(row, kind, in: facts.usage, now: facts.now, wakeEpoch: facts.wakeEpoch) {
            case .known(let utilization, let resetsAt):
                peak = max(peak, utilization)
                if kind == .fiveHour { fiveHourResetsAt = resetsAt }
            case .resetElapsed:
                continue
            case .unknown:
                return nil
            }
        }
        return RankedCandidate(id: account.id, configDir: account.configDir, peak: peak,
                               fiveHourResetsAt: fiveHourResetsAt)
    }

    /// 순위: 가장 낮은 `max(u5h, u7d)`, 그다음 가장 이른 5시간 리셋, 그다음 id 사전순.
    static func precedes(_ lhs: RankedCandidate, _ rhs: RankedCandidate) -> Bool {
        if lhs.peak != rhs.peak { return lhs.peak < rhs.peak }
        let left = lhs.fiveHourResetsAt ?? .infinity
        let right = rhs.fiveHourResetsAt ?? .infinity
        if left != right { return left < right }
        return lhs.id < rhs.id
    }
}
