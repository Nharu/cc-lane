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

/// 수집 상태 파일의 계정별 마지막 성공 관측. 읽지 못하면 빈 목록이다.
protocol BorrowCollectionSource: Sendable {
    func observations() -> [BorrowHomeObservation]
}

/// 기증자 디렉터리의 생존 판정.
protocol BorrowCensusSource: Sendable {
    func liveness(of configDir: String) -> DirLiveness
}

/// 라우터 임대 표의 읽기 전용 판정.
protocol BorrowLeaseSource: Sendable {
    /// 그 그룹의 구성원을 겨냥한 살아 있는 임대의 분류. 경계는 2단이 견딜 `grant` 의 쓰기 시각 상한이다.
    func classify(group: [BorrowGroupMember], toleratingGrantsWrittenBy bound: Int64?) -> RouterLeaseClassification
    /// 살아 있는 대기 예약. 표를 판정할 수 없으면 `nil`.
    func liveWaits() -> [BorrowLiveWait]?
}

/// 답을 기다리며 멈춘 무인 세션의 보호 기록. 읽을 수 없으면 `nil` 이고, 보호 없음으로 다룬다.
protocol BorrowHaltHoldSource: Sendable {
    func liveHaltHolds() -> [BorrowHaltHold]?
}

/// 보호 기록을 읽지 않는 자리. 보호 판독기를 넘기지 않은 배선의 기본값이다.
struct NoBorrowHaltHolds: BorrowHaltHoldSource {
    func liveHaltHolds() -> [BorrowHaltHold]? { [] }
}

/// 살아 있는 시각 고정 기록 하나 — 런의 시각 발행 단계가 고정한 인벤토리 계정과 그 런.
struct BorrowVisualPin: Sendable, Equatable {
    let account: String
    let runID: String
}

/// 살아 있는 런의 시각 발행 고정 기록. 읽을 수 없으면 `nil` 이고, 고정 없음으로 다룬다.
protocol BorrowVisualPinSource: Sendable {
    func liveVisualPins() -> [BorrowVisualPin]?
}

/// 시각 고정 기록을 읽지 않는 자리. 고정 판독기를 넘기지 않은 배선의 기본값이다.
struct NoBorrowVisualPins: BorrowVisualPinSource {
    func liveVisualPins() -> [BorrowVisualPin]? { [] }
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

/// 조정자에 제출하고 결과를 래치 게이트에 넘긴다. 앱 프로세스의 비스케줄러 정문이 받은 결과는 모두 여기서
/// 정확히 한 번 보고된다.
///
/// 게이트로 입장시키지 않는다 — 래치가 걸린 동안에도 차용은 자기 규칙대로 제출하고 결과만 보고한다. 게이트가
/// 없으면(런타임 조립이 실패했으면) 보고하지 않고 결과는 감사에만 남는다. 같은 요청 둘이 디바운스 창 안에서
/// 결과 하나를 나누면 두 번 보고되며, 그것을 여기서 걸러내지 않는다.
struct GateReportingSubmitter: BorrowSubmitting {
    let coordinator: MutationCoordinator
    let gate: SafeIdleGate?

    func submit(_ request: MutationRequest) async -> MutationOutcome {
        let outcome = await coordinator.submit(request).outcome
        gate?.report(outcome, from: request.actor)
        return outcome
    }
}

/// 컨트롤러가 기대는 판독과 쓰기 자리 한 벌.
struct BorrowControllerWiring: Sendable {
    let usage: any BorrowUsageSource
    let inventory: any BorrowInventorySource
    let flag: any BorrowSwitchSource
    let records: any BorrowRecordStoring
    let pool: any BorrowPoolSource
    let collection: any BorrowCollectionSource
    let census: any BorrowCensusSource
    let leases: any BorrowLeaseSource
    let homeOrg: any BorrowHomeOrgSource
    let lock: any BorrowLockProbing
    let submitter: any BorrowSubmitting
    let audit: any AuditLogWriting
    /// 벽시계(epoch 초).
    let clock: @Sendable () -> Int64
    /// 멈춘 무인 세션의 보호 기록. 초깃값이 있어 멤버별 초기화에서 생략할 수 있고, 생략하면 보호 없이 돈다.
    var haltHolds: any BorrowHaltHoldSource = NoBorrowHaltHolds()
    /// 살아 있는 런의 시각 고정 기록. 초깃값이 있어 생략할 수 있고, 생략하면 고정 없이 돈다.
    var visualPins: any BorrowVisualPinSource = NoBorrowVisualPins()
    /// 앱 컨트롤러 생존 신호의 쓰기 자리. 초깃값이 있어 생략할 수 있고, 생략하면 신호를 쓰지 않는다.
    var heartbeat: any BorrowControllerHeartbeatWriting = NoBorrowControllerHeartbeat()
}

// MARK: - 틱 보고

/// 한 틱이 이미 읽고 판단한 값. 정책과 감사 행은 바꾸지 않고 싣기만 한다.
///
/// 배선 불가는 싣지 않는다 — 배선이 없는 틱은 보고를 만들기 전에 돌아가므로, 표시 쪽은 `nil` 보고를 받은
/// 틱에 컨트롤러의 `state` 를 읽는다.
package struct BorrowTickReport: Equatable, Sendable {
    /// `borrowed/steady` 의 `.hold` 원인. 강제 조건이 서지 않은 유지는 `notForcing` 이다.
    package enum SteadyHold: Equatable, Sendable { case notForcing, noCandidate, gateClosed, usageUnknown }

    package struct Submitted: Equatable, Sendable {
        package let intent: MutationIntent
        package let outcome: MutationOutcome
        /// 이 틱의 `.borrow` 제출이 살아 있는 체인 표지 아래에서 났다.
        package let chained: Bool

        package init(intent: MutationIntent, outcome: MutationOutcome, chained: Bool) {
            self.intent = intent
            self.outcome = outcome
            self.chained = chained
        }
    }

    /// 틱 끝에 읽은 기록(없음·손상 포함).
    package let recordAtEnd: BorrowRecordRead
    /// 새 차용이 막힌 사유. 감사 `borrow_blocked` 와 같은 값이다.
    package let blocked: BorrowController.BlockReason?
    package let newBorrowTriggerStood: Bool
    package let steadyHold: SteadyHold?
    /// 틱의 사용량 판독에서 기록의 기증자 행 5시간 창. 단계와 무관하다. 낡은 판독은 `.unknown` 이다.
    package let donorFiveHour: BorrowWindowReading?
    package let submitted: Submitted?
    /// 기록이 `returning/publish` 에 머문 시간이 발행 지평을 넘었다. 매 틱 다시 판정한다.
    package let publishOverdue: Bool
    /// 틱 끝의 기록이 진행 단계에서 정체 시간을 넘게 바뀌지 않았다. 매 틱 기록 시각에서 다시 판정한다.
    package let stalled: Bool
    package let lockBusySkipped: Bool
    package let homeResetsAtEpoch: Int64?
    /// `.fiveHour` 나 `.sevenDay` 만.
    package let homeResetWindow: BorrowTriggerWindow?
    /// 인벤토리의 대화형 예약 행 id.
    package let interactiveAccountID: String?

    package init(recordAtEnd: BorrowRecordRead, blocked: BorrowController.BlockReason?, newBorrowTriggerStood: Bool,
                 steadyHold: SteadyHold?, donorFiveHour: BorrowWindowReading?, submitted: Submitted?,
                 publishOverdue: Bool, lockBusySkipped: Bool, homeResetsAtEpoch: Int64?,
                 homeResetWindow: BorrowTriggerWindow?, interactiveAccountID: String?, stalled: Bool = false) {
        self.recordAtEnd = recordAtEnd
        self.blocked = blocked
        self.newBorrowTriggerStood = newBorrowTriggerStood
        self.steadyHold = steadyHold
        self.donorFiveHour = donorFiveHour
        self.submitted = submitted
        self.publishOverdue = publishOverdue
        self.lockBusySkipped = lockBusySkipped
        self.homeResetsAtEpoch = homeResetsAtEpoch
        self.homeResetWindow = homeResetWindow
        self.interactiveAccountID = interactiveAccountID
        self.stalled = stalled
    }

    /// 기록의 홈 창에서 리셋 시각을 고른다. 트리거 창이 5시간·7일이면 그 창, 수동·거부면 리셋을 아는 둘 중
    /// 이른 쪽이고, 그 밖이나 고른 창을 모르면 둘 다 `nil` 이다.
    ///
    /// 홈이 5시간 한도 없음으로 기록된 차용은 5시간 리셋 시각을 버린다 — 트리거 창이 5시간이어도 주간 창이다.
    static func homeReset(_ record: BorrowRecord) -> (epoch: Int64, window: BorrowTriggerWindow)? {
        let five = record.homeFiveHourUnlimited ? nil : record.homeWindows.fiveHour.resetsAtEpoch
        let seven = record.homeWindows.sevenDay.resetsAtEpoch
        switch record.triggerWindow {
        case .fiveHour?:
            if record.homeFiveHourUnlimited { return seven.map { ($0, .sevenDay) } }
            return five.map { ($0, .fiveHour) }
        case .sevenDay?:
            return seven.map { ($0, .sevenDay) }
        case .manual?, .rejected?:
            switch (five, seven) {
            case let (five?, seven?): return seven < five ? (seven, .sevenDay) : (five, .fiveHour)
            case let (five?, nil): return (five, .fiveHour)
            case let (nil, seven?): return (seven, .sevenDay)
            case (nil, nil): return nil
            }
        case nil:
            return nil
        }
    }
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
        static let hold = "borrow_hold"
        static let shareSync = "borrow_share_sync"
    }

    /// 보류 행의 단계 — 새 차용인가, 체인 표지 아래나 차용 중의 체인인가.
    enum HoldStage: String, Sendable, Hashable {
        case borrow
        case chain
    }

    /// 열린 게이트 아래에서 차용이 나아가지 않은 까닭.
    enum HoldReason: String, Sendable, Equatable {
        case usageUnknown = "usage_unknown"
        case triggerUnconfirmed = "trigger_unconfirmed"
        case triggerDwell = "trigger_dwell"
        case lockBusy = "lock_busy"
        case noCandidate = "no_candidate"
    }

    /// 보류 행의 중복 억제 서명. 센서스 원인은 넣지 않는다. 시각 고정 때문에 버린 후보와 그 고정의 런이 바뀌면
    /// 새 행을 쓴다.
    private struct HoldSignature: Equatable {
        let reason: HoldReason
        let accounts: [String: BorrowCandidateToken]
        let pinnedCandidate: String?
        let pinRunID: String?
    }

    /// 새 차용을 막는 사유. 바뀔 때만 감사한다.
    package enum BlockReason: String, Sendable, Equatable {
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
    /// 단계마다 마지막으로 쓴 보류 행의 서명. 에피소드가 끝나면 지워 같은 서명도 다시 쓴다.
    private var lastHold: [HoldStage: HoldSignature] = [:]
    /// 지난 틱이 읽은 기록. 바뀌면 체인 단계의 보류 에피소드가 끝난다.
    private var holdRecordRead: BorrowRecordRead?
    /// 대기 감사를 이미 쓴 기록 nonce.
    private var waitingPublishAudited: Set<String> = []
    /// 기록 nonce 마다 얻은 홈 조직 해시. 지금 기록의 것 하나만 둔다.
    private var homeOrgCache: [String: String] = [:]
    /// 진행 중인 틱이 보고에 실을 값. 틱마다 새로 시작한다.
    private var notes = TickNotes()
    /// 끝난 틱이 남긴 보고. `takeTickReport()` 가 꺼내면 비운다.
    private var lastReport: BorrowTickReport?
    /// 같은 기록에 대한 연속 분쟁과 다음 재판정 시각. 재시작에 사라져 한 번 바로 판정한다.
    private var backoff: Backoff?
    /// 공유 차용 nonce 마다 마지막으로 공유 점검을 제출한 시각. 지금 기록의 것 하나만 두고, 재시작에 사라지면
    /// 기록 시각에서 잰다.
    private var shareCheckedAt: [String: Int64] = [:]

    private struct Backoff {
        let key: String
        let count: Int
        let retryAt: Int64
    }

    private struct TickNotes {
        var usage: BorrowUsageSnapshot?
        var blocked: BlockReason?
        var newBorrowTriggerStood = false
        var steadyHold: BorrowTickReport.SteadyHold?
        var submitted: BorrowTickReport.Submitted?
        var lockBusySkipped = false
    }

    init(wiring: BorrowControllerWiring) {
        self.state = .ready
        self.wiring = wiring
        self.audit = wiring.audit
    }

    /// 배선의 보호 판독기. 강등 컨트롤러는 `nil` 이다. 생산 배선이 보호를 켜는지 시험이 확인한다.
    package nonisolated var haltHoldSourceForTesting: (any Sendable)? { wiring?.haltHolds }

    /// 배선의 시각 고정 판독기. 강등 컨트롤러는 `nil` 이다. 생산 배선이 고정을 켜는지 시험이 확인한다.
    package nonisolated var visualPinSourceForTesting: (any Sendable)? { wiring?.visualPins }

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

    /// 한 틱. 진행 중에 온 틱은 버린다. 한 틱은 많아야 하나를 제출하고, 끝에서 그 틱의 보고를 남긴다.
    ///
    /// 마친 틱은 그 시각을 생존 신호로 쓴다 — 차용 스위치가 꺼진 틱도 쓴다. 버린 틱과 강등 컨트롤러는 쓰지 않는다.
    package func tick(now: Int64) async {
        guard let wiring, !inFlight else { return }
        inFlight = true
        defer { inFlight = false }
        notes = TickNotes()
        let inventory = await run(wiring, now: now)
        wiring.heartbeat.beat(at: now)
        lastReport = report(wiring, inventory: inventory, now: now)
    }

    /// 마지막 틱이 남긴 보고를 꺼내고 비운다. 배선이 없거나 진행 중이라 떨어진 틱은 보고를 남기지 않는다.
    package func takeTickReport() -> BorrowTickReport? {
        defer { lastReport = nil }
        return lastReport
    }

    /// 틱 끝의 기록과 이 틱의 판독으로 보고를 짓는다.
    private func report(_ wiring: BorrowControllerWiring, inventory: [InventoryAccount]?,
                        now: Int64) -> BorrowTickReport {
        let recordAtEnd = wiring.records.read()
        let record: BorrowRecord?
        if case .valid(let held) = recordAtEnd { record = held } else { record = nil }
        let usage = notes.usage
        var donorFiveHour: BorrowWindowReading?
        if let usage, let donor = record?.donor, let row = usage.row(id: donor.id) {
            donorFiveHour = BorrowPolicy.reading(row.fiveHour, now: now,
                                                 fresh: BorrowPolicy.freshHorizon(usage, now: now) != nil)
        }
        var publishOverdue = false
        if let record, record.phase == .returning(.publish), let horizon = Self.publishHorizon(usage) {
            publishOverdue = now - record.writtenAtEpoch > horizon
        }
        let reset = record.flatMap(BorrowTickReport.homeReset)
        return BorrowTickReport(
            recordAtEnd: recordAtEnd, blocked: notes.blocked, newBorrowTriggerStood: notes.newBorrowTriggerStood,
            steadyHold: notes.steadyHold, donorFiveHour: donorFiveHour, submitted: notes.submitted,
            publishOverdue: publishOverdue, lockBusySkipped: notes.lockBusySkipped,
            homeResetsAtEpoch: reset?.epoch, homeResetWindow: reset?.window,
            interactiveAccountID: inventory?.first { $0.interactiveReserved }?.id,
            stalled: record.map { BorrowRecovery.stalled($0, now: now) } ?? false)
    }

    /// 잠자기에서 깨어났다. 트리거 이력을 지운다.
    package func noteWake() {
        history.reset()
    }

    // MARK: 한 틱

    /// 이 틱이 읽은 인벤토리를 돌려준다 — 보고가 같은 판독을 쓴다.
    private func run(_ wiring: BorrowControllerWiring, now: Int64) async -> [InventoryAccount]? {
        let enabled = wiring.flag.isEnabled()
        let inventory = wiring.inventory.accounts()
        await step(wiring, now: now, enabled: enabled, inventory: inventory)
        return inventory
    }

    private func step(_ wiring: BorrowControllerWiring, now: Int64, enabled: Bool,
                      inventory: [InventoryAccount]?) async {
        let gateOpen = BorrowInterlock.evaluate(enabled: enabled, inventory: inventory)
        if !gateOpen {
            chainMarker = nil
            lastHold = [:]
        }
        let read = wiring.records.read()
        if read != holdRecordRead { lastHold[.chain] = nil }
        holdRecordRead = read
        let usage = wiring.usage.read().flatMap(BorrowUsageSnapshot.decode)
        notes.usage = usage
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
        case .share(let held):
            // 공유 중에도 반환·강제·체인 판정은 `borrowed/steady` 와 같다. 유지일 때만 공유 점검을 낸다.
            noteBlocked(blockReason(enabled: enabled, gateOpen: gateOpen))
            if await steady(held, reading: reading, wiring: wiring) {
                await shareCheck(held, reading: reading, wiring: wiring)
            }
        case .resolveConvert(let held):
            observeWatched(nil, reading: reading)
            await reconcile(backoffKey: Self.backoffKey(held), now: now, wiring: wiring)
        case .pairing:
            guard let pool = wiring.pool.read() else {
                observeWatched(nil, reading: reading)
                noteBlocked(.poolUnreadable)
                return
            }
            switch HomeAdoption.pairing(record: read, pool: pool, lane: .cc) {
            case .orphanBorrowBinding:
                observeWatched(nil, reading: reading)
                await reconcile(backoffKey: Self.orphanBackoffKey, now: now, wiring: wiring)
            case .corrupt:
                observeWatched(nil, reading: reading)
                noteBlocked(.recordCorrupt)
            case .consistent:
                noteBlocked(blockReason(enabled: enabled, gateOpen: gateOpen))
                await decideBorrow(record, occupant: LaneOccupant(pool: pool, lane: .cc), reading: reading,
                                   wiring: wiring)
            }
        case .abort, .settleBorrowed, .settleReturning, .continueReturn:
            observeWatched(nil, reading: reading)
            await reconcile(backoffKey: record.map(Self.backoffKey) ?? Self.orphanBackoffKey, now: now,
                            wiring: wiring)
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

        /// 2단이 견딜 `grant` 의 쓰기 시각 상한. 틱 시작에 고정된 `now` 에서 재므로 어떤 센서스보다 앞이고,
        /// 입장이 아무리 늦어도 이 값은 움직이지 않는다.
        var leaseBound: Int64 { now - BorrowPolicyConfig.leaseGrantMinAgeSeconds }
    }

    private func blockReason(enabled: Bool, gateOpen: Bool) -> BlockReason? {
        if !enabled { return .disabled }
        return gateOpen ? nil : .interlockClosed
    }

    /// 지켜보는 행을 이력에 먹인다. 지켜보는 행이 바뀌거나 없으면 이력을 지운다. `confirm` 은 그 행의
    /// 역할이 정한 두 발행 확인 문턱이다.
    @discardableResult
    private func observeWatched(_ watch: (key: String, row: BorrowUsageRow?, confirm: BorrowThreshold)?,
                                reading: Reading) -> BorrowTriggerOutcome {
        guard let watch else {
            if watchedKey != nil { history.reset() }
            watchedKey = nil
            return .none
        }
        if watchedKey != watch.key { history.reset() }
        watchedKey = watch.key
        return history.observe(reading.usage, row: watch.row, now: reading.now, confirm: watch.confirm)
    }

    // MARK: 차용 판단

    /// `occupant` 는 같은 틱의 풀 판독이 답한, 레인에 든 계정이다. 지켜보는 행·홈 창·제외 그룹이 모두 그 계정의
    /// 행을 쓴다. 이력의 키에 그 계정을 넣어, 레인의 계정이 바뀌면 앞 계정의 관측을 이어 세지 않는다.
    private func decideBorrow(_ record: BorrowRecord?, occupant: LaneOccupant, reading: Reading,
                              wiring: BorrowControllerWiring) async {
        let laneRow = reading.usage?.laneRow(occupant, laneConfigDir: reading.laneConfigDir)
        var key = "cc"
        if case .bound(let slug) = occupant { key += ":" + slug }
        let trigger = observeWatched((key: key, row: laneRow, confirm: BorrowPolicyConfig.homeConfirm),
                                     reading: reading)
        let basis: BorrowDwellBasis = record.map { .none(writtenAtEpoch: $0.writtenAtEpoch) } ?? .noRecord
        // 표지는 그것을 세운 기록이 반환으로 `none` 에 닿았을 때만 따른다 — 반환은 nonce 를 유지한다.
        if let marker = chainMarker, marker.nonce != record?.nonce { chainMarker = nil }
        // 보고는 게이트와 따로 트리거가 섰는지를 싣는다 — 닫힌 게이트 아래의 트리거가 거부 알림이 된다.
        let stood = BorrowPolicy.wantsBorrow(gateOpen: true, chainMarker: chainMarker != nil,
                                             trigger: trigger, basis: basis, now: reading.now)
        notes.newBorrowTriggerStood = stood
        guard reading.gateOpen else { return }
        let laneWindows = knownLaneWindows(laneRow, reading: reading)
        // 레인에 든 계정의 아는 창이 모두 홈 확인 문턱 아래면 새 차용의 보류 에피소드가 끝난다.
        if !laneWindows.isEmpty,
           laneWindows.allSatisfy({ $0.value.utilization < BorrowPolicyConfig.homeConfirm.value($0.key) }) {
            lastHold[.borrow] = nil
        }
        guard stood else {
            if let reason = silentReason(laneRow: laneRow, windows: laneWindows, trigger: trigger, reading: reading) {
                noteHold(.borrow, reason)
            }
            return
        }
        let stage: HoldStage = chainMarker != nil ? .chain : .borrow
        // 잠금에 막힌 틱은 차용 판단으로 세지 않는다 — 후보를 보기 전에 탐침한다.
        guard lockFree(wiring) else {
            noteHold(stage, .lockBusy)
            return
        }
        guard let usage = reading.usage else {
            noteHold(stage, .usageUnknown)
            chainMarker = nil
            return
        }
        // 고정 후보만 통과하면 그 후보를 빌린다 — 고정은 순위를 미는 것뿐이다.
        let selection = firstCandidate(usage: usage, laneRow: laneRow, reading: reading, homeOrg: nil,
                                       excludedIDs: refusedDonorIDs(now: reading.now),
                                       pins: wiring.visualPins.liveVisualPins() ?? [], wiring: wiring)
        guard let candidate = selection.chosen else {
            noteHold(stage, .noCandidate, accounts: selection.tokens, censusCauses: selection.censusCauses)
            chainMarker = nil
            return
        }
        guard let window = chainMarker?.triggerWindow ?? trigger.triggerWindow else { return }
        // 2단과 공유 단에서 고른 후보만 경계와 견딜 보유자를 싣는다 — 2단은 센서스 idle 구성원, 공유 단은 분류 때의
        // 보유자다.
        let tolerated = selection.toleratedHolders
        let donor = BorrowPolicy.donor(candidate, triggerWindow: window, snapshot: usage,
                                       laneRow: laneRow, now: reading.now,
                                       toleratingGrantsWrittenBy: tolerated == nil ? nil : reading.leaseBound,
                                       toleratedGrantHolders: tolerated ?? [], share: selection.share)
        let chained = chainMarker != nil
        chainMarker = nil
        let outcome = await submit(.borrow(lane: .cc, donor: donor), key: .borrow(.cc), wiring: wiring,
                                   chained: chained)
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

    /// 이 발행에서 아는, 레인에 든 계정의 창. 파일이 신선하지 않거나 그 행이 없으면 비어 있다.
    private func knownLaneWindows(_ laneRow: BorrowUsageRow?,
                                  reading: Reading) -> [BorrowWindowKind: BorrowKnownWindow] {
        guard let usage = reading.usage, let laneRow,
              BorrowPolicy.freshHorizon(usage, now: reading.now) != nil
        else { return [:] }
        var windows: [BorrowWindowKind: BorrowKnownWindow] = [:]
        for kind in BorrowWindowKind.allCases {
            if let window = BorrowPolicy.known(laneRow.window(kind), now: reading.now) {
                windows[kind] = window
            }
        }
        return windows
    }

    /// 열린 게이트 아래 트리거가 서지 않은 틱의 보류 사유. 우선순위대로 — 레인에 든 계정을 모름, 트리거는 섰으나
    /// 체류에 막힘, 아는 창 하나가 홈 확인 문턱 이상(확인이 아직 서지 않음). 그 밖에는 행이 없다.
    private func silentReason(laneRow: BorrowUsageRow?, windows: [BorrowWindowKind: BorrowKnownWindow],
                              trigger: BorrowTriggerOutcome, reading: Reading) -> HoldReason? {
        if reading.usage == nil || laneRow == nil || windows.isEmpty { return .usageUnknown }
        if trigger.isTriggered { return .triggerDwell }
        if windows.contains(where: { $0.value.utilization >= BorrowPolicyConfig.homeConfirm.value($0.key) }) {
            return .triggerUnconfirmed
        }
        return nil
    }

    /// 순위대로 두 단으로 임대 표와 센서스를 보고 처음 통과한 후보와, 걸린 계정마다의 토큰. 새 차용과 체인
    /// 탐색이 같은 경계로 이 함수를 부른다. `laneRow` 는 지금 레인에 든 계정의 행 — 새 차용은 풀의 바인딩이
    /// 가리키는 계정, 체인 탐색은 기록의 기증자 — 이고 그 그룹을 후보에서 뺀다.
    ///
    /// 멈춘 무인 세션의 보호 그룹은 두 단 모두의 뒤로 민다. 쓰는 쪽은 보호 기록을 쓴 뒤에 임대를 반납하므로,
    /// 선택 앞에서 한 번만 읽으면 그 사이에 쓰기와 반납을 마친 계정이 `free` 로 보이고 보호는 보이지 않는다. 그래서
    /// 선택 뒤에 보호를 다시 읽고, 고른 후보의 그룹이 새로 보호되었으면 새 보호 집합으로 한 번 다시 고른다. 보호를
    /// 읽을 수 없으면 보호 없이 고른다.
    ///
    /// 살아 있는 시각 고정의 그룹은 보호 그룹을 포함한 모든 후보의 뒤로 민다. 고정 목록은 부르는 쪽이 그 틱에 한
    /// 번 읽어 넘긴다 — 한 틱의 강제 판정과 체인 탐색이 같은 고정을 본다. 고정은 런이 끝날 때까지 사는 기록이라
    /// 보호처럼 선택 뒤에 다시 읽지 않는다.
    private func firstCandidate(usage: BorrowUsageSnapshot, laneRow: BorrowUsageRow?, reading: Reading,
                                homeOrg: String?, excludedIDs: Set<String>, pins: [BorrowVisualPin],
                                wiring: BorrowControllerWiring) -> BorrowCandidateSelection {
        let waits = wiring.leases.liveWaits()
        let excluded = BorrowPolicy.excludedGroups(snapshot: usage, laneRow: laneRow,
                                                   homeOrg: homeOrg, waits: waits ?? [],
                                                   inventory: reading.inventory)
        let screen = BorrowPolicy.screenCandidates(inventory: reading.inventory, snapshot: usage, now: reading.now,
                                                   excludedGroups: excluded, excludedIDs: excludedIDs)
        let bound = reading.leaseBound
        func heldGroups() -> Set<String> {
            BorrowPolicy.heldGroups(holds: wiring.haltHolds.liveHaltHolds() ?? [], inventory: reading.inventory,
                                    snapshot: usage)
        }
        func groupKey(_ account: InventoryAccount) -> String {
            BorrowPolicy.groupKey(orgHash: usage.row(id: account.id)?.orgHash, id: account.id)
        }
        let pinned = BorrowPolicy.pinnedGroups(pins: pins, inventory: reading.inventory, snapshot: usage)
        func select(_ held: Set<String>) -> BorrowCandidateSelection {
            BorrowPolicy.firstPassing(screen, inventory: reading.inventory, lease: { account in
                // 표를 판정할 수 없으면 후보는 빠진다.
                guard waits != nil else { return .undecidable }
                return wiring.leases.classify(group: Self.group(of: account, usage: usage, inventory: reading.inventory),
                                              toleratingGrantsWrittenBy: bound)
            }, census: { wiring.census.liveness(of: $0) }, held: { held.contains(groupKey($0)) },
               pinned: { pinned.contains(groupKey($0)) })
        }
        let first = heldGroups()
        let selection = select(first)
        guard let chosen = selection.chosen else { return selection }
        let again = heldGroups()
        let group = groupKey(chosen)
        guard again.contains(group), !first.contains(group) else { return selection }
        return select(again)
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

    /// 판정이 유지였으면 참을 돌려준다.
    @discardableResult
    private func steady(_ record: BorrowRecord, reading: Reading, wiring: BorrowControllerWiring) async -> Bool {
        guard let donor = record.donor else {
            observeWatched(nil, reading: reading)
            return false
        }
        let donorRow = reading.usage?.row(id: donor.id)
        let alarm = observeWatched((key: "donor:" + record.nonce + ":" + donor.id, row: donorRow,
                                    confirm: BorrowPolicyConfig.donorAlarmConfirm), reading: reading)
        let homeOrg = homeOrgHash(record, wiring: wiring)
        let live = BorrowPolicy.homeLive(observations: wiring.collection.observations(), homeOrg: homeOrg,
                                         now: reading.now)
        let conditions = BorrowPolicy.returnConditions(record: record, live: live, now: reading.now)
        // 표를 판정할 수 없으면 대기로 인한 강제는 서지 않는다.
        let waits = wiring.leases.liveWaits() ?? []
        // 시각 고정은 틱마다 한 번 읽어 강제 판정과 체인 탐색이 함께 쓴다. 읽을 수 없으면 고정 없음이다. 기증자 그룹은
        // 순위·거부와 같은 그룹 키로 그 틱의 스냅숏에서 내고, 기록에 실린 구성원은 쓰지 않는다. 사용량을 읽지 못한
        // 틱에는 고정으로 인한 강제가 서지 않는다.
        let pins = wiring.visualPins.liveVisualPins() ?? []
        var pinnedGroups: Set<String> = []
        var pinNamesDonorGroup = false
        if let usage = reading.usage {
            pinnedGroups = BorrowPolicy.pinnedGroups(pins: pins, inventory: reading.inventory, snapshot: usage)
            pinNamesDonorGroup = pinnedGroups.contains(
                BorrowPolicy.groupKey(orgHash: usage.row(id: donor.id)?.orgHash, id: donor.id))
        }
        let forcing = BorrowPolicy.forcing(alarm: alarm,
                                           waitNamesDonorGroup: BorrowPolicy.waitNamesGroup(waits, group: donor.group),
                                           pinNamesDonorGroup: pinNamesDonorGroup,
                                           dwellMet: conditions.dwellMet)
        // 체인을 볼 수 없던 원인. 판정이 닫힘을 부르지 않았으면 강제 조건이 서지 않은 유지다.
        var unavailable: BorrowTickReport.SteadyHold?
        var searched = false
        var empty: BorrowCandidateSelection?
        /// 고정 그룹이라 버린 체인 후보와 그 그룹을 겨냥한 고정의 첫 런.
        var pinnedDrop: (candidate: String, runID: String?)?
        let decision = BorrowPolicy.steadyDecision(conditions: conditions, forcing: forcing) {
            guard reading.gateOpen else {
                unavailable = .gateClosed
                return false
            }
            guard let usage = reading.usage else {
                unavailable = .usageUnknown
                return false
            }
            let excluded = refusedDonorIDs(now: reading.now).union([donor.id])
            let selection = firstCandidate(usage: usage, laneRow: donorRow, reading: reading, homeOrg: homeOrg,
                                           excludedIDs: excluded, pins: pins, wiring: wiring)
            searched = true
            var found = selection.chosen != nil
            // 고정이 기증자 그룹을 겨냥해 선 강제에서 경보만으로는 강제되지 않을 때만 고정 그룹 후보를 「후보 없음」으로
            // 본다 — 경보 전에는 고정에서 고정으로 옮기는 헛교체가 없고, 포화나 체류를 채운 확인 경보에서는 고정
            // 후보로도 옮긴다. 고정 후보는 순위 맨 뒤라, 이 후보가 골렸다면 고정 아닌 후보는 통과하지 않았다.
            if pinNamesDonorGroup, !BorrowPolicy.alarmForcing(alarm: alarm, dwellMet: conditions.dwellMet),
               let chosen = selection.chosen {
                let group = BorrowPolicy.groupKey(orgHash: usage.row(id: chosen.id)?.orgHash, id: chosen.id)
                if pinnedGroups.contains(group) {
                    pinnedDrop = (chosen.id, BorrowPolicy.pinRuns(pins: pins, inventory: reading.inventory,
                                                                  snapshot: usage, group: group).first)
                    found = false
                }
            }
            if !found {
                unavailable = .noCandidate
                empty = selection
            }
            return found
        }
        if let empty {
            // 체인 탐색은 지금 기증자를 제외 id 로 빼므로, 그 토큰은 행에 싣지 않는다.
            var accounts = empty.tokens
            accounts[donor.id] = nil
            noteHold(.chain, .noCandidate, accounts: accounts, censusCauses: empty.censusCauses,
                     pinnedCandidate: pinnedDrop?.candidate, pinRunID: pinnedDrop?.runID)
        } else if !searched {
            lastHold[.chain] = nil
        }
        let returnReason = BorrowPolicy.returnReason(decision: decision, conditions: conditions)
        switch decision {
        case .hold:
            notes.steadyHold = unavailable ?? .notForcing
            clearChainMarker(of: record)
            return true
        case .unborrow:
            clearChainMarker(of: record)
            guard lockFree(wiring) else { return false }
            await submit(.unborrow(lane: .cc), key: .unborrow(.cc), wiring: wiring,
                         returnReason: returnReason, forcingCauses: forcing.orderedCauses,
                         returnedOnHomeUsage: conditions.clearedByUsageOnly)
        case .chainUnborrow:
            guard lockFree(wiring) else { return false }
            let outcome = await submit(.unborrow(lane: .cc), key: .unborrow(.cc), wiring: wiring,
                                       returnReason: returnReason, forcingCauses: forcing.orderedCauses)
            // 표지는 반환이 실제로 시작됐을 때만 남긴다. 체인 조건이 여전히 서면 다음 틱이 다시 판단한다.
            if case .borrowTransitioned(let transition) = outcome, case .returning = transition.after {
                chainMarker = ChainMarker(nonce: record.nonce, triggerWindow: record.triggerWindow ?? .manual)
            } else {
                chainMarker = nil
            }
        }
        return false
    }

    /// 공유 점검 제출. 컨트롤러 센서스가 기증자 디렉터리를 `idle` 로 보거나, 같은 nonce 의 마지막 점검(없으면
    /// 기록 시각)에서 점검 주기가 지났을 때만 낸다. 전환·동기화·종료 여유의 판단은 레인 잠금 아래의 메커니즘이
    /// 다시 하므로, 여기서는 제출할지만 정한다. 점검 시각은 실제로 제출했을 때만 옮긴다 — 잠금에 막힌 틱이
    /// 다음 점검을 늦추지 않는다.
    private func shareCheck(_ record: BorrowRecord, reading: Reading, wiring: BorrowControllerWiring) async {
        guard let donor = record.donor else { return }
        var idle = false
        if case .idle = wiring.census.liveness(of: donor.configDir) { idle = true }
        let last = shareCheckedAt[record.nonce] ?? record.writtenAtEpoch
        guard idle || reading.now - last >= BorrowPolicyConfig.shareCheckSeconds else { return }
        if await reconcile(backoffKey: Self.backoffKey(record), now: reading.now, wiring: wiring) {
            shareCheckedAt = [record.nonce: reading.now]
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
        if BorrowPolicy.publishWitnessed(usage: reading.usage, recordWrittenAt: record.writtenAtEpoch,
                                         now: reading.now) {
            guard lockFree(wiring) else { return }
            await submit(.reconcileBorrow(lane: .cc), key: .reconcileBorrow(.cc), wiring: wiring)
            return
        }
        guard let horizon = Self.publishHorizon(reading.usage), reading.now - record.writtenAtEpoch > horizon,
              !waitingPublishAudited.contains(record.nonce)
        else { return }
        waitingPublishAudited.insert(record.nonce)
        audit.append(event: Event.returnWaitingPublish, actor: .scheduler, fields: [
            "nonce": .string(record.nonce),
            "stage_age_s": .int(Int(reading.now - record.writtenAtEpoch)),
        ])
    }

    /// 발행 대기의 지평. 발행 주기를 파일에서 모르면(파일이 없거나 깨졌을 때) 발행 일정의 주기로 잰다.
    private static func publishHorizon(_ usage: BorrowUsageSnapshot?) -> Int64? {
        BorrowPolicyConfig.horizon(interval: usage?.publishIntervalSeconds)
            ?? BorrowPolicyConfig.horizon(interval: PublishSchedule.intervalSeconds)
    }

    // MARK: 제출

    /// 잠금이 풀려 있는가. 잡혀 있으면 그 틱은 조용히 건너뛴다.
    ///
    /// 조정자가 고착 보유자로 거부한 뒤에도 이 탐침이 막는다 — 고착 종단은 잠금을 쥔 채 남으므로, 탐침이
    /// 풀림을 볼 때까지 제출하지 않는다.
    private func lockFree(_ wiring: BorrowControllerWiring) -> Bool {
        switch wiring.lock.probe() {
        case .heldByOther:
            notes.lockBusySkipped = true
            return false
        case .free: return true
        }
    }

    /// 단계 복구 제출. 같은 기록의 분쟁 뒤 다음 재판정 시각 전이면 탐침도 제출도 하지 않는다 — 그 틱에는
    /// 키체인 읽기도 감사 행도 없다. 분쟁이면 간격을 배로 늘리고, 그 밖의 결과는 감속을 지운다. 제출했으면 참을
    /// 돌려준다.
    @discardableResult
    private func reconcile(backoffKey key: String, now: Int64, wiring: BorrowControllerWiring) async -> Bool {
        if let backoff, backoff.key == key, now < backoff.retryAt { return false }
        guard lockFree(wiring) else { return false }
        let outcome = await submit(.reconcileBorrow(lane: .cc), key: .reconcileBorrow(.cc), wiring: wiring)
        guard case .fault(.borrowSlotDisputed) = outcome else {
            backoff = nil
            return true
        }
        let count = backoff.flatMap { $0.key == key ? $0.count : nil }.map { $0 + 1 } ?? 1
        backoff = Backoff(key: key, count: count, retryAt: now + Self.backoffSeconds(after: count))
        return true
    }

    /// 감속 상한(초).
    static let backoffCapSeconds: Int64 = 1800

    /// n 번째 연속 분쟁 뒤의 간격. 60초에서 배로 늘려 상한에서 멈추고, 횟수로 멈추지는 않는다.
    static func backoffSeconds(after count: Int) -> Int64 {
        let doublings = min(max(count - 1, 0), 5)
        return min(60 << Int64(doublings), backoffCapSeconds)
    }

    /// 기록 없는 고아 분쟁의 감속 키.
    static let orphanBackoffKey = "orphan"

    /// 기록이 어떤 식으로든 바뀌면 키가 바뀐다.
    static func backoffKey(_ record: BorrowRecord) -> String {
        "\(record.nonce)|\(record.phase.stageName)|\(record.writtenAtEpoch)"
    }

    /// 호출자가 먼저 `lockFree` 로 탐침한다. 감사 행을 쓴 뒤 결과를 돌려준다. `returnReason`·`forcingCauses` 는
    /// steady 의 반환 제출만 넘긴다. `returnedOnHomeUsage` 는 그 가운데 홈으로 돌아가는 반환만 넘긴다 — 체인 반환은
    /// 기본값을 쓴다.
    @discardableResult
    private func submit(_ intent: MutationIntent, key: CoalescingKey,
                        wiring: BorrowControllerWiring, chained: Bool = false,
                        returnReason: BorrowReturnReason? = nil,
                        forcingCauses: [BorrowForcing.Cause] = [],
                        returnedOnHomeUsage: Bool = false) async -> MutationOutcome {
        let request = MutationRequest(intent: intent, precondition: .none, actor: .scheduler, coalescingKey: key)
        let outcome = await wiring.submitter.submit(request)
        notes.submitted = BorrowTickReport.Submitted(intent: intent, outcome: outcome, chained: chained)
        // 제출은 두 단계의 보류 에피소드를 모두 끝낸다.
        lastHold = [:]
        audit.append(event: Event.submitted, actor: .scheduler,
                     fields: Self.submittedFields(intent: intent, key: key, outcome: outcome,
                                                  returnReason: returnReason, forcingCauses: forcingCauses,
                                                  returnedOnHomeUsage: returnedOnHomeUsage))
        // 공유 동기화는 방향만 남긴다. 토큰에서 유도한 값은 싣지 않는다.
        if case .borrowTransitioned(let transition) = outcome, let sync = transition.shareSync {
            audit.append(event: Event.shareSync, actor: .scheduler, fields: ["direction": .string(sync.rawValue)])
        }
        return outcome
    }

    /// 보류 행. 단계마다 마지막 서명과 같으면 쓰지 않는다. `accounts` 는 후보 없음에만 싣고, 센서스 원인은
    /// 판정불가 토큰이 있을 때만 싣는다. `pinnedCandidate`·`pinRunID` 는 체인 탐색이 고른 후보를 시각 고정 그룹이라
    /// 버린 틱에만 값이 있고, 값이 있을 때만 싣는다.
    private func noteHold(_ stage: HoldStage, _ reason: HoldReason, accounts: [String: BorrowCandidateToken] = [:],
                          censusCauses: [String] = [], pinnedCandidate: String? = nil, pinRunID: String? = nil) {
        let signature = HoldSignature(reason: reason, accounts: accounts, pinnedCandidate: pinnedCandidate,
                                      pinRunID: pinRunID)
        guard lastHold[stage] != signature else { return }
        lastHold[stage] = signature
        var fields: [String: AuditValue] = [
            "stage": .string(stage.rawValue),
            "reason": .string(reason.rawValue),
        ]
        if reason == .noCandidate { fields["accounts"] = .object(accounts.mapValues { .string($0.rawValue) }) }
        if accounts.values.contains(.censusUndeterminable) {
            fields["census_causes"] = .array(censusCauses.map { .string($0) })
        }
        if let pinnedCandidate { fields["pinned_candidate"] = .string(pinnedCandidate) }
        if let pinRunID { fields["pin_run_id"] = .string(pinRunID) }
        audit.append(event: Event.hold, actor: .scheduler, fields: fields)
    }

    private func noteBlocked(_ reason: BlockReason?) {
        notes.blocked = reason
        guard reason != lastBlocked else { return }
        lastBlocked = reason
        guard let reason else { return }
        audit.append(event: Event.blocked, actor: .scheduler, fields: ["reason": .string(reason.rawValue)])
    }

    /// `borrow_submitted` 행의 필드. 컨트롤러와 CLI 명령 코어가 같은 구성으로 쓴다.
    ///
    /// 차용 제출이면 `donor`·`tier` 를 싣고, 결과가 거부·실패 토큰으로 사상되면 그 토큰을 `reason` 으로 싣는다.
    /// 성공 결과에는 `reason` 이 없다.
    ///
    /// steady 의 반환 제출이면 `return_reason`(`conditions`·`forced`·`chain`)을 싣고, 그 값이 `forced`·`chain`
    /// 이면 그 틱에 선 강제 원인을 원인 선언 순서의 문자열 배열 `forcing_causes` 로 싣는다. 기록된 리셋 시각 전에
    /// 홈 사용률을 근거로 홈에 돌아가는 제출에만 `return_basis`(`home_usage`)를 싣는다 — 리셋이 지난 반환, 따질
    /// 리셋이 없는 반환, 체인 반환에는 없다. CLI 수동 제출과 차용 제출은 기본값을 써서 세 필드가 없다.
    static func submittedFields(intent: MutationIntent, key: CoalescingKey, outcome: MutationOutcome,
                                returnReason: BorrowReturnReason? = nil,
                                forcingCauses: [BorrowForcing.Cause] = [],
                                returnedOnHomeUsage: Bool = false) -> [String: AuditValue] {
        var fields: [String: AuditValue] = [
            "intent": .string(intentName(key)),
            "outcome": .string(outcomeName(outcome)),
        ]
        if case .borrow(_, let donor) = intent {
            fields["donor"] = .string(donor.id)
            fields["tier"] = .string(tierName(donor))
        }
        if let failure = BorrowCommandCore.failure(of: outcome) {
            fields["reason"] = .string(failure.token)
        }
        if let returnReason {
            fields["return_reason"] = .string(returnReason.rawValue)
            if returnReason != .conditions {
                fields["forcing_causes"] = .array(forcingCauses.map { .string($0.rawValue) })
            }
        }
        if returnedOnHomeUsage { fields["return_basis"] = .string("home_usage") }
        return fields
    }

    /// `borrow_submitted` 의 `tier`. 공유 단이 먼저다 — 공유 기증자도 허용 경계를 싣는다.
    static func tierName(_ donor: BorrowDonor) -> String {
        if donor.share { return "shared" }
        return donor.toleratedGrantsWrittenBy == nil ? "lease_free" : "aged_grants"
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
