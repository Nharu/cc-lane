import Foundation

/// 「지금 다시 읽기」를 누른 계정의 결과가 발행될 때까지의 후속 확인. 순수 값이고, 틱 결과를 받을 때마다 다음 할 일을 낸다.
///
/// 결과는 누른 뒤의 시도가 발행본에 실린 것이다. 정규 틱을 기다리지 않도록 짧은 간격으로 틱을 더 돌리고, 계정마다
/// 결과가 오거나 상한이 지나면 그 계정을 뺀다.
struct ReadRetryFollowUp: Equatable, Sendable {
    /// 다음 확인까지의 간격.
    static let checkInterval: TimeInterval = 5
    /// 누른 뒤 결과를 기다리는 상한.
    static let limit: TimeInterval = 120

    enum Next: Equatable, Sendable {
        /// 이 간격 뒤에 틱을 한 번 더 돌린다.
        case checkAfter(TimeInterval)
        /// 기다리는 계정이 없다.
        case done
    }

    /// 계정별 누른 시각.
    private var pressedAt: [String: Date] = [:]

    /// 결과를 기다리는 계정.
    var accounts: Set<String> { Set(pressedAt.keys) }

    /// 계정의 기다림을 건다. 이미 기다리는 계정이면 누른 시각을 바꾼다.
    mutating func press(_ account: String, at date: Date) {
        pressedAt[account] = date
    }

    /// 틱 결과를 받아 끝난 계정을 빼고 다음 할 일을 낸다. 발행본의 시도 시각은 초 단위라 누른 시각도 초로 내려 견준다.
    mutating func advance(after result: TickResult, now: Date) -> Next {
        pressedAt = pressedAt.filter { account, pressed in
            guard now.timeIntervalSince(pressed) < Self.limit else { return false }
            guard let attempted = result.usage.usage(for: account).collection?.attemptedAtEpoch else { return true }
            return attempted < pressed.timeIntervalSince1970.rounded(.down)
        }
        return pressedAt.isEmpty ? .done : .checkAfter(Self.checkInterval)
    }
}
