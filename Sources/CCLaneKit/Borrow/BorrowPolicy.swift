import Foundation

/// 차용 정책의 상수. 주기와 지평은 발행 주기에서 유도하고 정수로 따로 적지 않는다.
package enum BorrowPolicyConfig {
    /// 컨트롤러 주기(초). 발행 주기의 절반이라, 60–61초로 흔들리는 발행과 맥놀이를 일으키지 않는다.
    package static let tickPeriodSeconds: Int64 = PublishSchedule.intervalSeconds / 2

    /// 파일 신선도의 지평은 파일이 적은 발행 주기의 이 배수다.
    static let horizonIntervals: Int64 = 3

    /// 창 앎의 관측 나이 상한(초). 판독기가 발행된 창의 출처(`oauth-usage`)에 주는 TTL 이다. 수집기는 계정마다
    /// 600~1200초 간격으로 관측하므로, 발행 주기의 배수로 재면 창이 관측과 관측 사이마다 모름이 된다.
    static let windowAgeSeconds = Int64(UsageRules.sourceTTL[UsageWindow.oauthUsageSource] ?? 0)

    /// 차용 중 홈 실시간 창의 생존 한계(초). 판독기가 `oauth-usage` 출처 창을 살아 있다고 보는 TTL 과 같은 값이다.
    static let homeLiveSeconds: Double = 1800

    /// 반환 체류와 재차용 체류(초).
    static let dwellSeconds: Int64 = 1800

    /// 2단 후보가 견디는 `grant` 의 최소 나이(초). 틱 시작에서 이만큼 앞이 경계이고, 그보다 엄격히 먼저 쓰인
    /// `grant` 만 견딘다 — 라우팅 쓰기 뒤 스테이지 생성까지의 지연이 이보다 작다는 전제에 기댄다.
    static let leaseGrantMinAgeSeconds: Int64 = 300

    /// 공유 시작 여유(초). 기증자 grant 의 만료까지 이만큼 남아야 공유 차용이 선다.
    static let shareStartMarginSeconds: Int64 = 3600
    /// 공유 종료 여유(초). cc 사본의 만료까지 이보다 덜 남으면 공유를 반환으로 끝낸다 — 레인 CLI 의 갱신 창에
    /// 들어가기 전에 끝나, 두 사본이 같은 refresh 토큰으로 함께 갱신하지 않는다.
    static let shareEndMarginSeconds: Int64 = 900
    /// 공유 점검 주기(초). 기증자가 idle 로 보이지 않아도 이만큼마다 두 사본을 맞춘다.
    static let shareCheckSeconds: Int64 = 300

    /// 홈 트리거의 두 발행 확인 문턱.
    static let homeConfirm = BorrowThreshold(fiveHour: 0.9, sevenDay: 0.9)
    /// 기증자 경보의 두 발행 확인 문턱. 주간은 후보 하한과 같아, 하한 바로 아래로 들어온 기증자가 곧바로
    /// 경보를 확인하지 않는다.
    static let donorAlarmConfirm = BorrowThreshold(fiveHour: 0.9, sevenDay: 0.95)
    /// 기증 후보의 하한. 이 값 미만이어야 여유가 있다.
    static let candidateFloor = BorrowThreshold(fiveHour: 0.7, sevenDay: 0.95)
    /// 반환 조건의 홈 하한. 홈 트리거 이하라 반환 직후 다시 트리거하지 않는다.
    static let returnFloor = BorrowThreshold(fiveHour: 0.7, sevenDay: 0.9)
    /// 단발 트리거의 문턱.
    static let saturationThreshold = 1.0
    /// 두 발행 확인에서 같은 창 인스턴스로 보는 리셋 시각 차(초). 같은 인스턴스의 리셋은 발행마다 1초 미만으로
    /// 흔들리고, 다른 인스턴스는 창 길이 이상 떨어져 있다.
    static let resetToleranceSeconds: Double = 120

    /// 파일이 적은 발행 주기 `I` 에서 지평 `3 × I`. `I` 가 없거나 0 이하면 모른다.
    static func horizon(interval: Int64?) -> Int64? {
        guard let interval, interval > 0 else { return nil }
        return horizonIntervals * interval
    }
}

/// 사용량 창의 종류.
enum BorrowWindowKind: CaseIterable, Sendable, Hashable {
    case fiveHour
    case sevenDay

    var triggerWindow: BorrowTriggerWindow {
        switch self {
        case .fiveHour: return .fiveHour
        case .sevenDay: return .sevenDay
        }
    }
}

/// 창 종류마다의 문턱 한 벌.
struct BorrowThreshold: Sendable, Equatable {
    let fiveHour: Double
    let sevenDay: Double

    func value(_ kind: BorrowWindowKind) -> Double {
        switch kind {
        case .fiveHour: return fiveHour
        case .sevenDay: return sevenDay
        }
    }
}

/// 관측 나이 상한 안에서 아는 창. 세 값이 모두 있다.
struct BorrowKnownWindow: Sendable, Equatable {
    let utilization: Double
    let observedAtEpoch: Double
    let resetsAtEpoch: Double
}

/// 지켜보는 행을 한 번 읽은 표본. 아는 창만 담는다.
struct BorrowSample: Sendable, Equatable {
    let writtenAtEpoch: Int64
    let orgHash: String?
    let windows: [BorrowWindowKind: BorrowKnownWindow]
}

/// 한 발행에서 선 트리거. 창마다 그 창의 리셋 시각을 담는다.
struct BorrowTriggerOutcome: Sendable, Equatable {
    /// 아는 창이 단발 문턱 이상인 창.
    var saturated: [BorrowWindowKind: Double] = [:]
    /// 두 발행 확인이 선 창.
    var confirmed: [BorrowWindowKind: Double] = [:]

    static let none = BorrowTriggerOutcome()

    var isTriggered: Bool { !saturated.isEmpty || !confirmed.isEmpty }

    /// 트리거를 세운 창. 두 창이 함께 서면 리셋이 늦은 창이다. 리셋이 같으면 7일 창이다.
    var triggerWindow: BorrowTriggerWindow? {
        let resets = saturated.merging(confirmed) { max($0, $1) }
        var best: (kind: BorrowWindowKind, resets: Double)?
        for kind in BorrowWindowKind.allCases {
            guard let reset = resets[kind] else { continue }
            if let current = best, current.resets > reset { continue }
            best = (kind, reset)
        }
        return best?.kind.triggerWindow
    }
}

/// 지켜보는 행 하나의 트리거 이력. 메모리에만 있고 재시작에 사라진다.
///
/// 발행은 `written_at_epoch` 로만 식별한다. 한 발행은 한 번만 평가하고, 같은 발행을 다시 보면 그때의
/// 결과를 그대로 돌려준다 — 재평가가 아니라 기억이라, 잠금에 막혀 건너뛴 틱 뒤에도 같은 발행의
/// 트리거가 살아 있다.
struct BorrowTriggerHistory: Sendable, Equatable {
    /// 쥔 표본 A.
    private(set) var held: BorrowSample?
    /// 마지막으로 처리한 발행과 그 결과.
    private var processedWrittenAt: Int64?
    private var processedOutcome: BorrowTriggerOutcome = .none

    init() {}

    /// 이력을 지운다. 깨어남과 낡은 파일이 부른다.
    mutating func reset() {
        self = BorrowTriggerHistory()
    }

    /// 판독 하나를 이력에 먹이고 그 발행의 트리거를 돌려준다.
    ///
    /// - 파일을 못 읽었거나 낡았거나 `I` 를 모르면 이력을 지우고 트리거하지 않는다.
    /// - 이미 처리한 발행이면 그때의 결과다. 발행이 뒤로 가면 쥔 표본을 버리고 지금 표본을 새로 본다.
    /// - 지켜보는 행에 아는 창이 하나도 없으면 확인도 리셋도 하지 않는다.
    /// - 조직이 바뀌면 쥔 표본을 버린다.
    /// - 아는 표본은 트리거 여부와 무관하게 다음 A 가 된다.
    ///
    /// `confirm` 은 두 발행 확인의 문턱이다. 홈 트리거와 기증자 경보가 다르므로 기본값을 두지 않는다.
    mutating func observe(_ snapshot: BorrowUsageSnapshot?, row: BorrowUsageRow?, now: Int64,
                          confirm: BorrowThreshold) -> BorrowTriggerOutcome {
        guard let snapshot, let horizon = BorrowPolicy.freshHorizon(snapshot, now: now),
              let writtenAt = snapshot.writtenAtEpoch
        else {
            reset()
            return .none
        }
        if let processed = processedWrittenAt {
            if writtenAt == processed { return processedOutcome }
            if writtenAt < processed { held = nil }
        }
        processedWrittenAt = writtenAt
        processedOutcome = .none

        guard let row, let sample = BorrowPolicy.sample(row, writtenAt: writtenAt, now: now) else {
            return .none
        }
        if let previous = held, previous.orgHash != sample.orgHash { held = nil }

        var outcome = BorrowTriggerOutcome()
        for (kind, window) in sample.windows where window.utilization >= BorrowPolicyConfig.saturationThreshold {
            outcome.saturated[kind] = window.resetsAtEpoch
        }
        if let previous = held {
            for kind in BorrowWindowKind.allCases {
                guard let a = previous.windows[kind], let b = sample.windows[kind],
                      BorrowPolicy.confirms(a: a, b: b, previous: previous, current: sample, horizon: horizon,
                                            threshold: confirm.value(kind))
                else { continue }
                outcome.confirmed[kind] = b.resetsAtEpoch
            }
        }
        held = sample
        processedOutcome = outcome
        return outcome
    }
}

/// 살아 있는 대기 예약 하나가 겨냥하는 계정. 둘 다 없을 수 있다.
struct BorrowLiveWait: Sendable, Equatable {
    let account: String?
    let configDir: String?
}

/// 살아 있는 보호 기록 하나가 겨냥하는 계정 — 답을 기다리며 멈춘 무인 세션이 묶인 계정이다. 대기와 꼴이 같지만
/// 대기는 그룹을 후보에서 빼고 보호는 순위 맨 뒤로 밀 뿐이라 따로 둔다.
struct BorrowHaltHold: Sendable, Equatable {
    let account: String
    let configDir: String
}

/// 후보에서 빠진 계정의 사유. 계정마다 처음 걸린 검사 하나이며, 원시값이 감사 행에 그대로 실린다.
enum BorrowCandidateToken: String, Sendable, Equatable, CaseIterable {
    case notUnattended = "not_unattended"
    case reserved
    case refusedDwell = "refused_dwell"
    case windowUnknown = "window_unknown"
    case fiveHourFloor = "five_hour_floor"
    case sevenDayFloor = "seven_day_floor"
    case excludedGroup = "excluded_group"
    case leaseWait = "lease_wait"
    case leaseGrantYoung = "lease_grant_young"
    case leaseMemberBusy = "lease_member_busy"
    case leaseRunner = "lease_runner"
    case leaseTableUndecidable = "lease_table_undecidable"
    case censusLive = "census_live"
    case censusUndeterminable = "census_undeterminable"
}

/// 후보에서 뺄 그룹을 원인별로. `own` 은 cc 의 현재 조직 그룹과 홈 조직 그룹, `waited` 는 살아 있는
/// 대기가 지명한 그룹이다.
struct BorrowExcludedGroups: Sendable, Equatable {
    var own: Set<String> = []
    var waited: Set<String> = []

    /// 그룹이 빠지는 사유. 둘 다면 `own` 이 먼저다.
    func token(for group: String) -> BorrowCandidateToken? {
        if own.contains(group) { return .excludedGroup }
        if waited.contains(group) { return .leaseWait }
        return nil
    }
}

/// 거른 결과 — 순위 목록과, 걸린 계정마다의 토큰.
struct BorrowCandidateScreen: Sendable, Equatable {
    let ranked: [InventoryAccount]
    let tokens: [String: BorrowCandidateToken]
}

/// 후보 선택의 결과. `chosen` 이 없으면 모든 인벤토리 계정이 토큰을 갖는다. `censusCauses` 는 센서스
/// 판정불가 원인의 이름을 정렬하고 중복을 뺀 것이다. `toleratedHolders` 는 2단이나 공유 단에서 골랐을 때만
/// 값이 있다. 2단은 센서스가 idle 로 확인한 `grant` 보유 구성원(계정 id 와 인벤토리 디렉터리), 공유 단은 임대가
/// `free` 면 빈 목록이고 `agedGrants` 면 분류 때의 구성원이다. `share` 는 공유 단에서 골랐을 때만 참이다.
struct BorrowCandidateSelection: Sendable, Equatable {
    let chosen: InventoryAccount?
    let tokens: [String: BorrowCandidateToken]
    let censusCauses: [String]
    var toleratedHolders: [BorrowGroupMember]? = nil
    var share = false
}

/// 계정 하나의 마지막 성공 관측과 그 계정의 조직 해시. 홈 생존 판정의 입력이다.
struct BorrowHomeObservation: Sendable, Equatable {
    /// 그 계정 디렉터리의 조직 해시. 모르면 `nil`.
    let orgHash: String?
    let success: UsageCollectionSuccess
}

/// 차용 중 홈의 실시간 창. 모르면 `nil`.
struct BorrowHomeLive: Sendable, Equatable {
    let fiveHour: Double?
    let sevenDay: Double?

    static let unknown = BorrowHomeLive(fiveHour: nil, sevenDay: nil)

    func utilization(_ kind: BorrowWindowKind) -> Double? {
        switch kind {
        case .fiveHour: return fiveHour
        case .sevenDay: return sevenDay
        }
    }
}

/// 반환의 세 조건.
struct BorrowReturnConditions: Sendable, Equatable {
    /// 기록된 트리거 창의 리셋이 지났다. 리셋을 따질 창이 없는 트리거(`manual`·`rejected`)이거나 기록된 트리거
    /// 창의 리셋을 모르면 참이고, 그때 반환은 (2) 와 (3) 이 정한다.
    let resetPassed: Bool
    /// 트리거 창의 실시간 홈 사용률이 반환 하한 미만이다. 트리거 창이 없거나 실시간 값을 모르면 거짓이다.
    let homeRecovered: Bool
    /// (2) 홈이 하한 아래다.
    let homeBelow: Bool
    /// (3) 차용 뒤 체류가 지났다.
    let dwellMet: Bool

    /// (1) 트리거 창이 풀렸다 — 기록된 리셋이 지났거나, 그 전이라도 홈 사용률이 회복됐다.
    var windowCleared: Bool { resetPassed || homeRecovered }
    var isMet: Bool { windowCleared && homeBelow && dwellMet }
    /// 체류를 뺀 (1)·(2).
    var metExceptDwell: Bool { windowCleared && homeBelow }
    /// 기록된 리셋 전인데 홈 사용률로 (1) 이 섰다.
    var clearedByUsageOnly: Bool { !resetPassed && homeRecovered }
}

/// `borrowed/steady` 한 틱의 판단.
enum BorrowSteadyDecision: Sendable, Equatable {
    case hold
    case unborrow
    /// 체인 표지를 세우고 반환한다.
    case chainUnborrow
}

/// `borrowed/steady` 한 틱에 선 강제와 그 원인. 비었으면 강제가 서지 않았다.
struct BorrowForcing: Sendable, Equatable {
    /// 강제 원인. 선언 순서가 감사 행 `forcing_causes` 의 순서다.
    enum Cause: String, CaseIterable, Sendable {
        /// 기증자 포화 경보(체류 무관).
        case saturated
        /// 체류를 채운 뒤의 기증자 두 발행 확인 경보.
        case confirmed
        /// 체류를 채운 뒤 기증자 그룹을 지명한 살아 있는 대기.
        case wait
        /// 기증자 그룹을 겨냥한 살아 있는 시각 고정(체류 무관).
        case pin
    }

    let causes: Set<Cause>

    init(_ causes: Set<Cause> = []) {
        self.causes = causes
    }

    var isEmpty: Bool { causes.isEmpty }

    /// 체류 전에 트리거 창 풀림·홈 하한 미만만으로 반환해도 되는 강제인가 — `pin` 말고 다른 원인이 하나라도 있다.
    /// 고정만 선 강제는 체인 이동만 일으킨다.
    var permitsEarlyReturn: Bool { !causes.subtracting([.pin]).isEmpty }

    /// 선언 순서로 늘어놓은 원인.
    var orderedCauses: [Cause] { Cause.allCases.filter { causes.contains($0) } }
}

/// steady 가 낸 반환 제출의 사유. 감사 행 `return_reason` 의 값이다.
enum BorrowReturnReason: String, Sendable, Equatable {
    /// 세 조건(트리거 창 풀림·홈 하한 미만·체류)이 섰다.
    case conditions
    /// 이른 반환을 여는 강제가 트리거 창 풀림·홈 하한 미만만으로 반환했다.
    case forced
    /// 체인 반환.
    case chain
}

/// 새 차용의 체류 기준점.
enum BorrowDwellBasis: Sendable, Equatable {
    /// 기록이 없다. 기준점이 없으므로 기다리지 않는다.
    case noRecord
    /// `none` 기록이 이 시각에 쓰였다.
    case none(writtenAtEpoch: Int64)
}

/// 차용 정책. 해석된 판독 위의 순수 계산이고 I/O 가 없다.
enum BorrowPolicy {
    // MARK: - 신선도와 앎

    /// 파일이 신선하면 그 지평 `3 × I`. 낡았거나 `I`·`W` 를 모르면 `nil`.
    static func freshHorizon(_ snapshot: BorrowUsageSnapshot, now: Int64) -> Int64? {
        guard let writtenAt = snapshot.writtenAtEpoch,
              let horizon = BorrowPolicyConfig.horizon(interval: snapshot.publishIntervalSeconds),
              now - writtenAt <= horizon
        else { return nil }
        return horizon
    }

    /// 사용률이 있고, 관측이 창 앎의 나이 상한(`windowAgeSeconds`) 안이고, 리셋이 아직 오지 않은 창만 안다.
    /// 파일이 신선한지는 호출자가 `freshHorizon` 으로 먼저 본다.
    static func known(_ window: BorrowUsageWindow?, now: Int64) -> BorrowKnownWindow? {
        known(window, now: now, horizon: BorrowPolicyConfig.windowAgeSeconds)
    }

    /// 사용률이 있고, 관측이 `horizon` 초 안이고, 리셋이 아직 오지 않은 창만 안다. 리셋이 지난 창은 0 이
    /// 아니라 모름이다.
    static func known(_ window: BorrowUsageWindow?, now: Int64, horizon: Int64) -> BorrowKnownWindow? {
        guard let window, let utilization = window.utilization, let observed = window.observedAtEpoch,
              let resets = window.resetsAtEpoch,
              Double(now) - observed <= Double(horizon), resets > Double(now)
        else { return nil }
        return BorrowKnownWindow(utilization: utilization, observedAtEpoch: observed, resetsAtEpoch: resets)
    }

    /// 아는 창이 하나라도 있으면 표본이다. 5시간 한도 없는 행은 5시간 창을 표본에 넣지 않는다 — 그 행의
    /// 홈 확인과 기증자 경보는 주간 창만 본다.
    static func sample(_ row: BorrowUsageRow, writtenAt: Int64, now: Int64) -> BorrowSample? {
        var windows: [BorrowWindowKind: BorrowKnownWindow] = [:]
        for kind in BorrowWindowKind.allCases {
            if kind == .fiveHour && row.fiveHourUnlimited { continue }
            if let window = known(row.window(kind), now: now) { windows[kind] = window }
        }
        guard !windows.isEmpty else { return nil }
        return BorrowSample(writtenAtEpoch: writtenAt, orgHash: row.orgHash, windows: windows)
    }

    /// 두 발행 확인의 여섯 조건. `threshold` 는 지켜보는 행의 역할과 창 종류가 정한다.
    static func confirms(a: BorrowKnownWindow, b: BorrowKnownWindow, previous: BorrowSample, current: BorrowSample,
                         horizon: Int64, threshold: Double) -> Bool {
        guard a.utilization >= threshold,
              b.utilization >= threshold,
              current.writtenAtEpoch > previous.writtenAtEpoch,
              b.observedAtEpoch > a.observedAtEpoch,
              let orgA = previous.orgHash, let orgB = current.orgHash, orgA == orgB,
              abs(a.resetsAtEpoch - b.resetsAtEpoch) <= BorrowPolicyConfig.resetToleranceSeconds,
              current.writtenAtEpoch - previous.writtenAtEpoch <= horizon
        else { return false }
        return true
    }

    // MARK: - 후보

    /// 라우터의 그룹 키 — 조직 해시가 있으면 `org:<hash>`, 없으면 `acct:<id>`.
    static func groupKey(orgHash: String?, id: String) -> String {
        if let orgHash { return "org:" + orgHash }
        return "acct:" + id
    }

    /// 후보에서 뺄 그룹: 레인에 든 계정(`laneRow`)의 그룹, 홈 조직 그룹, 살아 있는 대기가 지명한 그룹.
    ///
    /// 대기가 지명한 그룹은 대기가 겨냥한 인벤토리 계정의 그룹이다. 그 계정의 행이 없으면 계정 단위다.
    static func excludedGroups(snapshot: BorrowUsageSnapshot, laneRow: BorrowUsageRow?, homeOrg: String?,
                               waits: [BorrowLiveWait], inventory: [InventoryAccount]) -> BorrowExcludedGroups {
        var groups = BorrowExcludedGroups()
        if let laneRow {
            groups.own.insert(groupKey(orgHash: laneRow.orgHash, id: laneRow.id ?? LaneID.cc.rawValue))
        }
        if let homeOrg { groups.own.insert(groupKey(orgHash: homeOrg, id: LaneID.cc.rawValue)) }
        for account in inventory where waits.contains(where: { targets($0, id: account.id, configDir: account.configDir) }) {
            groups.waited.insert(groupKey(orgHash: snapshot.row(id: account.id)?.orgHash, id: account.id))
        }
        return groups
    }

    /// 살아 있는 보호 기록이 겨냥하는 그룹. 대기가 그룹을 지명하는 방법과 같다 — 보호가 겨냥한(계정 id 나
    /// 디렉터리가 같은) 인벤토리 계정의 그룹이고, 그 계정의 행이 없으면 계정 단위다.
    static func heldGroups(holds: [BorrowHaltHold], inventory: [InventoryAccount],
                           snapshot: BorrowUsageSnapshot) -> Set<String> {
        var groups: Set<String> = []
        for account in inventory
        where holds.contains(where: { $0.account == account.id || $0.configDir == account.configDir }) {
            groups.insert(groupKey(orgHash: snapshot.row(id: account.id)?.orgHash, id: account.id))
        }
        return groups
    }

    /// 살아 있는 시각 고정 기록이 겨냥하는 그룹 — 고정이 겨냥한(계정 id 가 같은) 인벤토리 계정의 그룹이고, 그
    /// 계정의 행이 없으면 계정 단위다. 같은 조직의 다른 계정도 같은 그룹 키로 덮인다.
    static func pinnedGroups(pins: [BorrowVisualPin], inventory: [InventoryAccount],
                             snapshot: BorrowUsageSnapshot) -> Set<String> {
        var groups: Set<String> = []
        for account in inventory where pins.contains(where: { $0.account == account.id }) {
            groups.insert(groupKey(orgHash: snapshot.row(id: account.id)?.orgHash, id: account.id))
        }
        return groups
    }

    /// 그룹 키 하나를 겨냥한 살아 있는 고정의 런 id, 사전순이고 중복이 없다. 런 id 가 날짜로 시작하므로 첫째가
    /// 가장 먼저 시작한 런이다.
    static func pinRuns(pins: [BorrowVisualPin], inventory: [InventoryAccount], snapshot: BorrowUsageSnapshot,
                        group: String) -> [String] {
        var runs: Set<String> = []
        for pin in pins {
            guard let account = inventory.first(where: { $0.id == pin.account }),
                  groupKey(orgHash: snapshot.row(id: account.id)?.orgHash, id: account.id) == group
            else { continue }
            runs.insert(pin.runID)
        }
        return runs.sorted()
    }

    /// 대기가 이 계정을 겨냥하는가 — 계정 id 나 디렉터리가 같다.
    static func targets(_ wait: BorrowLiveWait, id: String, configDir: String) -> Bool {
        wait.account == id || wait.configDir == configDir
    }

    /// 대기가 기증자 그룹의 구성원을 겨냥하는가.
    static func waitNamesGroup(_ waits: [BorrowLiveWait], group: [BorrowGroupMember]) -> Bool {
        waits.contains { wait in group.contains { targets(wait, id: $0.id, configDir: $0.configDir) } }
    }

    /// 후보를 순위대로 거르고, 걸린 계정마다 처음 걸린 검사의 토큰을 단다. 잠금 아래 판정(`admit`)과
    /// 센서스는 비싸므로 여기서 하지 않는다 — `firstPassing` 이 이 순서대로 하나씩 평가한다.
    ///
    /// 검사 순서: 무인 켜짐, 예약 아님, 제외 id 아님, 두 창을 관측 나이 상한 안에서 앎, 5시간 하한 미만, 주간 하한
    /// 미만, 제외 그룹 아님. 파일이 신선하지 않으면 모든 계정이 창을 모른다.
    /// 순위는 `min(1 − u5, 1 − u7)` 이 큰 순, 같으면 id 순이다.
    ///
    /// 5시간 한도 없는 행은 주간 창만 관측 나이 상한 안에서 알면 되고(5시간 창이 없어도 후보에 남는다), 5시간 하한을
    /// 검사하지 않으며, 순위는 `1 − u7` 이다. 한도 여부를 모르는 행은 두 창을 모두 알아야 한다.
    static func screenCandidates(inventory: [InventoryAccount], snapshot: BorrowUsageSnapshot, now: Int64,
                                 excludedGroups: BorrowExcludedGroups, excludedIDs: Set<String>) -> BorrowCandidateScreen {
        var tokens: [String: BorrowCandidateToken] = [:]
        guard freshHorizon(snapshot, now: now) != nil else {
            for account in inventory where tokens[account.id] == nil { tokens[account.id] = .windowUnknown }
            return BorrowCandidateScreen(ranked: [], tokens: tokens)
        }
        var ranked: [(account: InventoryAccount, headroom: Double)] = []
        for account in inventory {
            let token: BorrowCandidateToken
            if account.unattended != .enabled {
                token = .notUnattended
            } else if account.interactiveReserved {
                token = .reserved
            } else if excludedIDs.contains(account.id) {
                token = .refusedDwell
            } else if let row = snapshot.row(id: account.id),
                      let seven = known(row.sevenDay, now: now),
                      row.fiveHourUnlimited || known(row.fiveHour, now: now) != nil {
                let five = row.fiveHourUnlimited ? nil : known(row.fiveHour, now: now)
                if let five, five.utilization >= BorrowPolicyConfig.candidateFloor.fiveHour {
                    token = .fiveHourFloor
                } else if seven.utilization >= BorrowPolicyConfig.candidateFloor.sevenDay {
                    token = .sevenDayFloor
                } else if let excluded = excludedGroups.token(for: groupKey(orgHash: row.orgHash, id: account.id)) {
                    token = excluded
                } else {
                    let headroom = five.map { min(1 - $0.utilization, 1 - seven.utilization) } ?? 1 - seven.utilization
                    ranked.append((account, headroom))
                    continue
                }
            } else {
                token = .windowUnknown
            }
            if tokens[account.id] == nil { tokens[account.id] = token }
        }
        ranked.sort { lhs, rhs in
            if lhs.headroom != rhs.headroom { return lhs.headroom > rhs.headroom }
            return lhs.account.id < rhs.account.id
        }
        return BorrowCandidateScreen(ranked: ranked.map(\.account), tokens: tokens)
    }

    /// 순위 목록을 두 단으로 훑어 처음으로 임대 분류와 센서스를 함께 통과한 후보. 센서스는 디렉터리를 받고
    /// `.idle` 만 통과한다 — `.live` 와 `.undeterminable` 은 뺀다.
    ///
    /// 1단은 그룹을 겨냥한 살아 있는 임대가 없고(`free`) 기증자 디렉터리가 idle 인 계정이다. 1단이 하나도
    /// 고르지 못했을 때만 2단을 같은 순위로 훑는다 — 살아 있는 임대가 모두 경계보다 먼저 쓰인 `grant`
    /// (`agedGrants`)이고, 그 `grant` 를 쥔 구성원마다 기록의 디렉터리가 그 계정의 인벤토리 디렉터리와 같고
    /// 그 디렉터리가 idle 이며, 기증자 디렉터리도 idle 인 계정이다. 판정은 순서대로 하나씩 하고 통과하면
    /// 멈추므로, 고른 계정 뒤 순위의 계정은 토큰을 얻지 않는다.
    ///
    /// `held` 가 참인 후보(멈춘 무인 세션이 묶인 그룹)는 두 단 모두의 뒤에 선다 — 보호받지 않는 후보를 1단과
    /// 2단으로 다 본 뒤에도 고르지 못했을 때만 보호받는 후보를 같은 두 단으로 본다. 빼지는 않으므로 보호받는
    /// 후보만 남아도 대화형 레인은 기증자를 얻는다. 두 쪽 모두 원래 순서를 지킨다.
    ///
    /// 두 쪽 모두 1단·2단에서 고르지 못했을 때만 3단(공유 단)을 같은 순서로 본다 — 보호받지 않는 쪽, 이어
    /// 보호받는 쪽이다. 기증자 디렉터리가 `live` 이고 임대가 `free` 거나 `agedGrants` 인 계정을 고르며, 기증자
    /// 슬롯을 비우지 않는 공유 차용이 된다. 1단·2단은 이 단과 무관하게 지금과 같다.
    ///
    /// `pinned` 가 참인 후보(살아 있는 런의 시각 발행이 고정한 그룹)는 보호 여부와 무관하게 그 모두의 뒤에 선다 —
    /// 보통 후보와 보호받는 후보를 1단·2단, 이어 공유 단까지 다 본 뒤에도 고르지 못했을 때만 고정 후보를 1단·2단,
    /// 이어 공유 단으로 본다. 고정 후보의 공유 차용도 기증자 그룹을 대화형 레인의 그룹으로 만들기 때문이다. 빼지는
    /// 않으므로 고정 후보만 남아도 대화형 레인은 기증자를 얻는다.
    static func firstPassing(_ screen: BorrowCandidateScreen, inventory: [InventoryAccount],
                             lease: (InventoryAccount) -> RouterLeaseClassification,
                             census: (String) -> DirLiveness,
                             held: (InventoryAccount) -> Bool = { _ in false },
                             pinned: (InventoryAccount) -> Bool = { _ in false }) -> BorrowCandidateSelection {
        var tokens = screen.tokens
        var causes: Set<String> = []
        /// 디렉터리가 idle 이면 참. 아니면 계정에 센서스 토큰을 단다.
        func idle(_ configDir: String, account: InventoryAccount) -> Bool {
            switch census(configDir) {
            case .idle:
                return true
            case .live:
                tokens[account.id] = .censusLive
            case .undeterminable(_, _, let reasons):
                tokens[account.id] = .censusUndeterminable
                causes.formUnion(censusCauses(reasons))
            }
            return false
        }
        /// 한 쪽의 후보를 1단, 이어 2단으로 훑는다. 고르지 못하면 `nil` 이고 토큰과 원인은 누적된다.
        func tiers(_ ranked: [InventoryAccount]) -> BorrowCandidateSelection? {
            var aged: [(account: InventoryAccount, members: [BorrowGroupMember])] = []
            for account in ranked {
                switch lease(account) {
                case .free:
                    if idle(account.configDir, account: account) {
                        return BorrowCandidateSelection(chosen: account, tokens: tokens, censusCauses: causes.sorted())
                    }
                case .agedGrants(let members):
                    aged.append((account, members))
                case .youngGrant:
                    tokens[account.id] = .leaseGrantYoung
                case .liveWait:
                    tokens[account.id] = .leaseWait
                case .runnerHeld:
                    tokens[account.id] = .leaseRunner
                case .undecidable:
                    tokens[account.id] = .leaseTableUndecidable
                }
            }
            for (account, members) in aged {
                guard let holders = idleHolders(members, inventory: inventory, census: census) else {
                    tokens[account.id] = .leaseMemberBusy
                    continue
                }
                if idle(account.configDir, account: account) {
                    return BorrowCandidateSelection(chosen: account, tokens: tokens, censusCauses: causes.sorted(),
                                                    toleratedHolders: holders)
                }
            }
            return nil
        }
        /// 한 쪽의 후보를 공유 단으로 훑는다 — 임대가 `free` 거나 `agedGrants` 이고 기증자 디렉터리가 `live` 인
        /// 첫 계정이다. 그 밖의 임대 분류는 두 단에서 단 토큰을 그대로 두고 빠진다.
        func share(_ ranked: [InventoryAccount]) -> BorrowCandidateSelection? {
            for account in ranked {
                let holders: [BorrowGroupMember]
                switch lease(account) {
                case .free: holders = []
                case .agedGrants(let members): holders = members
                case .youngGrant, .liveWait, .runnerHeld, .undecidable: continue
                }
                switch census(account.configDir) {
                case .live:
                    return BorrowCandidateSelection(chosen: account, tokens: tokens, censusCauses: causes.sorted(),
                                                    toleratedHolders: holders, share: true)
                case .idle:
                    continue
                case .undeterminable(_, _, let reasons):
                    tokens[account.id] = .censusUndeterminable
                    causes.formUnion(censusCauses(reasons))
                }
            }
            return nil
        }
        let open = screen.ranked.filter { !held($0) && !pinned($0) }
        let guarded = screen.ranked.filter { held($0) && !pinned($0) }
        let fixed = screen.ranked.filter(pinned)
        if let chosen = tiers(open) ?? tiers(guarded) ?? share(open) ?? share(guarded)
            ?? tiers(fixed) ?? share(fixed) {
            return chosen
        }
        return BorrowCandidateSelection(chosen: nil, tokens: tokens, censusCauses: causes.sorted())
    }

    /// `grant` 를 쥔 구성원마다 인벤토리 디렉터리로 옮긴 짝. 어느 구성원이든 인벤토리에 없거나, 기록의
    /// 디렉터리가 인벤토리 디렉터리와 다르거나, 그 디렉터리가 idle 이 아니면 `nil` 이다 — 센서스한 적 없는
    /// 디렉터리의 `grant` 는 견디지 않는다.
    private static func idleHolders(_ members: [BorrowGroupMember], inventory: [InventoryAccount],
                                    census: (String) -> DirLiveness) -> [BorrowGroupMember]? {
        var holders: [BorrowGroupMember] = []
        for member in members {
            guard let account = inventory.first(where: { $0.id == member.id }), !member.configDir.isEmpty,
                  LeaseDirectoryMatch.isSameDirectory(member.configDir, URL(fileURLWithPath: account.configDir))
            else { return nil }
            switch census(account.configDir) {
            case .idle:
                holders.append(BorrowGroupMember(id: account.id, configDir: account.configDir))
            case .live, .undeterminable:
                return nil
            }
        }
        return holders
    }

    /// 센서스 판정불가 원인의 이름. pid·이미지 이름·errno 는 싣지 않는다. 원인이 없으면 센서스를 쓸 수
    /// 없었다는 이름 하나다.
    static func censusCauses(_ reasons: [UndeterminedReason]) -> [String] {
        guard !reasons.isEmpty else { return ["census_unavailable"] }
        return reasons.map { reason in
            switch reason {
            case .processTableUnreadable: return "process_table_unreadable"
            case .process(let process): return causeName(process.cause)
            case .queryNotAbsolute: return "query_not_absolute"
            case .queryNonexistent: return "query_nonexistent"
            case .queryUnresolvable: return "query_unresolvable"
            }
        }
    }

    private static func causeName(_ cause: UndeterminedCause) -> String {
        switch cause {
        case .exitedDuringRead: return "exited_during_read"
        case .kernelEntryUnreadable: return "kernel_entry_unreadable"
        case .identityUnreadable: return "identity_unreadable"
        case .environmentDenied: return "environment_denied"
        case .argumentsDenied: return "arguments_denied"
        case .argumentAreaUnreadable: return "argument_area_unreadable"
        case .environmentHidden: return "environment_hidden"
        case .argumentAreaMalformed: return "argument_area_malformed"
        case .relativeConfigDir: return "relative_config_dir"
        case .conflictingDuplicate: return "conflicting_duplicate"
        case .undecodableValue: return "undecodable_value"
        case .resolutionFailed: return "resolution_failed"
        }
    }

    /// 지켜보는 행. 기록이 없거나 `none` 이면 레인에 든 계정의 행(`laneRow`), `borrowed` 면 인벤토리 id 로 찾은
    /// 기증자 행이다. 차용 중 cc 행은 경보 입력이 아니다. 그 밖의 단계에서는 지켜보는 행이 없다.
    static func watchedRow(_ snapshot: BorrowUsageSnapshot, record: BorrowRecord?,
                           laneRow: BorrowUsageRow?) -> BorrowUsageRow? {
        guard let record else { return laneRow }
        switch record.phase {
        case .none: return laneRow
        case .borrowed: return record.donor.flatMap { snapshot.row(id: $0.id) }
        case .intent, .returning: return nil
        }
    }

    // MARK: - 반환

    /// 홈 실시간 창. 조직이 홈과 같은 계정들의 수집 상태 파일 마지막 성공 관측 가운데, 생존 한계 안에서 관측된
    /// 가장 최근 것을 쓴다. 홈 조직을 모르거나 그런 관측이 없으면 모른다. 리셋이 지난 창과 응답이 보고하지
    /// 않은 창도 모른다. 차용 중에도 홈 조직의 최신 관측이 있으면 그 값을 쓴다.
    static func homeLive(observations: [BorrowHomeObservation], homeOrg: String?, now: Int64) -> BorrowHomeLive {
        guard let homeOrg else { return .unknown }
        var best: UsageCollectionSuccess?
        for observation in observations where observation.orgHash == homeOrg {
            let success = observation.success
            guard Double(now - success.observedAtEpoch) <= BorrowPolicyConfig.homeLiveSeconds else { continue }
            if let current = best, current.observedAtEpoch >= success.observedAtEpoch { continue }
            best = success
        }
        guard let success = best else { return .unknown }
        func live(_ window: UsageCollectionWindow?) -> Double? {
            guard let window, window.utilization.isFinite else { return nil }
            if let reset = window.resetsAtEpoch, reset <= now { return nil }
            return window.utilization
        }
        return BorrowHomeLive(fiveHour: live(success.fiveHour), sevenDay: live(success.sevenDay))
    }

    /// 반환의 세 조건 — 트리거 창이 풀림, 홈이 하한 미만, 체류 충족.
    ///
    /// 트리거 창은 기록된 리셋이 지났거나, 그 전이라도 그 창의 실시간 홈 사용률이 하한 미만이면 풀린다. 리셋
    /// 시각은 그대로인데 사용률만 비는 일이 있기 때문이다. 실시간 값을 모르면 기록된 사용률로 대신하지 않고
    /// 기록된 리셋을 기다린다.
    ///
    /// 홈 하한은 창마다 본다. 실시간 창을 알면 그 값이 하한 미만이어야 하고, 모르면 기록된 그 창이
    /// 하한 미만이었거나 그 창의 리셋이 지났을 때 선다. 트리거 창이 `manual`·`rejected` 이거나 없거나,
    /// 기록된 트리거 창의 리셋을 모르면 따질 리셋이 없으므로 리셋 조건은 선 것으로 보고, 홈 하한은 같은
    /// 창별 규칙으로 본다 — 홈의 최신 사용률이 보이면 기록된 값보다 그 값이 앞선다.
    ///
    /// 홈이 5시간 한도 없음으로 기록된 차용은 홈 하한을 주간 창만으로 본다. 트리거 창이 `fiveHour` 여도(체인
    /// 차용이 이전 기록의 트리거 창을 넘긴 경우) 트리거 창의 리셋과 사용률은 주간 창으로 본다.
    static func returnConditions(record: BorrowRecord, live: BorrowHomeLive, now: Int64) -> BorrowReturnConditions {
        let dwellMet = now - record.sinceEpoch >= BorrowPolicyConfig.dwellSeconds
        let axes: [BorrowWindowKind] = record.homeFiveHourUnlimited ? [.sevenDay] : BorrowWindowKind.allCases
        let kind: BorrowWindowKind?
        if record.triggerWindow == .fiveHour {
            kind = record.homeFiveHourUnlimited ? .sevenDay : .fiveHour
        } else if record.triggerWindow == .sevenDay {
            kind = .sevenDay
        } else {
            kind = nil
        }
        let homeBelow = axes.allSatisfy { kind in
            let floor = BorrowPolicyConfig.returnFloor.value(kind)
            if let utilization = live.utilization(kind) { return utilization < floor }
            let recorded = reading(record.homeWindows, kind)
            if let bp = recorded.utilizationBP, Double(bp) / 10_000 < floor { return true }
            if let resets = recorded.resetsAtEpoch, resets <= now { return true }
            return false
        }
        var homeRecovered = false
        if let kind, let utilization = live.utilization(kind) {
            homeRecovered = utilization < BorrowPolicyConfig.returnFloor.value(kind)
        }
        guard let kind, let resets = reading(record.homeWindows, kind).resetsAtEpoch else {
            return BorrowReturnConditions(resetPassed: true, homeRecovered: homeRecovered, homeBelow: homeBelow,
                                          dwellMet: dwellMet)
        }
        return BorrowReturnConditions(resetPassed: resets <= now, homeRecovered: homeRecovered, homeBelow: homeBelow,
                                      dwellMet: dwellMet)
    }

    private static func reading(_ windows: BorrowHomeWindows, _ kind: BorrowWindowKind) -> BorrowWindowReading {
        switch kind {
        case .fiveHour: return windows.fiveHour
        case .sevenDay: return windows.sevenDay
        }
    }

    /// 강제 조건과 그 원인 — 기증자 단발(`saturated`, 체류 무관), 기증자의 두 발행 확인과 체류(`confirmed`),
    /// 기증자 그룹을 지명한 살아 있는 대기와 체류(`wait`), 기증자 그룹을 겨냥한 살아 있는 시각 고정(`pin`, 체류
    /// 무관). 고정은 체인 이동만 일으키고 이른 반환은 열지 않는다(`BorrowForcing.permitsEarlyReturn`).
    static func forcing(alarm: BorrowTriggerOutcome, waitNamesDonorGroup: Bool, pinNamesDonorGroup: Bool,
                        dwellMet: Bool) -> BorrowForcing {
        var causes: Set<BorrowForcing.Cause> = []
        if !alarm.saturated.isEmpty { causes.insert(.saturated) }
        if dwellMet && !alarm.confirmed.isEmpty { causes.insert(.confirmed) }
        if dwellMet && waitNamesDonorGroup { causes.insert(.wait) }
        if pinNamesDonorGroup { causes.insert(.pin) }
        return BorrowForcing(causes)
    }

    /// 경보만으로 체인이 강제되는가 — 기증자 포화는 즉시, 두 발행 확인 경보는 체류를 채운 뒤. 강제 판정과
    /// 고정 기증자의 체인 탐색이 같은 경보 정의를 여기서 읽는다.
    static func alarmForcing(alarm: BorrowTriggerOutcome, dwellMet: Bool) -> Bool {
        !alarm.saturated.isEmpty || (dwellMet && !alarm.confirmed.isEmpty)
    }

    /// `borrowed/steady` 의 판단 순서. 세 조건이 서면 반환, 강제가 없으면 유지, 이른 반환을 여는 강제에서 트리거
    /// 창 풀림·홈 하한 미만이 서면 반환, 그 밖에는 체인 후보가 있으면 체인 반환이다. 고정만 선 강제는 그 두 조건이
    /// 서 있어도 체인 이동만 묻는다. `chainAvailable` 은 플래그·인터록이 열리고 후보가 있는지이며, 후보 평가가
    /// 비싸므로 필요할 때만 부른다.
    static func steadyDecision(conditions: BorrowReturnConditions, forcing: BorrowForcing,
                               chainAvailable: () -> Bool) -> BorrowSteadyDecision {
        if conditions.isMet { return .unborrow }
        guard !forcing.isEmpty else { return .hold }
        if forcing.permitsEarlyReturn, conditions.metExceptDwell { return .unborrow }
        return chainAvailable() ? .chainUnborrow : .hold
    }

    /// steady 판단의 반환 사유. 세 조건에서 온 반환은 `conditions`, 그 밖의 반환은 강제가 연 `forced`, 체인
    /// 반환은 `chain` 이고, 유지에는 사유가 없다.
    static func returnReason(decision: BorrowSteadyDecision,
                             conditions: BorrowReturnConditions) -> BorrowReturnReason? {
        switch decision {
        case .unborrow: return conditions.isMet ? .conditions : .forced
        case .chainUnborrow: return .chain
        case .hold: return nil
        }
    }

    // MARK: - 차용

    /// 새 차용을 원하는가. 후보가 있는지는 호출자가 따로 본다.
    ///
    /// 플래그·인터록이 열리고, 살아 있는 체인 표지가 있거나 cc 트리거가 서고 재차용 체류가 지났을 때다.
    /// cc 의 아는 창이 단발 문턱 이상이면 체류를 건너뛴다. 체인 표지 아래에는 체류를 적용하지 않는다.
    static func wantsBorrow(gateOpen: Bool, chainMarker: Bool, trigger: BorrowTriggerOutcome,
                            basis: BorrowDwellBasis, now: Int64) -> Bool {
        guard gateOpen else { return false }
        if chainMarker { return true }
        guard trigger.isTriggered else { return false }
        if !trigger.saturated.isEmpty { return true }
        switch basis {
        case .noRecord: return true
        case .none(let writtenAt): return now - writtenAt >= BorrowPolicyConfig.dwellSeconds
        }
    }

    /// 판독의 창을 기록의 창 하나로. 파일이 신선하지 않거나(`fresh` 가 거짓) 모르는 창은 `.unknown` 이다.
    static func reading(_ window: BorrowUsageWindow?, now: Int64, fresh: Bool) -> BorrowWindowReading {
        guard fresh, let known = known(window, now: now) else { return .unknown }
        return BorrowWindowReading(utilizationBP: Int64((known.utilization * 10_000).rounded()),
                                   resetsAtEpoch: Int64(known.resetsAtEpoch.rounded(.down)))
    }

    /// `.borrow` 의 기증자 인자. `homeWindows` 는 같은 판독에서 레인에 든 계정의 행(`laneRow`) 두 창이다. 경계와
    /// 구성원 집합은 2단·공유 단 기증자와 공유를 허용한 수동 경로가 묵은 `grant` 그룹에 낸 기증자만 싣는다 — 1단과
    /// 공유를 허용하지 않은 수동 경로는 기본값이라 살아 있는 임대 하나로 입장이 거부된다. `share` 는 공유 단 기증자와 그 수동 경로
    /// 기증자만 참이다. `homeFiveHourUnlimited` 는 그 행이 5시간 한도 없음인지다.
    static func donor(_ account: InventoryAccount, triggerWindow: BorrowTriggerWindow, snapshot: BorrowUsageSnapshot,
                      laneRow: BorrowUsageRow?, now: Int64, toleratingGrantsWrittenBy bound: Int64? = nil,
                      toleratedGrantHolders holders: [BorrowGroupMember] = [], share: Bool = false) -> BorrowDonor {
        let fresh = freshHorizon(snapshot, now: now) != nil
        let home = BorrowHomeWindows(fiveHour: reading(laneRow?.fiveHour, now: now, fresh: fresh),
                                     sevenDay: reading(laneRow?.sevenDay, now: now, fresh: fresh))
        return BorrowDonor(id: account.id, configDir: account.configDir, triggerWindow: triggerWindow,
                           homeWindows: home, toleratedGrantsWrittenBy: bound, toleratedGrantHolders: holders,
                           share: share, homeFiveHourUnlimited: laneRow?.fiveHourUnlimited ?? false)
    }

    // MARK: - 증인

    /// 반환의 마지막 단계를 끝내도 되는가 — 파일이 신선하고, 그 발행이 단계 도장보다 엄격히 나중이다.
    ///
    /// 행의 조직은 보지 않는다. 행에는 그 계정 자신의 조직이 실리므로 레인에 든 자격을 말해 주지 않고, 위치를
    /// 정하지 못한 계정은 조직이 비어 있다. 레인에 홈 자격이 돌아왔다는 것은 앞 단계의 계보 확인이 정한다.
    ///
    /// 조정자의 증인과 컨트롤러의 사전 거름이 이 함수 하나를 부른다 — 둘이 어긋나면 매 틱이 발행 실패가 된다.
    static func publishWitnessed(usage: BorrowUsageSnapshot?, recordWrittenAt: Int64, now: Int64) -> Bool {
        guard let usage, freshHorizon(usage, now: now) != nil, let writtenAt = usage.writtenAtEpoch
        else { return false }
        return writtenAt > recordWrittenAt
    }
}

/// 새 차용과 체인을 허락하는 조건.
enum BorrowInterlock {
    /// 플래그가 켜지고, 인벤토리에 id `cc` 행이 정확히 하나이고, 그 행이 예약이며 무인 꺼짐일 때 열린다.
    /// 인벤토리를 읽지 못했으면(`nil`) 닫힌다.
    static func evaluate(enabled: Bool, inventory: [InventoryAccount]?) -> Bool {
        guard enabled, let inventory else { return false }
        let rows = inventory.filter { $0.id == LaneID.cc.rawValue }
        guard rows.count == 1, let cc = rows.first else { return false }
        return cc.interactiveReserved && cc.unattended == .disabled
    }
}
