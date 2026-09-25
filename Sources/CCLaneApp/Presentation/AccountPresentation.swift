import Foundation

/// 드롭다운의 계정 행 하나.
struct AccountRow: Identifiable, Equatable, Sendable {
    /// 계정 slug. 사용량 파일의 `id` 와 config 의 slug 는 같은 이름공간이다.
    let id: String
    let usage: AccountUsage
    /// 어느 레인 우선순위에도 없는 계정. 스왑 대상이 아니고 사용량만 본다.
    let isMonitorOnly: Bool
    /// 상단바 표시 토글.
    let showsInMenuBar: Bool
    /// 이 계정을 우선순위에 올린 레인.
    let lanes: [String]
}

/// 판독 결과와 정책에서 행을 파생하는 순수 함수들.
enum AccountPresentation {
    /// 계정 집합 = 사용량 파일의 계정 ∪ config 우선순위의 slug. 이름순.
    ///
    /// 한쪽만 쓰면 사라지는 계정이 생긴다 — 우선순위에만 있고 아직 사용량이 발행되지 않은 계정,
    /// 사용량은 발행되지만 어느 레인에도 오르지 않은(monitor-only) 계정.
    static func accountIDs(usage: UsageSnapshot, config: PolicyConfig) -> [String] {
        usage.accountIDs.union(config.pooledSlugs).sorted()
    }

    static func rows(usage: UsageSnapshot, config: PolicyConfig) -> [AccountRow] {
        accountIDs(usage: usage, config: config).map { id in
            AccountRow(id: id,
                       usage: usage.usage(for: id),
                       isMonitorOnly: config.isMonitorOnly(id),
                       showsInMenuBar: config.showsInMenuBar(id),
                       lanes: config.lanes(containing: id))
        }
    }

    /// 창 하나의 표시 문자열. unknown 은 `?` 이며 결코 `0%` 로 보이지 않는다.
    /// 사용률은 클램프하지 않는다 — 100 을 넘는 값이 그대로 보인다.
    static func percentText(_ reading: WindowReading) -> String {
        switch reading {
        case .known(let utilization, _):
            return "\(Int((utilization * 100).rounded()))%"
        case .resetElapsed:
            return "리셋"
        case .unknown:
            return "?"
        }
    }

    /// 상단바 문자열. 토글이 켜진 계정만 싣는다.
    static func menuBarTitle(rows: [AccountRow]) -> String {
        let shown = rows.filter(\.showsInMenuBar)
        guard !shown.isEmpty else { return "cc-lane" }
        return shown.map { row in
            "\(row.id) \(percentText(row.usage.fiveHour))/\(percentText(row.usage.sevenDay))"
        }.joined(separator: "  ")
    }
}
