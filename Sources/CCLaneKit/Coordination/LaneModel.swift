import Foundation

/// 레인 식별자. 도메인이 닫혀 있어 알려진 레인만 만들 수 있다 — 임의 문자열을 받는 생성자를
/// 두면 오타가 조용히 "새 레인"을 만들어 어떤 락·바인딩과도 대응되지 않는 요청이 통과한다.
public struct LaneID: Sendable, Hashable {
    public let rawValue: String

    /// 알려지지 않은 값이면 nil. 설정 파일·CLI 인자처럼 신뢰할 수 없는 입력의 진입점이다.
    public init?(rawValue: String) {
        guard Self.knownRawValues.contains(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    private init(known rawValue: String) { self.rawValue = rawValue }

    public static let cc = LaneID(known: "cc")
    public static let cci = LaneID(known: "cci")
    /// 전 레인. 소비자가 도메인을 열거할 때 쓴다.
    public static let all: [LaneID] = [.cc, .cci]

    private static let knownRawValues: Set<String> = ["cc", "cci"]
}

/// 락 밖에서 읽은 라이브 레인 상태. forward CAS의 비교 대상.
public struct LaneObservation: Sendable, Equatable {
    public let lane: LaneID
    public let boundSlug: String            // forward CAS의 slug 비교 대상
    public let boundAccountUuid: String
    public let laneGeneration: Int          // 라이브 .claude.json의 lane generation 필드

    public init(lane: LaneID, boundSlug: String, boundAccountUuid: String, laneGeneration: Int) {
        self.lane = lane
        self.boundSlug = boundSlug
        self.boundAccountUuid = boundAccountUuid
        self.laneGeneration = laneGeneration
    }
}

public struct LaneBinding: Sendable, Equatable {
    public let lane: LaneID
    public let slug: String
    public let boundAccountUuid: String
    public let generationAfter: Int

    public init(lane: LaneID, slug: String, boundAccountUuid: String, generationAfter: Int) {
        self.lane = lane
        self.slug = slug
        self.boundAccountUuid = boundAccountUuid
        self.generationAfter = generationAfter
    }
}

public enum MutationIntent: Sendable, Equatable {
    case rebind(lane: LaneID, targetSlug: String)   // lane-set forward rebind
    case rollback(lane: LaneID)                      // swap-last 스냅샷 복원
    case refresh(slug: String)                       // keep-warm 토큰 리프레시 — account-scoped·laneless
}

/// 실행 시점에 락 안에서 재검증하는 CAS. 데몬이 락 밖에서 결정하므로 결정↔락 취득 사이 수동 스왑이 낄 수 있다.
public enum MutationPrecondition: Sendable, Equatable {
    case none                                        // CLI 무조건 / 명시적 사용자 의도
    case expect(slug: String, generation: Int)       // 실행 시점 LaneObservation의 (boundSlug, laneGeneration)과 비교
}

/// 디바운스 식별자 — intent별 스코프. account-scoped refresh는 서로 다른 slug가 충돌하지 않는다.
public enum CoalescingKey: Sendable, Hashable {
    case rebind(LaneID)
    case rollback(LaneID)
    case refresh(slug: String)
}

public struct MutationRequest: Sendable {
    public let intent: MutationIntent
    public let precondition: MutationPrecondition
    public let actor: AuditActor
    public let coalescingKey: CoalescingKey

    public init(intent: MutationIntent, precondition: MutationPrecondition, actor: AuditActor, coalescingKey: CoalescingKey) {
        self.intent = intent
        self.precondition = precondition
        self.actor = actor
        self.coalescingKey = coalescingKey
    }
}

public struct CoordinatorConfig: Sendable {
    public var stuckDeadline: Duration          // watchdog/teardown 데드라인
    public var securitySpawnTimeout: Duration   // 자격증명 서브프로세스 하드 타임아웃
    public var shutdownGrace: Duration          // 종료 전 고정 유예
    public var debounceWindow: Duration         // 더블클릭 병합(메뉴바 한정)

    public init(stuckDeadline: Duration = .seconds(60),
                securitySpawnTimeout: Duration = .seconds(2),
                shutdownGrace: Duration = .milliseconds(250),
                debounceWindow: Duration = .milliseconds(400)) {
        self.stuckDeadline = stuckDeadline
        self.securitySpawnTimeout = securitySpawnTimeout
        self.shutdownGrace = shutdownGrace
        self.debounceWindow = debounceWindow
    }
}
