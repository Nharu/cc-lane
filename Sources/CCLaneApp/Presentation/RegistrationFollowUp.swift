import Foundation

/// 등록을 마친 계정의 카드가 사용량을 얻을 때까지의 후속 확인. 순수 값이고, 틱 결과를 받을 때마다 다음 할 일을 낸다.
///
/// 등록 직후의 카드는 첫 발행 전이라 확인 중이다. 정규 틱(60초)을 기다리지 않도록 짧은 간격으로 틱을 더 돌리고,
/// 발행본에 그 계정이 실리거나(또는 파일 자체가 쓸 수 없게 되거나) 상한이 지나면 멈춘다.
struct RegistrationFollowUp: Equatable, Sendable {
    /// 다음 확인까지의 간격.
    static let checkInterval: TimeInterval = 5
    /// 후속 확인을 이어 가는 상한.
    static let limit: TimeInterval = 60

    enum Next: Equatable, Sendable {
        /// 이 간격 뒤에 틱을 한 번 더 돌린다.
        case checkAfter(TimeInterval)
        /// 후속 확인을 멈춘다.
        case done
    }

    let accountID: String
    let startedAt: Date

    /// 틱 결과를 받아 다음 할 일을 낸다. 발행본이 유효한데 그 계정이 없을 때만 이어 간다.
    func next(after result: TickResult, now: Date) -> Next {
        guard now.timeIntervalSince(startedAt) < Self.limit,
              result.usage.usage(for: accountID).fiveHour == .unknown(.accountAbsent) else { return .done }
        return .checkAfter(Self.checkInterval)
    }
}
