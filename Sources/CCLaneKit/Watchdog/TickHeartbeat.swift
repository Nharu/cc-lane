import Foundation
import os

/// 스케줄러 틱의 심장 박동. 스케줄러가 틱의 시작과 끝을 적고, watchdog 이 잠금만 잡고 읽는다.
///
/// 틱이 오지 않는 것은 멈춤이 아니라 잠자기이거나 스케줄러가 멈춘 것이므로 여기서 재지 않는다.
/// 재는 것은 시작한 틱이 끝나지 않는 시간뿐이다. 마지막 틱의 시작 시각은 적어 두기만 하고, 틱이 오지
/// 않는 것의 판정은 런타임이 한다.
final class TickHeartbeat: Sendable {
    /// 진행 중인 틱.
    struct Beat: Sendable, Equatable {
        let seq: Int64
        /// 시작 시각(`SchedulerClocks.suspending`).
        let startedAt: Duration
    }

    private struct State: Sendable {
        var nextSeq: Int64 = 0
        var running: Beat?
        var completed: Int64 = 0
        var lastBegan: Duration?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {}

    /// 틱을 시작한다. 틱 번호를 돌려준다.
    func begin(at suspending: Duration) -> Int64 {
        state.withLock { s in
            s.nextSeq += 1
            s.running = Beat(seq: s.nextSeq, startedAt: suspending)
            s.lastBegan = suspending
            return s.nextSeq
        }
    }

    /// 틱을 끝낸다. 다른 틱 번호면 무시한다.
    func end(_ seq: Int64) {
        state.withLock { s in
            guard s.running?.seq == seq else { return }
            s.running = nil
            s.completed += 1
        }
    }

    /// 진행 중인 틱. 없으면 `nil`.
    func current() -> Beat? { state.withLock { $0.running } }

    /// 끝난 틱 수.
    var completedTicks: Int64 { state.withLock { $0.completed } }

    /// 마지막으로 시작한 틱의 시작 시각(`SchedulerClocks.suspending`). 틱이 한 번도 없었으면 `nil`.
    var lastBegan: Duration? { state.withLock { $0.lastBegan } }
}
