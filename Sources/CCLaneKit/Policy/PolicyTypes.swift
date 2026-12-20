import Foundation

// 대화형 스왑 정책의 사실 묶음과 결정 타입.
//
// 이 디렉터리는 순수하다 — 입출력도 시계도 없다. 시각은 모두 호출자가 값으로 넘기고, 사용량은
// 날것 epoch 째로 받아 여기서 신선도 규칙을 다시 적용한다. 판독기가 이미 판정한 값을 받으면
// 정책은 판독기가 쓴 시계를 믿어야 하고, 그 시계가 잠을 건넌 것인지 알 길이 없다.

// MARK: - 사용량

/// 사용량 창의 종류. 원시값은 사용량 파일의 키다.
enum UsageWindowKind: String, Sendable, Hashable, CaseIterable {
    case fiveHour = "five_hour"
    case sevenDay = "seven_day"

    /// 창 길이(초). 리셋 시각을 모를 때 「한 창에 한 번」의 미끄럼 주기로 쓴다.
    var lengthSeconds: Int64 {
        switch self {
        case .fiveHour: return 5 * 3600
        case .sevenDay: return 7 * 86400
        }
    }
}

/// 창 하나를 왜 모르는가. 판정은 전부 `unknown` 한 갈래로 모이고 이 값은 감사·진단용이다.
enum UsageUnknown: String, Sendable, Equatable {
    case fileUnavailable = "file_unavailable"
    case fileOversize = "file_oversize"
    case parseFailed = "parse_failed"
    case schemaMismatch = "schema_mismatch"
    case envelopeMalformed = "envelope_malformed"
    /// `now - written_at_epoch > 3 × publish_interval_s`.
    case fileStale = "file_stale"
    /// `written_at_epoch` 가 허용 오차보다 미래다.
    case fileFromFuture = "file_from_future"
    /// 마지막 깨어남 뒤에 쓰인 파일을 아직 읽지 않았다.
    case writtenBeforeWake = "written_before_wake"
    case accountAbsent = "account_absent"
    case windowAbsent = "window_absent"
    case windowMalformed = "window_malformed"
    /// 계약이 TTL 을 정하지 않은 출처다.
    case sourceWithoutTTL = "source_without_ttl"
    /// 창이 출처의 TTL 을 넘었다.
    case windowStale = "window_stale"
    /// `observed_at_epoch` 가 허용 오차보다 미래다.
    case observedInFuture = "observed_in_future"
}

/// 판정된 창 하나.
///
/// **숫자 접근자를 두지 않는다.** 사용률을 꺼내는 길은 `.known` 패턴 매치뿐이라, 모르는 창을
/// 0 으로 접어 「여유 있음」으로 읽는 코드는 쓸 수 없다.
enum WindowUsage: Sendable, Equatable {
    case known(utilization: Double, resetsAt: Double?)
    /// 리셋이 지났다. 모름이 아니라 유리하게 굴렀음이 알려진 상태다.
    case resetElapsed
    case unknown(UsageUnknown)
}

/// 파일에서 읽은 창 하나의 날것 관측. 사용률은 판정(`UsageRules`)을 거쳐서만 밖으로 나간다.
struct WindowObservation: Sendable, Equatable {
    fileprivate let utilization: Double
    let resetsAtEpoch: Double?
    let observedAtEpoch: Double?
    let source: String?

    init(utilization: Double, resetsAtEpoch: Double?, observedAtEpoch: Double?, source: String?) {
        self.utilization = utilization
        self.resetsAtEpoch = resetsAtEpoch
        self.observedAtEpoch = observedAtEpoch
        self.source = source
    }
}

/// 계정 행의 창 자리 하나.
enum WindowFacts: Sendable, Equatable {
    case absent
    case malformed
    case observed(WindowObservation)
}

/// 사용량 파일의 계정 행 하나. 값은 해독만 했고 판정하지 않았다.
struct AccountUsageFacts: Sendable, Equatable {
    let id: String
    let configDir: String?
    let orgHash: String?
    let login: String?
    let status: String?
    let exhaustedUntilEpoch: Double?
    let fiveHour: WindowFacts
    let sevenDay: WindowFacts
    /// `five_hour_limit.state` 가 `unlimited` 인가. 참인 계정은 교체 정책이 주간 창만 본다.
    let fiveHourUnlimited: Bool

    init(id: String, configDir: String?, orgHash: String?, login: String?, status: String?,
         exhaustedUntilEpoch: Double?, fiveHour: WindowFacts, sevenDay: WindowFacts,
         fiveHourUnlimited: Bool = false) {
        self.id = id
        self.configDir = configDir
        self.orgHash = orgHash
        self.login = login
        self.status = status
        self.exhaustedUntilEpoch = exhaustedUntilEpoch
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
        self.fiveHourUnlimited = fiveHourUnlimited
    }

    func window(_ kind: UsageWindowKind) -> WindowFacts {
        switch kind {
        case .fiveHour: return fiveHour
        case .sevenDay: return sevenDay
        }
    }
}

/// 사용량 파일 한 번 판독의 날것 결과.
enum UsageFileFacts: Sendable, Equatable {
    /// 파일 전체를 쓸 수 없다. 모든 창이 이 이유로 모름이다.
    case unusable(UsageUnknown)
    case present(writtenAtEpoch: Double, publishIntervalSeconds: Double, accounts: [AccountUsageFacts])

    /// id 로 행을 찾는다. 같은 id 가 둘이면 뒤의 것이 이긴다(앱 판독기와 같다).
    func account(id: String) -> AccountUsageFacts? {
        guard case .present(_, _, let accounts) = self else { return nil }
        return accounts.last { $0.id == id }
    }

    /// `config_dir` 로 행을 찾는다. 레인 루트 행은 그 디렉터리의 인벤토리 계정을 보고하며, 레인에 다른 계정이 묶인
    /// 동안에는 레인에 든 계정의 행이 아니다.
    func account(configDir: String) -> AccountUsageFacts? {
        guard case .present(_, _, let accounts) = self else { return nil }
        return accounts.last { $0.configDir == configDir }
    }
}

/// 사용량 신선도 규칙. 앱 판독기와 같은 두 규칙(출처 TTL, 발행 주기의 배수)에 Kit 만의 두
/// 규칙(깨어남, 미래 날짜)을 더한다.
enum UsageRules {
    static let schema = "cc-lane-usage v1"
    /// 출처별 창 TTL(초). 여기 없는 출처는 모름이다.
    static let sourceTTL: [String: Double] = ["oauth-usage": 1800]
    /// 파일 신선도 배수.
    static let staleMultiplier: Double = 3
    /// 이만큼 넘게 미래로 찍힌 시각은 모름이다.
    static let futureTolerance: Double = 60

    /// 파일 전체를 모름으로 만드는 이유. `nil` 이면 판정은 창 단위다.
    static func fileFailure(_ file: UsageFileFacts, now: Double, wakeEpoch: Double) -> UsageUnknown? {
        switch file {
        case .unusable(let reason):
            return reason
        case .present(let writtenAt, let interval, _):
            if now - writtenAt > staleMultiplier * interval { return .fileStale }
            if writtenAt - now > futureTolerance { return .fileFromFuture }
            if writtenAt <= wakeEpoch { return .writtenBeforeWake }
            return nil
        }
    }

    /// 창 하나의 판정. 순서가 계약이다 — 리셋이 지났다는 사실은 창이 낡았어도 알려진 사실이므로
    /// TTL 보다 먼저 본다.
    static func classify(_ window: WindowFacts, now: Double) -> WindowUsage {
        switch window {
        case .absent:
            return .unknown(.windowAbsent)
        case .malformed:
            return .unknown(.windowMalformed)
        case .observed(let observation):
            if let resetsAt = observation.resetsAtEpoch, now >= resetsAt { return .resetElapsed }
            guard let source = observation.source, let ttl = sourceTTL[source] else {
                return .unknown(.sourceWithoutTTL)
            }
            guard let observedAt = observation.observedAtEpoch else { return .unknown(.windowMalformed) }
            if observedAt - now > futureTolerance { return .unknown(.observedInFuture) }
            if now - observedAt > ttl { return .unknown(.windowStale) }
            return .known(utilization: observation.utilization, resetsAt: observation.resetsAtEpoch)
        }
    }

    /// 계정 행의 창 하나를 파일 규칙까지 포함해 판정한다.
    static func usage(_ account: AccountUsageFacts?, _ kind: UsageWindowKind, in file: UsageFileFacts,
                      now: Double, wakeEpoch: Double) -> WindowUsage {
        if let failure = fileFailure(file, now: now, wakeEpoch: wakeEpoch) { return .unknown(failure) }
        guard let account else { return .unknown(.accountAbsent) }
        return classify(account.window(kind), now: now)
    }
}

// MARK: - 인벤토리·레인·풀

/// 인벤토리 계정 하나에서 정책이 보는 부분.
struct ReservedAccountFacts: Sendable, Equatable {
    let id: String
    let configDir: String
    let interactiveReserved: Bool
    let unattended: UnattendedState

    init(id: String, configDir: String, interactiveReserved: Bool, unattended: UnattendedState) {
        self.id = id
        self.configDir = configDir
        self.interactiveReserved = interactiveReserved
        self.unattended = unattended
    }

    /// 대화형 스케줄러가 다룰 수 있는 계정인가 — 예약이면서 무인 사용이 꺼져 있다.
    var isInteractiveOnly: Bool { interactiveReserved && unattended == .disabled }
}

/// 검증을 거친 인벤토리.
enum InventoryFacts: Sendable, Equatable {
    /// 없거나 읽을 수 없거나 무효다. 판정 불가이므로 보류하되 래치하지 않는다.
    case unusable(String)
    case valid([ReservedAccountFacts])
}

/// 레인 하나의 현재 바인딩.
enum LaneBindingFacts: Sendable, Equatable {
    /// 풀이나 레인 문서를 읽을 수 없다.
    case unreadable(String)
    /// 풀은 읽혔고 이 레인의 바인딩이 없다.
    case unbound
    case bound(LaneBound)

    var boundSlug: String? {
        if case .bound(let bound) = self { return bound.slug }
        return nil
    }
}

/// 묶여 있는 레인의 관측. `laneGeneration` 은 조정자의 `.expect` 비교 대상과 같은 값이다.
struct LaneBound: Sendable, Equatable {
    let slug: String
    let laneGeneration: Int
    /// 레인 문서의 `oauthAccount.accountUuid`. 없으면 `nil`.
    let documentAccountUuid: String?
    /// 바인딩된 슬러그의 볼트 스냅숏 uuid. 스냅숏을 읽지 못하면 `nil`.
    let snapshotAccountUuid: String?

    init(slug: String, laneGeneration: Int, documentAccountUuid: String?, snapshotAccountUuid: String?) {
        self.slug = slug
        self.laneGeneration = laneGeneration
        self.documentAccountUuid = documentAccountUuid
        self.snapshotAccountUuid = snapshotAccountUuid
    }

    /// 문서와 스냅숏의 신원이 맞는가. 한쪽이라도 모르면 맞지 않는 것으로 닫는다.
    var identityMatches: Bool {
        guard let documentAccountUuid, let snapshotAccountUuid else { return false }
        return documentAccountUuid == snapshotAccountUuid
    }
}

/// 볼트 풀의 계정 집합.
enum PoolFacts: Sendable, Equatable {
    case unreadable
    /// `laneBindings` 는 풀의 바인딩 행이 레인 `cc`·`cci` 에 묶었다고 적은 슬러그다. 레인 문서를 읽지
    /// 못해도 풀에서 오므로, 다른 레인이 쥔 계정을 후보에서 빼는 배제가 문서 판독에 기대지 않는다.
    case present(slugs: Set<String>, laneBindings: Set<String> = [])
}

/// 정책이 한 틱에 받는 사실 묶음(A단계).
struct PolicyFacts: Sendable, Equatable {
    /// 벽시계 epoch(초). 사용량 판정과 봉투 규칙이 이 값으로 잰다.
    let now: Double
    /// 마지막 깨어남의 벽시계 epoch. 시작도 깨어남이다.
    let wakeEpoch: Double
    /// 레인 `cc` 의 설정 디렉터리.
    let laneRoot: String
    let inventory: InventoryFacts
    let usage: UsageFileFacts
    let pool: PoolFacts
    let cc: LaneBindingFacts
    let cci: LaneBindingFacts

    init(now: Double, wakeEpoch: Double, laneRoot: String, inventory: InventoryFacts, usage: UsageFileFacts,
         pool: PoolFacts, cc: LaneBindingFacts, cci: LaneBindingFacts) {
        self.now = now
        self.wakeEpoch = wakeEpoch
        self.laneRoot = laneRoot
        self.inventory = inventory
        self.usage = usage
        self.pool = pool
        self.cc = cc
        self.cci = cci
    }
}

// MARK: - 안전 사실(B단계)

/// 디렉터리 하나의 안전 판정. 임대 표와 센서스를 합친 값이다.
enum DirSafety: Sendable, Equatable {
    /// 임대가 없고 센서스가 한가함을 증명했다.
    case idle
    /// 살아 있는 임대가 있다.
    case leased
    /// 센서스가 살아 있는 프로세스를 보았다.
    case live
    /// 임대 표나 센서스를 판정할 수 없다.
    case undecidable
}

// MARK: - 결정

/// 트리거의 세기.
enum TriggerKind: String, Sendable, Equatable {
    case soft
    case hard
}

/// 트리거가 선 창. 「한 창에 한 번」 열쇠의 재료다.
struct TriggerWindow: Sendable, Equatable {
    let account: String
    let kind: UsageWindowKind
    let resetsAt: Double?
}

/// 보류 사유. 감사 행의 `reason` 값이다.
enum HoldReason: String, Sendable, Equatable {
    case inventoryUnusable = "inventory_unusable"
    case usageUnknown = "usage_unknown"
    case belowTrigger = "below_trigger"
    case awaitingConfirmation = "awaiting_confirmation"
    case cooldown
    case dwell
    case submitBackoff = "submit_backoff"
    case noCandidate = "no_candidate"
    case poolUnreadable = "pool_unreadable"
    case laneUnreadable = "lane_unreadable"
    case laneUnbound = "lane_unbound"
    case laneBoundToUnreserved = "lane_bound_to_unreserved"
    case identityMismatch = "identity_mismatch"
    case sessionOpen = "session_open"
    /// 레인 루트의 임대 표나 센서스를 판정할 수 없다. 닫되 래치하지 않는다.
    case safetyUndecidable = "safety_undecidable"
    case noIdleCandidate = "no_idle_candidate"
}

/// 정책이 요구하는 「한 창에 한 번」 알림.
enum PolicyNotice: Sendable, Equatable {
    case noCandidate
    case sessionOpen
    case laneBoundToUnreserved(slug: String)
    case identityMismatch(slug: String)
}

/// 순위가 매겨진 후보.
struct RankedCandidate: Sendable, Equatable {
    let id: String
    let configDir: String
    /// `max(u5h, u7d)`. 리셋이 지난 창은 0 으로 센다 — 모름이 아니라 알려진 값이다.
    let peak: Double
    let fiveHourResetsAt: Double?
}

/// 제출할 스왑.
struct SwapPlan: Sendable, Equatable {
    let target: String
    let targetConfigDir: String
    let fromSlug: String
    let laneGeneration: Int
    let trigger: TriggerKind
}

/// A단계 결정. `.proceed` 일 때만 B단계 안전 사실을 읽는다.
enum PolicyDecision: Sendable, Equatable {
    case hold(HoldReason, notice: PolicyNotice?, window: TriggerWindow?)
    /// 트리거·봉투·승인표가 통과했다. 후보는 순위 순이다.
    case proceed(candidates: [RankedCandidate], from: LaneBound, trigger: TriggerKind, window: TriggerWindow)
}

/// B단계까지 거친 최종 결정.
enum SwapDecision: Sendable, Equatable {
    case hold(HoldReason, notice: PolicyNotice?)
    case swap(SwapPlan)
}
