import Foundation

// MARK: - 판독 이음매

/// `usage.json` 의 날것 바이트. 읽지 못하면 `nil`.
protocol BorrowUsageSource: Sendable {
    func read() -> Data?
}

/// 인벤토리 계정. 파일이 없거나 읽지 못했거나 계약에 맞지 않으면 `nil` — 새 차용에 대해 닫힌다.
protocol BorrowInventorySource: Sendable {
    func accounts() -> [InventoryAccount]?
}

/// 정책 설정 파일의 차용 스위치.
protocol BorrowSwitchSource: Sendable {
    func isEnabled() -> Bool
}

extension BorrowSwitch: BorrowSwitchSource {}

/// 볼트 풀. 읽지 못하면 `nil`.
protocol BorrowPoolSource: Sendable {
    func read() -> PoolFile?
}

/// 트래커 plist 의 살아 있는 행.
protocol BorrowTrackerSource: Sendable {
    func rows(now: Int64) -> [TrackerRow]
}

/// 기증자 디렉터리의 생존 판정.
protocol BorrowCensusSource: Sendable {
    func liveness(of configDir: String) -> DirLiveness
}

/// 라우터 임대 표의 읽기 전용 판정.
protocol BorrowLeaseSource: Sendable {
    /// 그 그룹의 어느 구성원도 살아 있는 임대가 겨냥하지 않으면 참. 표를 판정할 수 없으면 거짓이다.
    func admits(group: [BorrowGroupMember]) -> Bool
    /// 살아 있는 대기 예약. 표를 판정할 수 없으면 `nil`.
    func liveWaits() -> [BorrowLiveWait]?
}

/// 기록의 홈 계정 조직 해시. 얻지 못하면 `nil`.
protocol BorrowHomeOrgSource: Sendable {
    func orgHash(homeSlug: String) -> String?
}

/// 제출 전 레인 잠금 탐침.
protocol BorrowLockProbing: Sendable {
    func probe() -> LaneLockProbe
}

/// 변형 제출. 결과까지 기다린다.
protocol BorrowSubmitting: Sendable {
    func submit(_ request: MutationRequest) async -> MutationOutcome
}

/// 레인 잠금의 탐침 자리. 탐침은 매번 새 open file description 으로 보므로, 같은 프로세스가 다른
/// 기술자로 쥔 잠금도 잡혀 있다고 본다.
///
/// `LaneLock` 은 `Sendable` 이 아니다. 이 포장이 부르는 것은 `probe()` 하나뿐이고, 그것은 불변 저장
/// 값(경로)만 읽고 자기 기술자를 새로 연다 — 조정자가 쥔 기술자에 닿지 않으므로 두 액터가 같은 인스턴스를
/// 보아도 공유 가변 상태가 없다.
final class BorrowLaneLockProbe: BorrowLockProbing, @unchecked Sendable {
    private let lock: LaneLock

    init(_ lock: LaneLock) {
        self.lock = lock
    }

    func probe() -> LaneLockProbe { lock.probe() }
}

/// 조정자에 제출하고 결과를 기다린다.
struct BorrowCoordinatorSubmitter: BorrowSubmitting {
    let coordinator: MutationCoordinator

    func submit(_ request: MutationRequest) async -> MutationOutcome {
        await coordinator.submit(request).outcome
    }
}

/// 컨트롤러가 기대는 판독과 쓰기 자리 한 벌.
struct BorrowControllerWiring: Sendable {
    let usage: any BorrowUsageSource
    let inventory: any BorrowInventorySource
    let flag: any BorrowSwitchSource
    let records: any BorrowRecordStoring
    let pool: any BorrowPoolSource
    let tracker: any BorrowTrackerSource
    let census: any BorrowCensusSource
    let leases: any BorrowLeaseSource
    let homeOrg: any BorrowHomeOrgSource
    let lock: any BorrowLockProbing
    let submitter: any BorrowSubmitting
    let audit: any AuditLogWriting
    /// 벽시계(epoch 초).
    let clock: @Sendable () -> Int64
}

// MARK: - 컨트롤러

/// 차용 컨트롤러. 주기마다 잠금 없이 읽고, 차용 기록의 단계와 사용량을 보고 많아야 하나를 제출한다.
///
/// 트리거 이력과 체인 표지, 거절된 기증자는 메모리에만 있고 재시작에 사라진다. 플래그가 꺼지거나 인터록이 닫히면 새
/// 차용과 체인만 멈추고, 단계 복구·반환·발행 확인 뒤의 완료는 계속한다.
package actor BorrowController {
    package enum State: Sendable, Equatable {
        case ready
        /// 배선이 실패했다. 생성 때 감사 행을 한 번 쓰고 틱은 아무것도 하지 않는다.
        case wiringUnavailable(reason: String)
    }

    /// 감사 사건 이름.
    enum Event {
        static let submitted = "borrow_submitted"
        static let blocked = "borrow_blocked"
        static let returnWaitingPublish = "borrow_return_waiting_publish"
        static let wiringUnavailable = "borrow_wiring_unavailable"
    }

    /// 새 차용을 막는 사유. 바뀔 때만 감사한다.
    enum BlockReason: String, Sendable, Equatable {
        case recordCorrupt = "record_corrupt"
        case disabled
        case interlockClosed = "interlock_closed"
        case poolUnreadable = "pool_unreadable"
    }

    /// 강제 반환에서 세운 체인 표지. 그 기록의 nonce 와 트리거 창을 담는다 — 반환이 `none` 에 닿으면 기록이
    /// 트리거 창을 지우므로 표지 말고는 남지 않는다.
    struct ChainMarker: Sendable, Equatable {
        let nonce: String
        let triggerWindow: BorrowTriggerWindow
    }

    package let state: State
    private let wiring: BorrowControllerWiring?
    private let audit: any AuditLogWriting

    private var inFlight = false
    private var history = BorrowTriggerHistory()
    /// 이력이 지켜보는 행. 바뀌면 이력을 지운다.
    private var watchedKey: String?
    private(set) var chainMarker: ChainMarker?
    /// 차용이 성공하지 않은 기증자와 그 시각. 재차용 체류 동안 후보에서 빼 다음 순위가 평가되게 한다.
    private var refusedDonors: [String: Int64] = [:]
    private var lastBlocked: BlockReason?
    /// 대기 감사를 이미 쓴 기록 nonce.
    private var waitingPublishAudited: Set<String> = []
    /// 기록 nonce 마다 얻은 홈 조직 해시. 지금 기록의 것 하나만 둔다.
    private var homeOrgCache: [String: String] = [:]

    init(wiring: BorrowControllerWiring) {
        self.state = .ready
        self.wiring = wiring
        self.audit = wiring.audit
    }

    /// 강등 컨트롤러. 생성 때 감사 행을 한 번 쓴다.
    init(unavailable reason: String, audit: any AuditLogWriting) {
        self.state = .wiringUnavailable(reason: reason)
        self.wiring = nil
        self.audit = audit
        audit.append(event: Event.wiringUnavailable, actor: .scheduler, fields: ["reason": .string(reason)])
    }

    // MARK: 진입점

    /// 벽시계로 한 틱.
    package func tick() async {
        guard let wiring else { return }
        await tick(now: wiring.clock())
    }

    /// 한 틱. 진행 중에 온 틱은 버린다. 한 틱은 많아야 하나를 제출한다.
    package func tick(now: Int64) async {
        guard let wiring, !inFlight else { return }
        inFlight = true
        defer { inFlight = false }
        await run(wiring, now: now)
    }

    /// 잠자기에서 깨어났다. 트리거 이력을 지운다.
    package func noteWake() {
        history.reset()
    }

    // MARK: 한 틱

    private func run(_ wiring: BorrowControllerWiring, now: Int64) async {
        let enabled = wiring.flag.isEnabled()
        let inventory = wiring.inventory.accounts()
        let gateOpen = BorrowInterlock.evaluate(enabled: enabled, inventory: inventory)
        if !gateOpen { chainMarker = nil }
        let read = wiring.records.read()
        let usage = wiring.usage.read().flatMap(BorrowUsageSnapshot.decode)
        let record: BorrowRecord?
        if case .valid(let held) = read { record = held } else { record = nil }
        let laneConfigDir = record?.laneConfigDir
            ?? inventory?.first { $0.id == LaneID.cc.rawValue }?.configDir
        let reading = Reading(now: now, gateOpen: gateOpen, inventory: inventory ?? [], usage: usage,
                              laneConfigDir: laneConfigDir)

        switch BorrowRecovery.reconcileStep(read, now: now) {
        case .refuse:
            // 진행 의도의 거부는 손상 기록 하나뿐이다.
            observeWatched(nil, reading: reading)
            noteBlocked(.recordCorrupt)
        case .idle(let phase):
            if phase == .borrowed(.steady), let record {
                noteBlocked(blockReason(enabled: enabled, gateOpen: gateOpen))
                await steady(record, reading: reading, wiring: wiring)
            } else {
                // 정숙 대기나 기한 전 정착 — 할 일이 없다.
                observeWatched(nil, reading: reading)
            }
        case .pairing:
            guard let pool = wiring.pool.read() else {
                observeWatched(nil, reading: reading)
                noteBlocked(.poolUnreadable)
                return
            }
            switch HomeAdoption.pairing(record: read, pool: pool, lane: .cc) {
            case .orphanBorrowBinding:
                observeWatched(nil, reading: reading)
                guard lockFree(wiring) else { return }
                await submit(.reconcileBorrow(lane: .cc), key: .reconcileBorrow(.cc), wiring: wiring)
            case .corrupt:
                observeWatched(nil, reading: reading)
                noteBlocked(.recordCorrupt)
            case .consistent:
                noteBlocked(blockReason(enabled: enabled, gateOpen: gateOpen))
                await decideBorrow(record, reading: reading, wiring: wiring)
            }
        case .abort, .settleBorrowed, .settleReturning, .continueReturn:
            observeWatched(nil, reading: reading)
            guard lockFree(wiring) else { return }
            await submit(.reconcileBorrow(lane: .cc), key: .reconcileBorrow(.cc), wiring: wiring)
        case .publish(let held):
            observeWatched(nil, reading: reading)
            await publishStep(held, reading: reading, wiring: wiring)
        case .startReturn:
            // 진행 의도의 갈래에는 나오지 않는다 — 반환의 시작은 `.unborrow` 의 몫이다.
            observeWatched(nil, reading: reading)
        }
    }

    /// 한 틱의 잠금 없는 판독.
    private struct Reading {
        let now: Int64
        let gateOpen: Bool
        let inventory: [InventoryAccount]
        let usage: BorrowUsageSnapshot?
        let laneConfigDir: String?
    }

    private func blockReason(enabled: Bool, gateOpen: Bool) -> BlockReason? {
        if !enabled { return .disabled }
        return gateOpen ? nil : .interlockClosed
    }

    /// 지켜보는 행을 이력에 먹인다. 지켜보는 행이 바뀌거나 없으면 이력을 지운다.
    @discardableResult
    private func observeWatched(_ watch: (key: String, row: BorrowUsageRow?)?, reading: Reading) -> BorrowTriggerOutcome {
        guard let watch else {
            if watchedKey != nil { history.reset() }
            watchedKey = nil
            return .none
        }
        if watchedKey != watch.key { history.reset() }
        watchedKey = watch.key
        return history.observe(reading.usage, row: watch.row, now: reading.now)
    }

    // MARK: 차용 판단

    private func decideBorrow(_ record: BorrowRecord?, reading: Reading, wiring: BorrowControllerWiring) async {
        let ccRow = reading.usage?.ccRow(laneConfigDir: reading.laneConfigDir)
        let trigger = observeWatched((key: "cc", row: ccRow), reading: reading)
        let basis: BorrowDwellBasis = record.map { .none(writtenAtEpoch: $0.writtenAtEpoch) } ?? .noRecord
        // 표지는 그것을 세운 기록이 반환으로 `none` 에 닿았을 때만 따른다 — 반환은 nonce 를 유지한다.
        if let marker = chainMarker, marker.nonce != record?.nonce { chainMarker = nil }
        guard BorrowPolicy.wantsBorrow(gateOpen: reading.gateOpen, chainMarker: chainMarker != nil,
                                       trigger: trigger, basis: basis, now: reading.now)
        else { return }
        // 잠금에 막힌 틱은 차용 판단으로 세지 않는다 — 후보를 보기 전에 탐침한다.
        guard lockFree(wiring) else { return }
        guard let usage = reading.usage,
              let candidate = firstCandidate(usage: usage, reading: reading, homeOrg: nil,
                                             excludedIDs: refusedDonorIDs(now: reading.now), wiring: wiring)
        else {
            chainMarker = nil
            return
        }
        guard let window = chainMarker?.triggerWindow ?? trigger.triggerWindow else { return }
        let donor = BorrowPolicy.donor(candidate, triggerWindow: window, snapshot: usage,
                                       laneConfigDir: reading.laneConfigDir, now: reading.now)
        chainMarker = nil
        let outcome = await submit(.borrow(lane: .cc, donor: donor), key: .borrow(.cc), wiring: wiring)
        // 차용 단계로 넘어간 결과만 성공이다. 거절·롤백·단계 실패는 모두 이 기증자를 빼 다음 순위가 평가되게
        // 한다 — 원인이 기증자 쪽이 아니어도 과다 제외는 차용을 늦출 뿐이다.
        if case .borrowTransitioned(let transition) = outcome, case .borrowed = transition.after { return }
        refusedDonors[donor.id] = reading.now
    }

    /// 거절이 아직 살아 있는 기증자. 재차용 체류가 지난 거절은 잊는다.
    private func refusedDonorIDs(now: Int64) -> Set<String> {
        refusedDonors = refusedDonors.filter { now - $0.value < BorrowPolicyConfig.dwellSeconds }
        return Set(refusedDonors.keys)
    }

    /// 순위대로 하나씩 임대 표와 센서스를 보고 처음 통과한 후보.
    private func firstCandidate(usage: BorrowUsageSnapshot, reading: Reading, homeOrg: String?,
                                excludedIDs: Set<String>, wiring: BorrowControllerWiring) -> InventoryAccount? {
        let waits = wiring.leases.liveWaits()
        let excluded = BorrowPolicy.excludedGroups(snapshot: usage, laneConfigDir: reading.laneConfigDir,
                                                   homeOrg: homeOrg, waits: waits ?? [],
                                                   inventory: reading.inventory)
        let ranked = BorrowPolicy.rankedCandidates(inventory: reading.inventory, snapshot: usage, now: reading.now,
                                                   excludedGroups: excluded, excludedIDs: excludedIDs)
        return BorrowPolicy.firstPassing(ranked, admits: { account in
            // 표를 판정할 수 없으면 후보는 빠진다.
            waits != nil && wiring.leases.admits(group: Self.group(of: account, usage: usage,
                                                                  inventory: reading.inventory))
        }, census: { wiring.census.liveness(of: $0.configDir) })
    }

    /// 후보와 같은 조직 그룹의 인벤토리 계정. 조직을 모르면 그 계정 하나다.
    static func group(of account: InventoryAccount, usage: BorrowUsageSnapshot,
                      inventory: [InventoryAccount]) -> [BorrowGroupMember] {
        let key = BorrowPolicy.groupKey(orgHash: usage.row(id: account.id)?.orgHash, id: account.id)
        let members = inventory.filter {
            BorrowPolicy.groupKey(orgHash: usage.row(id: $0.id)?.orgHash, id: $0.id) == key
        }
        return members.map { BorrowGroupMember(id: $0.id, configDir: $0.configDir) }
    }

    // MARK: 차용 중

    private func steady(_ record: BorrowRecord, reading: Reading, wiring: BorrowControllerWiring) async {
        guard let donor = record.donor else {
            observeWatched(nil, reading: reading)
            return
        }
        let donorRow = reading.usage?.row(id: donor.id)
        let alarm = observeWatched((key: "donor:" + record.nonce + ":" + donor.id, row: donorRow), reading: reading)
        let homeOrg = homeOrgHash(record, wiring: wiring)
        let live = BorrowPolicy.homeLive(rows: wiring.tracker.rows(now: reading.now), homeOrg: homeOrg,
                                         now: reading.now)
        let conditions = BorrowPolicy.returnConditions(record: record, live: live, now: reading.now)
        // 표를 판정할 수 없으면 대기로 인한 강제는 서지 않는다.
        let waits = wiring.leases.liveWaits() ?? []
        let forcing = BorrowPolicy.forcing(alarm: alarm,
                                           waitNamesDonorGroup: BorrowPolicy.waitNamesGroup(waits, group: donor.group),
                                           dwellMet: conditions.dwellMet)
        let decision = BorrowPolicy.steadyDecision(conditions: conditions, forcing: forcing) {
            guard reading.gateOpen, let usage = reading.usage else { return false }
            let excluded = refusedDonorIDs(now: reading.now).union([donor.id])
            return firstCandidate(usage: usage, reading: reading, homeOrg: homeOrg, excludedIDs: excluded,
                                  wiring: wiring) != nil
        }
        switch decision {
        case .hold:
            clearChainMarker(of: record)
        case .unborrow:
            clearChainMarker(of: record)
            guard lockFree(wiring) else { return }
            await submit(.unborrow(lane: .cc), key: .unborrow(.cc), wiring: wiring)
        case .chainUnborrow:
            guard lockFree(wiring) else { return }
            let outcome = await submit(.unborrow(lane: .cc), key: .unborrow(.cc), wiring: wiring)
            // 표지는 반환이 실제로 시작됐을 때만 남긴다. 체인 조건이 여전히 서면 다음 틱이 다시 판단한다.
            if case .borrowTransitioned(let transition) = outcome, case .returning = transition.after {
                chainMarker = ChainMarker(nonce: record.nonce, triggerWindow: record.triggerWindow ?? .manual)
            } else {
                chainMarker = nil
            }
        }
    }

    /// 차용 중인 기록이 보이면 그 기록의 체인 반환은 진행 중이 아니다 — 체인이 아닌 판단에서 표지를 지운다.
    private func clearChainMarker(of record: BorrowRecord) {
        if chainMarker?.nonce == record.nonce { chainMarker = nil }
    }

    private func homeOrgHash(_ record: BorrowRecord, wiring: BorrowControllerWiring) -> String? {
        if let cached = homeOrgCache[record.nonce] { return cached }
        guard let home = record.home, let org = wiring.homeOrg.orgHash(homeSlug: home) else { return nil }
        homeOrgCache = [record.nonce: org]
        return org
    }

    // MARK: 반환의 발행 단계

    private func publishStep(_ record: BorrowRecord, reading: Reading, wiring: BorrowControllerWiring) async {
        let homeOrg = homeOrgHash(record, wiring: wiring)
        if BorrowPolicy.publishWitnessed(usage: reading.usage, recordWrittenAt: record.writtenAtEpoch,
                                         homeOrg: homeOrg, now: reading.now, laneConfigDir: reading.laneConfigDir) {
            guard lockFree(wiring) else { return }
            await submit(.reconcileBorrow(lane: .cc), key: .reconcileBorrow(.cc), wiring: wiring)
            return
        }
        // 발행 주기를 파일에서 모르면(파일이 없거나 깨졌을 때) 발행 일정의 주기로 잰다.
        let horizon = BorrowPolicyConfig.horizon(interval: reading.usage?.publishIntervalSeconds)
            ?? BorrowPolicyConfig.horizon(interval: PublishSchedule.intervalSeconds)
        guard let horizon, reading.now - record.writtenAtEpoch > horizon,
              !waitingPublishAudited.contains(record.nonce)
        else { return }
        waitingPublishAudited.insert(record.nonce)
        audit.append(event: Event.returnWaitingPublish, actor: .scheduler, fields: [
            "nonce": .string(record.nonce),
            "stage_age_s": .int(Int(reading.now - record.writtenAtEpoch)),
        ])
    }

    // MARK: 제출

    /// 잠금이 풀려 있는가. 잡혀 있으면 그 틱은 조용히 건너뛴다.
    ///
    /// 조정자가 고착 보유자로 거부한 뒤에도 이 탐침이 막는다 — 고착 종단은 잠금을 쥔 채 남으므로, 탐침이
    /// 풀림을 볼 때까지 제출하지 않는다.
    private func lockFree(_ wiring: BorrowControllerWiring) -> Bool {
        switch wiring.lock.probe() {
        case .heldByOther: return false
        case .free: return true
        }
    }

    /// 호출자가 먼저 `lockFree` 로 탐침한다. 감사 행을 쓴 뒤 결과를 돌려준다.
    @discardableResult
    private func submit(_ intent: MutationIntent, key: CoalescingKey,
                        wiring: BorrowControllerWiring) async -> MutationOutcome {
        let request = MutationRequest(intent: intent, precondition: .none, actor: .scheduler, coalescingKey: key)
        let outcome = await wiring.submitter.submit(request)
        var fields: [String: AuditValue] = [
            "intent": .string(Self.intentName(key)),
            "outcome": .string(Self.outcomeName(outcome)),
        ]
        if case .borrow(_, let donor) = intent { fields["donor"] = .string(donor.id) }
        audit.append(event: Event.submitted, actor: .scheduler, fields: fields)
        return outcome
    }

    private func noteBlocked(_ reason: BlockReason?) {
        guard reason != lastBlocked else { return }
        lastBlocked = reason
        guard let reason else { return }
        audit.append(event: Event.blocked, actor: .scheduler, fields: ["reason": .string(reason.rawValue)])
    }

    static func intentName(_ key: CoalescingKey) -> String {
        switch key {
        case .borrow: return "borrow"
        case .unborrow: return "unborrow"
        case .reconcileBorrow: return "reconcile_borrow"
        case .rebind: return "rebind"
        case .rollback: return "rollback"
        case .refresh: return "refresh"
        case .migrate: return "migrate"
        }
    }

    /// 결과의 안정 문자열. 토큰에서 유도한 값은 싣지 않는다.
    static func outcomeName(_ outcome: MutationOutcome) -> String {
        switch outcome {
        case .applied: return "applied"
        case .refreshed: return "refreshed"
        case .droppedPreconditionMismatch: return "dropped_precondition_mismatch"
        case .autoRolledBack: return "auto_rolled_back"
        case .rolledBack: return "rolled_back"
        case .fault(let fault): return fault.errorCode
        case .borrowTransitioned(let transition):
            return transition.before.stageName + "->" + transition.after.stageName
        }
    }
}
