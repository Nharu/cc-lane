import Foundation

/// 레인 식별자. 도메인이 닫혀 있어 알려진 레인만 만들 수 있다 — 임의 문자열을 받는 생성자를
/// 두면 오타가 조용히 "새 레인"을 만들어 어떤 락·바인딩과도 대응되지 않는 요청이 통과한다.
///
/// `Codable`을 타입이 직접 소유하는 이유는 하류의 인코딩 발명을 막기 위해서다. 닫힌 도메인인데
/// 인코딩이 없으면 소비자마다 자기 표현을 만들고, 그 표현이 디스크에 남는 순간 사실상 되돌릴 수
/// 없다. 미지 값은 조용히 통과시키지 않고 `dataCorrupted`로 던진다.
package struct LaneID: Sendable, Hashable, RawRepresentable, Codable {
    package let rawValue: String

    /// 알려지지 않은 값이면 nil. 설정 파일·CLI 인자처럼 신뢰할 수 없는 입력의 진입점이다.
    package init?(rawValue: String) {
        guard Self.knownRawValues.contains(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    private init(known rawValue: String) { self.rawValue = rawValue }

    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let lane = LaneID(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "알려지지 않은 레인 식별자 '\(raw)'")
        }
        self = lane
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    package static let cc = LaneID(known: "cc")
    package static let cci = LaneID(known: "cci")
    /// 전 레인. 소비자가 도메인을 열거할 때 쓴다.
    package static let all: [LaneID] = [.cc, .cci]

    private static let knownRawValues: Set<String> = ["cc", "cci"]
}

/// 락 밖에서 읽은 라이브 레인 상태. forward CAS의 비교 대상.
package struct LaneObservation: Sendable, Equatable {
    package let lane: LaneID
    package let boundSlug: String            // forward CAS의 slug 비교 대상
    package let boundAccountUuid: String
    package let laneGeneration: Int          // 라이브 .claude.json의 lane generation 필드

    package init(lane: LaneID, boundSlug: String, boundAccountUuid: String, laneGeneration: Int) {
        self.lane = lane
        self.boundSlug = boundSlug
        self.boundAccountUuid = boundAccountUuid
        self.laneGeneration = laneGeneration
    }
}

package struct LaneBinding: Sendable, Equatable {
    package let lane: LaneID
    package let slug: String
    package let boundAccountUuid: String
    package let generationAfter: Int

    package init(lane: LaneID, slug: String, boundAccountUuid: String, generationAfter: Int) {
        self.lane = lane
        self.slug = slug
        self.boundAccountUuid = boundAccountUuid
        self.generationAfter = generationAfter
    }
}

package enum MutationIntent: Sendable, Equatable {
    case rebind(lane: LaneID, targetSlug: String)   // lane-set forward rebind
    case rollback(lane: LaneID)                      // swap-last 스냅샷 복원
    case refresh(slug: String)                       // keep-warm 토큰 리프레시 — account-scoped·laneless
    /// 손으로 운영되던 라이브 레인을 이 엔진이 소유하는 형태로 옮긴다. lane-bearing이고
    /// 대상 slug를 담지 않는다 — 옮기는 대상이 이미 그 레인에 묶여 있는 계정이기 때문이다.
    ///
    /// 이 케이스가 없으면 마이그레이션은 `rebind`로 위장해야 하는데, 그러면 감사 로그와 사이드카가
    /// "사용자가 계정을 바꿨다"고 말하게 되어 되돌릴 대상을 잘못 지목한다.
    case migrate(lane: LaneID)
    /// 기증자 계정의 grant 를 레인에 빌려 온다. 한 번의 변형은 차용 기록의 한 단계만 나아가고,
    /// 정착을 기다리는 일은 변형 밖에서 다음 진행이 이어 간다.
    case borrow(lane: LaneID, donor: BorrowDonor)
    /// 빌려 온 grant 를 기증자에게 돌려주고 홈 grant 를 레인에 되돌린다.
    case unborrow(lane: LaneID)
    /// 차용 기록의 현재 단계를 보고 할 일이 있으면 한 단계 나아간다. 할 일이 없으면 아무것도 쓰지 않는다.
    case reconcileBorrow(lane: LaneID)
}

/// 실행 시점에 락 안에서 재검증하는 CAS. 데몬이 락 밖에서 결정하므로 결정↔락 취득 사이 수동 스왑이 낄 수 있다.
package enum MutationPrecondition: Sendable, Equatable {
    case none                                        // CLI 무조건 / 명시적 사용자 의도
    case expect(slug: String, generation: Int)       // 실행 시점 LaneObservation의 (boundSlug, laneGeneration)과 비교
}

/// 디바운스 식별자 — intent별 스코프. account-scoped refresh는 서로 다른 slug가 충돌하지 않는다.
package enum CoalescingKey: Sendable, Hashable {
    case rebind(LaneID)
    case rollback(LaneID)
    case refresh(slug: String)
    case migrate(LaneID)
    case borrow(LaneID)
    case unborrow(LaneID)
    case reconcileBorrow(LaneID)
}

package struct MutationRequest: Sendable {
    package let intent: MutationIntent
    package let precondition: MutationPrecondition
    package let actor: AuditActor
    package let coalescingKey: CoalescingKey

    package init(intent: MutationIntent, precondition: MutationPrecondition, actor: AuditActor, coalescingKey: CoalescingKey) {
        self.intent = intent
        self.precondition = precondition
        self.actor = actor
        self.coalescingKey = coalescingKey
    }
}

package struct CoordinatorConfig: Sendable {
    /// 변형 **전체**의 절대 데드라인. 스텝 단위가 아니다 — 스텝 단위로 두면 apply→verify→
    /// auto-rollback 이 각각 이 값을 새로 받아 소비자 관점의 상한이 이 값의 3배가 된다.
    package var stuckDeadline: Duration
    /// 전진 실패 뒤 자동 롤백에 보장하는 최소 잔여. 전진 스텝이 `stuckDeadline`을 거의 다 쓰고
    /// 실패하면 남은 예산이 0에 가까워, 이 하한이 없을 때 복구 가능한 실패가 롤백 없이 stuck
    /// 종단으로 승격된다. 롤백 데드라인의 절대 상한은 개시 시각 + `stuckDeadline` + 이 값이다.
    package var rollbackBudget: Duration
    package var securitySpawnTimeout: Duration   // 자격증명 서브프로세스 하드 타임아웃
    /// 레인 락 취득에 쓸 예산. `flock`에는 대기 큐가 없어 공정성이 없으므로 무한으로 두지 않는다.
    /// 소진은 에러가 아니라 결과값이며 호출자가 홀더 사이드카를 읽어 실질 fault를 만든다.
    package var lockAcquireBudget: Duration
    package var shutdownGrace: Duration          // 종료 전 고정 유예
    package var debounceWindow: Duration         // 더블클릭 병합(메뉴바 한정)

    package init(stuckDeadline: Duration = .seconds(60),
                 rollbackBudget: Duration = .seconds(10),
                 securitySpawnTimeout: Duration = .seconds(2),
                 lockAcquireBudget: Duration = .seconds(5),
                 shutdownGrace: Duration = .milliseconds(250),
                 debounceWindow: Duration = .milliseconds(400)) {
        self.stuckDeadline = stuckDeadline
        self.rollbackBudget = rollbackBudget
        self.securitySpawnTimeout = securitySpawnTimeout
        self.lockAcquireBudget = lockAcquireBudget
        self.shutdownGrace = shutdownGrace
        self.debounceWindow = debounceWindow
    }
}
