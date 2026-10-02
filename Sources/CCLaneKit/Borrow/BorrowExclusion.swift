import Foundation

/// 차용 중 변형 배제. 조정자가 레인 잠금을 쥔 채, 데드라인 밖에서 의도 분기 앞에 부른다.
///
/// 차용 기록과 볼트 `pool.json` 만 크기 상한을 둔 판독으로 읽는다. 키체인을 읽지 않고 자식을 띄우지
/// 않으며 flock 도 발행도 하지 않는다 — 데드라인 밖이라 여기서 막히면 어떤 상한도 끊지 못한다.
///
/// 차용 의도 셋은 언제나 지나간다. 무엇을 할지는 차용 메커니즘이 기록 단계로 정한다.
package struct BorrowExclusion: Sendable {
    /// 풀 판독 상한. 풀은 계정 수십 개를 담아도 수 KiB 다.
    static let poolReadLimit = 256 * 1024

    /// 차용이 일어나는 레인. 홈은 대화형 예약 `cc` 행이므로 차용 기록이 쥐는 레인은 언제나 이것이다.
    static let borrowLane = LaneID.cc

    /// 볼트의 `pool.json`. 경로는 주입만 받는다.
    package let poolFile: URL

    package init(poolFile: URL) {
        self.poolFile = poolFile
    }

    /// 다른 레인이 지금 어느 계정에 묶여 있는지.
    enum PoolBinding: Equatable {
        case bound(slug: String)
        /// 풀은 읽었으나 그 레인의 바인딩이 없다.
        case unbound
        /// 풀을 읽을 수 없다.
        case unreadable
    }

    /// 거부면 그 결함, 통과면 `nil`.
    func check(_ intent: MutationIntent, record: BorrowRecordRead) -> MutationFault? {
        Self.decide(intent, record: record, binding: readBinding)
    }

    /// 판정 본체. 풀은 다른 레인의 `migrate` 를 판정할 때만 읽는다.
    static func decide(_ intent: MutationIntent, record: BorrowRecordRead,
                       binding: (LaneID) -> PoolBinding) -> MutationFault? {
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
        // 홈과 고정 목록의 계정 id. 슬러그와 인벤토리 id 는 같은 이름 문법이라 축자로 견준다.
        var touched = Set(held.donor?.group.map(\.id) ?? [])
        if let home = held.home { touched.insert(home) }

        switch intent {
        case .rebind(let lane, let targetSlug):
            if lane == borrowLane { return refusal }
            return touched.contains(targetSlug) ? refusal : nil
        case .rollback:
            // 레인 `cc` 는 차용 중이고, 다른 레인의 롤백은 되돌릴 대상 계정을 미리 알 수 없다.
            return refusal
        case .migrate(let lane):
            if lane == borrowLane { return refusal }
            switch binding(lane) {
            case .bound(let slug):
                return touched.contains(slug) ? refusal : nil
            case .unbound, .unreadable:
                // 옮길 계정을 모른다. 그룹에 닿는지 가를 수 없으므로 닿는 것으로 본다.
                return refusal
            }
        case .refresh(let slug):
            return touched.contains(slug) ? refusal : nil
        case .borrow, .unborrow, .reconcileBorrow:
            return nil
        }
    }

    private func readBinding(_ lane: LaneID) -> PoolBinding {
        let data: Data
        switch BoundedFileRead.read(poolFile, limit: Self.poolReadLimit) {
        case .contents(let contents):
            data = contents
        case .oversize, .unavailable:
            return .unreadable
        }
        guard let pool = try? PoolFile.decode(data) else { return .unreadable }
        guard let found = pool.bindings.first(where: { $0.lane == lane.rawValue }) else { return .unbound }
        return .bound(slug: found.slug)
    }
}
