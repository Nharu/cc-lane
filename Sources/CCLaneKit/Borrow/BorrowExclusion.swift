import Foundation

/// 차용 중 변형 배제. 조정자가 레인 잠금을 쥔 채, 데드라인 밖에서 의도 분기 앞에 부른다.
///
/// 받은 차용 기록만으로 판정한다. 파일도 키체인도 읽지 않고 자식을 띄우지 않으며 flock 도 발행도 하지
/// 않는다 — 데드라인 밖이라 여기서 막히면 어떤 상한도 끊지 못한다.
///
/// 차용 의도 셋은 언제나 지나간다. 무엇을 할지는 차용 메커니즘이 기록 단계로 정한다.
package struct BorrowExclusion: Sendable {
    package init() {}

    /// 거부면 그 결함, 통과면 `nil`.
    func check(_ intent: MutationIntent, record: BorrowRecordRead) -> MutationFault? {
        Self.decide(intent, record: record)
    }

    /// 판정 본체.
    static func decide(_ intent: MutationIntent, record: BorrowRecordRead) -> MutationFault? {
        switch intent {
        case .borrow, .unborrow, .reconcileBorrow:
            return nil
        case .rebind, .rollback, .migrate, .refresh:
            break
        }

        let held: BorrowRecord
        switch record {
        case .absent:
            return nil
        case .corrupt:
            // 단계도 그룹도 모르므로 무엇이 그룹에 닿는지 가를 수 없다. 차용 외 의도를 모두 막는다.
            return .laneHeldByBorrow(nil)
        case .valid(let record):
            guard record.phase != .none else { return nil }
            held = record
        }

        let refusal = MutationFault.laneHeldByBorrow(held.phase)
        switch intent {
        case .rebind, .rollback, .migrate:
            // 레인은 차용 중이다.
            return refusal
        case .refresh(let slug):
            // 홈과 고정 목록의 계정 id. 슬러그와 인벤토리 id 는 같은 이름 문법이라 축자로 견준다.
            var touched = Set(held.donor?.group.map(\.id) ?? [])
            if let home = held.home { touched.insert(home) }
            return touched.contains(slug) ? refusal : nil
        case .borrow, .unborrow, .reconcileBorrow:
            return nil
        }
    }
}
