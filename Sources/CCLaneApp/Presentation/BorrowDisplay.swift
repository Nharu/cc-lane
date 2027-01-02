import Foundation

// 코어와 UI 가 만나는 이음매.
//
// 코어(차용 컨트롤러의 틱 보고를 사상하는 쪽)는 이 두 값만 만들어 `EngineState` 의 설정자에
// 넘기고, 퍼센트·시각·화살표·문구 같은 글자 서식은 전부 UI 가 소유한다. 그래서 UI 는 코어가 없어도
// 이 파일의 디버그 픽스처만으로 모든 상태를 그려 볼 수 있고, 코어는 UI 의 서식을 몰라도 된다.
// 이 디렉터리는 시험 타깃에도 컴파일되므로 Foundation 과 CCLaneKit 밖의 모듈은 가져오지 않는다.

/// 차용의 표시 상태. `nil` 이면 차용이 없다.
struct BorrowDisplay: Equatable, Sendable {
    enum Stage: Equatable, Sendable {
        /// 차용 의도가 제출됐고 기증 계정으로 옮기는 중이다.
        case borrowing
        /// 레인이 기증 계정으로 동작하고 있다.
        case borrowed
        /// 홈 계정으로 되돌리는 중이다.
        case returning
    }

    /// 홈 리셋 시각이 어느 창의 것인가.
    enum ResetWindow: Equatable, Sendable {
        case fiveHour
        case sevenDay
    }

    var stage: Stage
    /// 기증 계정 id(`u3` 같은 slug).
    var donorID: String
    /// 기증 계정의 5시간 판독. 차용 중 제목이 보이는 사용률이다.
    var donorFiveHour: WindowReading
    /// 홈 계정의 리셋 시각. 모르면 `nil`.
    var homeResetsAt: Date?
    var homeResetWindow: ResetWindow?
    /// 차용이 시작된 시각. 모르면 `nil`.
    var since: Date?
    /// 더 빌릴 계정이 없어 이 차용을 유지하고 있다.
    var exhausted: Bool
    /// 반환 뒤 사용량 발행이 확인되지 않은 채 지평을 넘었다.
    var publishOverdue: Bool
}

/// 드롭다운의 「최근 알림」 한 항목. 목록의 한도·만료는 코어가 걸러서 넘기고 UI 는 받은 것을 보인다.
struct MenuNotice: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case borrowed
        case returned
        case chained
        case exhausted
        case safeIdle
        case refused
        case slotDisposition
        case publishOverdue
        /// 차용 기록이 진행 단계에서 오래 바뀌지 않아 다음 차용이 막혀 있다.
        case stalled
        case recordCorrupt
        case wiringUnavailable
        // 대화형 레인의 알림. 배정은 `SchedulerNoticePresentation` 이 한다.
        case swapApplied
        /// 되돌림·되돌림 거부·스왑 뒤 사용 중.
        case swapProblem
        /// 잠금 대기·요청 지연.
        case swapDelayed
        /// 정지와 해제 거부·실패.
        case latched
        case latchReleased
        /// 창마다 한 번 알림.
        case swapHeld
        case storeUnwritable
        case runtimeUnavailable
        case tickSilent
        case noticesDropped
        /// 계정 이동 승인의 깨짐·사라짐·쓰기 실패.
        case accountMoveApproval
    }

    let id: String
    let kind: Kind
    let title: String
    let body: String?
    let postedAt: Date
}

#if DEBUG
/// 디버그 빌드의 메뉴 픽스처. 실제 차용 없이 제목과 드롭다운의 모든 상태를 그려 보기 위한 장면들이다.
///
/// 진입은 실행 인자 `-ccLaneMenuFixture <장면>` 이고, 설치되는 앱은 릴리스 빌드라 이 블록이 실리지
/// 않는다. 인자 둘은 로그인 항목 명령(플래그 하나만 받는다)으로 읽히지 않는다.
enum MenuFixture: String, CaseIterable, Equatable, Sendable {
    case normal
    case elevated
    case critical
    case unknown
    case stale
    case empty
    case borrowing
    case borrowed
    case borrowedWeek
    case borrowedResetUnknown
    case borrowedResetPast
    case borrowedCritical
    case returning
    case returningOverdue
    case exhausted
    case notices
    /// 계정 여덟(대화형 하나 + 무인 여섯 + 모니터 전용 하나)이 모두 보이는 평소 장면.
    case crowded
    /// `crowded` 의 계정 여덟에 차용 카드·알림까지 얹은, 드롭다운이 가장 길어지는 장면.
    case crowdedBorrowed
    /// 지금 발행본과 같은 모양 — 계정 아홉이 모두 5시간 한도 없음, cc 주간 61%, 대여 닫힘(주간 리셋 전). 한 계정은
    /// 사용률이 창 경과를 앞서 예상 소진이 보인다.
    case unlimited
    /// `unlimited` 의 계정 구성에서 5시간 한도가 없는 기증자를 차용 중인 장면.
    case unlimitedBorrowed
    /// 대화형 cc 가 5시간 한도 판정 전이고 조회는 정상인 장면 — 제목은 cc 주간 87%. 목록에 판정 전(조회 정상·실패),
    /// 한도 있음, 한도 없음 계정이 함께 있다.
    case undetermined
    /// `undetermined` 에서 cc 의 조회가 실패한 장면. 주간 값은 유효하지만 제목은 모름이다.
    case undeterminedFailed
    /// `undetermined` 에서 한도 판정 전인 기증자를 차용 중인 장면.
    case undeterminedBorrowed

    static let argumentFlag = "-ccLaneMenuFixture"

    /// `arguments[0]` 은 실행 파일 경로다. 플래그 바로 뒤의 인자가 아는 장면일 때만 값이다 —
    /// 플래그만 있거나 모르는 장면이면 `nil` 이고 앱은 평소대로 뜬다.
    static func parse(_ arguments: [String]) -> MenuFixture? {
        let rest = Array(arguments.dropFirst())
        guard let index = rest.firstIndex(of: argumentFlag), index + 1 < rest.count else { return nil }
        return MenuFixture(rawValue: rest[index + 1])
    }

    /// 장면이 `EngineState` 에 거는 값 전부.
    struct Scene: Equatable, Sendable {
        let usage: UsageSnapshot
        let config: PolicyConfig
        let borrow: BorrowDisplay?
        let notices: [MenuNotice]
        let interactiveAccountID: String
        let lastTickAt: Date?
    }

    /// `now` 를 기준으로 리셋·시작 시각을 상대로 둔 장면. 픽스처가 걸린 동안 틱이 멈추므로 시각은
    /// 띄운 순간에 한 번 정해진다.
    func scene(now: Date) -> Scene {
        let interactive = Self.interactiveAccountID
        let donor = Self.donorAccountID
        let config = Self.config
        let hour: TimeInterval = 3600
        let day: TimeInterval = 86_400
        let knownUsage = Self.usage(now: now, interactiveUtilization: 0.42)
        let tickedAt = now.addingTimeInterval(-40)

        func borrow(_ stage: BorrowDisplay.Stage, donorUtilization: Double? = 0.15,
                    homeResetsAt: Date? = now.addingTimeInterval(2 * hour + 17 * 60),
                    homeResetWindow: BorrowDisplay.ResetWindow? = .fiveHour,
                    exhausted: Bool = false, publishOverdue: Bool = false) -> BorrowDisplay {
            let reading: WindowReading = donorUtilization.map {
                .known(utilization: $0, resetsAtEpoch: now.addingTimeInterval(3 * hour).timeIntervalSince1970)
            } ?? .unknown(.windowAbsent)
            return BorrowDisplay(stage: stage, donorID: donor, donorFiveHour: reading,
                                 homeResetsAt: homeResetsAt, homeResetWindow: homeResetWindow,
                                 since: now.addingTimeInterval(-55 * 60), exhausted: exhausted,
                                 publishOverdue: publishOverdue)
        }

        func borrowedUsage(donorUtilization: Double) -> UsageSnapshot {
            Self.usage(now: now, interactiveUtilization: donorUtilization, donorUtilization: donorUtilization)
        }

        switch self {
        case .normal:
            return Scene(usage: knownUsage, config: config, borrow: nil, notices: [],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .elevated:
            return Scene(usage: Self.usage(now: now, interactiveUtilization: 0.78), config: config, borrow: nil,
                         notices: [], interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .critical:
            return Scene(usage: Self.usage(now: now, interactiveUtilization: 0.93), config: config, borrow: nil,
                         notices: [], interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .unknown:
            return Scene(usage: Self.usage(now: now, interactiveUtilization: nil), config: config, borrow: nil,
                         notices: [], interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .stale:
            return Scene(usage: .unusable(.fileStale), config: config, borrow: nil, notices: [],
                         interactiveAccountID: interactive, lastTickAt: now.addingTimeInterval(-9 * 60))
        case .empty:
            return Scene(usage: UsageSnapshot(fileFailure: nil, accounts: [:]), config: .empty, borrow: nil,
                         notices: [], interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .borrowing:
            return Scene(usage: knownUsage, config: config, borrow: borrow(.borrowing), notices: [],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .borrowed:
            return Scene(usage: borrowedUsage(donorUtilization: 0.15), config: config, borrow: borrow(.borrowed),
                         notices: [Self.notice(.borrowed, at: now.addingTimeInterval(-55 * 60))],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .borrowedWeek:
            return Scene(usage: borrowedUsage(donorUtilization: 0.15), config: config,
                         borrow: borrow(.borrowed, homeResetsAt: now.addingTimeInterval(2 * day + 3 * hour),
                                        homeResetWindow: .sevenDay),
                         notices: [], interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .borrowedResetUnknown:
            return Scene(usage: borrowedUsage(donorUtilization: 0.15), config: config,
                         borrow: borrow(.borrowed, homeResetsAt: nil, homeResetWindow: nil),
                         notices: [], interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .borrowedResetPast:
            return Scene(usage: borrowedUsage(donorUtilization: 0.15), config: config,
                         borrow: borrow(.borrowed, homeResetsAt: now.addingTimeInterval(-12 * 60)),
                         notices: [], interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .borrowedCritical:
            return Scene(usage: borrowedUsage(donorUtilization: 0.93), config: config,
                         borrow: borrow(.borrowed, donorUtilization: 0.93),
                         notices: [], interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .returning:
            return Scene(usage: knownUsage, config: config, borrow: borrow(.returning), notices: [],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .returningOverdue:
            return Scene(usage: knownUsage, config: config, borrow: borrow(.returning, publishOverdue: true),
                         notices: [Self.notice(.publishOverdue, at: now.addingTimeInterval(-3 * 60))],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .exhausted:
            return Scene(usage: borrowedUsage(donorUtilization: 0.96), config: config,
                         borrow: borrow(.borrowed, donorUtilization: 0.96, exhausted: true),
                         notices: [Self.notice(.exhausted, at: now.addingTimeInterval(-2 * 60))],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .notices:
            return Scene(usage: knownUsage, config: config, borrow: nil,
                         notices: [
                             Self.notice(.refused, at: now.addingTimeInterval(-90)),
                             Self.notice(.returned, at: now.addingTimeInterval(-6 * 60)),
                             Self.notice(.recordCorrupt, at: now.addingTimeInterval(-14 * 60)),
                             Self.notice(.safeIdle, at: now.addingTimeInterval(-31 * 60)),
                             Self.notice(.chained, at: now.addingTimeInterval(-48 * 60)),
                         ],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .crowded:
            return Scene(usage: Self.usage(now: now, interactiveUtilization: 0.42, crowded: true),
                         config: Self.crowdedConfig, borrow: nil, notices: [],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .crowdedBorrowed:
            return Scene(usage: Self.usage(now: now, interactiveUtilization: 0.15, crowded: true),
                         config: Self.crowdedConfig, borrow: borrow(.borrowed),
                         notices: [Self.notice(.borrowed, at: now.addingTimeInterval(-55 * 60))],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .unlimited:
            return Scene(usage: Self.unlimitedUsage(now: now), config: Self.crowdedConfig, borrow: nil, notices: [],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .unlimitedBorrowed:
            return Scene(usage: Self.unlimitedUsage(now: now), config: Self.crowdedConfig, borrow: borrow(.borrowed),
                         notices: [Self.notice(.borrowed, at: now.addingTimeInterval(-55 * 60))],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .undetermined:
            return Scene(usage: Self.undeterminedUsage(now: now), config: Self.crowdedConfig, borrow: nil, notices: [],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .undeterminedFailed:
            return Scene(usage: Self.undeterminedUsage(now: now, interactiveFailed: true), config: Self.crowdedConfig,
                         borrow: nil, notices: [], interactiveAccountID: interactive, lastTickAt: tickedAt)
        case .undeterminedBorrowed:
            return Scene(usage: Self.undeterminedUsage(now: now), config: Self.crowdedConfig,
                         borrow: borrow(.borrowed, donorUtilization: nil),
                         notices: [Self.notice(.borrowed, at: now.addingTimeInterval(-55 * 60))],
                         interactiveAccountID: interactive, lastTickAt: tickedAt)
        }
    }

    private static let interactiveAccountID = AccountPresentation.defaultInteractiveAccountID
    private static let donorAccountID = "u3"

    /// 대화형 `cc`, 무인 `u1`·`u2`·`u3`, 모니터 전용 `m1`. `u2` 는 「메뉴에 표시」가 꺼져 있다.
    private static let config = PolicyConfig(
        priorityByLane: [interactiveAccountID: [interactiveAccountID, "u1", "u2", "u3"]],
        menuBarToggles: ["u2": false])

    /// 계정 여덟 — 무인 `u1`–`u6` 과 모니터 전용 `m1`, 숨긴 계정 없음.
    private static let crowdedConfig = PolicyConfig(
        priorityByLane: [interactiveAccountID: [interactiveAccountID, "u1", "u2", "u3", "u4", "u5", "u6"]],
        menuBarToggles: [:])

    /// 대화형 행과 기증자 행의 5시간 사용률을 바꿔 가며 쓰는 사용량. `nil` 이면 그 행의 창을 모른다.
    /// `crowded` 면 `u4`–`u6` 을 더해 계정이 여덟이 된다.
    private static func usage(now: Date, interactiveUtilization: Double?, donorUtilization: Double = 0.15,
                              crowded: Bool = false) -> UsageSnapshot
    {
        let epoch = now.timeIntervalSince1970
        func account(_ id: String, fiveHour: Double?, sevenDay: Double?, fiveHourResetIn: TimeInterval = 72 * 60,
                     sevenDayResetIn: TimeInterval = 3 * 86_400 + 4 * 3600, exhaustedUntil: TimeInterval? = nil)
            -> AccountUsage
        {
            AccountUsage(
                id: id,
                fiveHour: fiveHour.map { .known(utilization: $0, resetsAtEpoch: epoch + fiveHourResetIn) }
                    ?? .unknown(.windowStale),
                sevenDay: sevenDay.map { .known(utilization: $0, resetsAtEpoch: epoch + sevenDayResetIn) }
                    ?? .unknown(.windowStale),
                exhaustedUntilEpoch: exhaustedUntil.map { epoch + $0 },
                status: "allowed")
        }
        let extra: [AccountUsage] = crowded ? [
            account("u4", fiveHour: 0.33, sevenDay: 0.58),
            account("u5", fiveHour: 0.81, sevenDay: 0.64, fiveHourResetIn: 41 * 60),
            account("u6", fiveHour: 0.02, sevenDay: 0.12),
        ] : []
        let accounts: [AccountUsage] = extra + [
            account(interactiveAccountID, fiveHour: interactiveUtilization, sevenDay: interactiveUtilization.map { $0 * 0.6 }),
            account("u1", fiveHour: 1.0, sevenDay: 0.71, fiveHourResetIn: 25 * 60, exhaustedUntil: 25 * 60),
            account("u2", fiveHour: 0.08, sevenDay: 0.22),
            account(donorAccountID, fiveHour: donorUtilization, sevenDay: 0.31, fiveHourResetIn: 3 * 3600),
            account("m1", fiveHour: 0.55, sevenDay: 0.47),
        ]
        return UsageSnapshot(fileFailure: nil, accounts: Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) }))
    }

    /// 계정 아홉(`crowded` 의 여덟 + 모니터 전용 `m2`)이 모두 5시간 한도 없음인 사용량. 주간 리셋은 2일 3시간
    /// 뒤라 창 경과가 약 70% 이고, `u4` 의 주간 사용률만 그보다 커 예상 소진이 보인다. cc 행의 대여는 주간 리셋
    /// 36시간 전이 아직 아니라 닫혀 있다.
    private static func unlimitedUsage(now: Date) -> UsageSnapshot {
        let epoch = now.timeIntervalSince1970
        let sevenDayResetsAt = epoch + 2 * 86_400 + 3 * 3600
        func account(_ id: String, sevenDay: Double, lending: LendingReading? = nil) -> AccountUsage {
            AccountUsage(id: id,
                         fiveHour: .known(utilization: 0, resetsAtEpoch: epoch + 72 * 60),
                         sevenDay: .known(utilization: sevenDay, resetsAtEpoch: sevenDayResetsAt),
                         exhaustedUntilEpoch: nil, status: "allowed", lending: lending, fiveHourLimit: .unlimited)
        }
        let lending = LendingReading(
            state: .closed, reason: "horizon", mode: "auto", untilEpoch: nil, pWaived: false,
            evaluatedAtEpoch: epoch - 30, resetsAtEpoch: sevenDayResetsAt, keepBp: nil, ceilingBp: nil,
            lendableBp: nil, rateBpPerHour: nil, rateSource: nil, pBp: nil, mBp: nil, netArmed: true,
            donorReady: true, lentLive: 0, tripUntilEpoch: nil)
        let accounts = [
            account(interactiveAccountID, sevenDay: 0.61, lending: lending),
            account("u1", sevenDay: 0.34),
            account("u2", sevenDay: 0.22),
            account(donorAccountID, sevenDay: 0.31),
            account("u4", sevenDay: 0.74),
            account("u5", sevenDay: 0.12),
            account("u6", sevenDay: 0.47),
            account("m1", sevenDay: 0.18),
            account("m2", sevenDay: 0.05),
        ]
        return UsageSnapshot(fileFailure: nil, accounts: Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) }))
    }

    /// 계정 여덟의 5시간 한도 판정이 갈리는 사용량. cc·`u2`·기증자는 판정 전이고 조회가 정상, `u4` 는 판정 전이고 조회
    /// 실패, `u1` 은 한도 있음, `m1` 은 한도 없음이다. `u5` 는 한도 있음인데 5시간 값이 비었고 `u6` 은 첫 조회를
    /// 기다린다. `interactiveFailed` 면 cc 의 조회도 실패다.
    private static func undeterminedUsage(now: Date, interactiveFailed: Bool = false) -> UsageSnapshot {
        let epoch = now.timeIntervalSince1970
        let hour: TimeInterval = 3600
        let day: TimeInterval = 86_400
        func account(_ id: String, limit: FiveHourLimitReading, fiveHour: Double? = nil, sevenDay: Double?,
                     sevenDayResetIn: TimeInterval = 0, collection state: CollectionReading.State = .ok,
                     reason: String? = nil) -> AccountUsage {
            AccountUsage(id: id,
                         fiveHour: fiveHour.map { .known(utilization: $0, resetsAtEpoch: epoch + 3 * hour) }
                             ?? .unknown(.windowAbsent),
                         sevenDay: sevenDay.map { .known(utilization: $0, resetsAtEpoch: epoch + sevenDayResetIn) }
                             ?? .unknown(.windowAbsent),
                         exhaustedUntilEpoch: nil, status: "allowed", fiveHourLimit: limit,
                         collection: CollectionReading(state: state, reason: reason, attemptedAtEpoch: nil,
                                                       succeededAtEpoch: nil))
        }
        let accounts = [
            account(interactiveAccountID, limit: .unknown, sevenDay: 0.87, sevenDayResetIn: day,
                    collection: interactiveFailed ? .failed : .ok, reason: interactiveFailed ? "network-error" : nil),
            account("u1", limit: .limited, fiveHour: 0.58, sevenDay: 0.41, sevenDayResetIn: 2 * day + 20 * hour),
            account("u2", limit: .unknown, sevenDay: 0.87, sevenDayResetIn: day + hour),
            account(donorAccountID, limit: .unknown, sevenDay: 0.31, sevenDayResetIn: 2 * day + 3 * hour),
            account("u4", limit: .unknown, sevenDay: 0.52, sevenDayResetIn: 2 * day + 18 * hour,
                    collection: .failed, reason: "token-expired"),
            account("u5", limit: .limited, sevenDay: 0.12, sevenDayResetIn: 6 * day + 2 * hour),
            account("u6", limit: .unknown, sevenDay: nil, collection: .pending),
            account("m1", limit: .unlimited, fiveHour: 0, sevenDay: 0.47, sevenDayResetIn: 2 * day + 5 * hour),
        ]
        return UsageSnapshot(fileFailure: nil, accounts: Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) }))
    }

    private static func notice(_ kind: MenuNotice.Kind, at postedAt: Date) -> MenuNotice {
        let donor = donorAccountID
        let text: (title: String, body: String?)
        switch kind {
        case .borrowed: text = ("차용 시작", "cc 가 \(donor) 를 빌려 씁니다")
        case .returned: text = ("반환 완료", "cc 가 홈 계정으로 돌아왔습니다")
        case .chained: text = ("차용 연쇄", "\(donor) 가 소진되어 u1 로 옮겼습니다")
        case .exhausted: text = ("더 빌릴 계정 없음", "이 차용을 유지합니다")
        case .safeIdle: text = ("차용 중단", "롤백에 실패해 상태를 알 수 없습니다. 자격증명 작업을 멈췄습니다")
        case .refused: text = ("차용 거부", "\(donor) 키체인 접근이 거부되었습니다")
        case .slotDisposition: text = ("슬롯 대조", "기증 슬롯이 바깥에서 바뀌어 처분했습니다")
        case .publishOverdue: text = ("반환이 확인되지 않음", "사용량 발행기(LaunchAgent)가 도는지 확인하세요")
        case .stalled: text = (BorrowPresentation.stalledTitle, BorrowPresentation.stalledBody)
        case .recordCorrupt: text = ("차용 기록 손상", "기록을 읽지 못해 차용을 판단하지 않습니다")
        case .wiringUnavailable: text = ("차용 배선 불가", "입력을 쓸 수 없어 차용이 꺼져 있습니다")
        case .swapApplied: text = ("자동 스왑", "cc 가 u1 에서 u2 로 옮겼습니다")
        case .swapProblem: text = ("자동 스왑 되돌림", "u2 로 옮기다 실패해 원래 계정으로 되돌렸습니다")
        case .swapDelayed: text = ("자동 스왑 지연", "u2 로의 스왑 요청이 시작되지 않거나 결과가 오지 않습니다")
        case .latched: text = ("자동 스왑 정지", "변형이 멈췄습니다 — 확인 전까지 자격증명 작업을 멈춥니다")
        case .latchReleased: text = ("자동 스왑 정지 해제", "정지를 풀었습니다. 자동 스왑이 다시 돕니다")
        case .swapHeld: text = ("옮길 계정 없음", "자동 스왑할 후보 계정이 없습니다")
        case .storeUnwritable: text = ("스케줄러 상태 저장 실패", "스케줄러 타이밍 봉투를 쓰지 못했습니다")
        case .runtimeUnavailable: text = ("자동 스왑을 시작하지 못함", "대화형 레인을 조립하지 못했습니다")
        case .tickSilent: text = ("스케줄러 틱 멈춤", "자동 스왑 스케줄러의 틱이 시작되지 않았습니다")
        case .noticesDropped: text = ("알림 일부 생략", "알림이 몰려 3건을 버렸습니다")
        case .accountMoveApproval:
            text = ("계정 이동 승인 깨짐", "설치된 Claude Code 가 계정 이동 승인을 읽지 않습니다")
        }
        return MenuNotice(id: "fixture.\(kind).\(Int(postedAt.timeIntervalSince1970))", kind: kind,
                          title: text.title, body: text.body, postedAt: postedAt)
    }
}
#endif
