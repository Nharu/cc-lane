import Foundation

/// 공개되는 보유 리셋권 한 장. `usage.json` 의 `reset_passes.held[]` 항목이다.
package struct ResetPassHeld: Equatable, Sendable {
    package let id: String
    package let kind: ResetPassKind
    package let expiresAtEpoch: Int64
}

/// 한 계정의 리셋권 요약 — `usage.json` 계정 객체의 `reset_passes`.
///
/// `held` 는 발행 시각 기준 보유 리셋권을 `[expires_at_epoch, id]` 순으로 늘어놓는다. 창 w 의 예비 공급은
/// 「누르면 생길 공급」이다. 리셋은 쓴 만큼만 0 으로 되돌리므로 그 양은 지금 그 창에서 쓴 비율이다.
/// - w 를 덮는 보유 리셋권이 없으면 0 이다. w 가 null 이어도 0 이다 — 덮개가 null 창 규칙보다 앞선다.
/// - 덮는 리셋권이 있고 w 가 알려져 있으면 w 의 `utilization` 을 [0, 1] 로 자른 값이다.
/// - 덮는 리셋권이 있는데 w 가 null 이면 `nil`(JSON `null`)이다.
///
/// 임대 예약(sigma)은 넣지 않는다 — 발행값이 임대 상태와 무관하게 이 계정의 창과 보유 리셋권만으로 정해지게 하기 위해서다.
package struct ResetPassSummary: Equatable, Sendable {
    package let held: [ResetPassHeld]
    package let reserveFiveHour: Double?
    package let reserveSevenDay: Double?

    package init(held: [ResetPassHeld], reserveFiveHour: Double?, reserveSevenDay: Double?) {
        self.held = held
        self.reserveFiveHour = reserveFiveHour
        self.reserveSevenDay = reserveSevenDay
    }

    /// 기록이 없을 때의 요약. 보유가 없으니 두 창 모두 0 이다.
    package static let empty = ResetPassSummary(held: [], reserveFiveHour: 0, reserveSevenDay: 0)

    /// 순수 함수. 창 값은 그 계정 창의 `utilization` 이고, 창이 null 이면 `nil` 이다.
    package static func make(record: ResetPassRecord, account: String, fiveHourUtilization: Double?,
                             sevenDayUtilization: Double?, now: Int64) -> ResetPassSummary {
        let held = record.held(account: account, now: now)
        func reserve(_ window: ResetPassWindow, _ utilization: Double?) -> Double? {
            guard held.contains(where: { $0.kind.covers(window) }) else { return 0 }
            guard let utilization else { return nil }
            return min(max(utilization, 0), 1)
        }
        return ResetPassSummary(
            held: held.map { ResetPassHeld(id: $0.id, kind: $0.kind, expiresAtEpoch: $0.expiresAtEpoch) },
            reserveFiveHour: reserve(.fiveHour, fiveHourUtilization),
            reserveSevenDay: reserve(.sevenDay, sevenDayUtilization))
    }
}
