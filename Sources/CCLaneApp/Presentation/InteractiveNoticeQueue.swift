import Foundation
import os
import CCLaneKit

/// 앱이 받는 대화형 레인 알림 하나. 스케줄러·watchdog 의 알림에 앱이 스스로 내는 둘을 더한다.
enum LaneNotice: Equatable, Sendable {
    case interactive(InteractiveNotice)
    /// 스케줄러 틱이 시작되지 않는 구간이 열렸다.
    case tickSilent(elapsedSeconds: Int)
    /// 레인 핵심이나 런타임을 조립하지 못했다. 사유는 실패한 오류 사례의 이름이다.
    case runtimeUnavailable(reason: String)
}

/// 한 번 꺼낸 묶음.
struct LaneNoticeBatch: Equatable, Sendable {
    /// 넣은 순서대로.
    let notices: [LaneNotice]
    /// 지난 꺼냄 뒤 넘쳐서 버린 수.
    let dropped: Int

    static let empty = LaneNoticeBatch(notices: [], dropped: 0)
}

/// 대화형 레인 알림의 싱크. 잠금 하나 아래의 유한 버퍼다.
///
/// 래치 게이트가 메모리 잠금을 쥔 채 `post` 를 부르고, 런타임 조립은 메인에서 알림을 게시하므로, `post` 는
/// 넣기만 한다 — 꺼내지 않고, 메인을 기다리지 않고, 게이트에 닿지 않고, I/O 를 하지 않는다. 꺼낼 일이
/// 예약되지 않았을 때만 주입된 `scheduleDrain` 을 한 번 부르고, 메인의 배출이 `take()` 로 꺼내며 예약 표시를
/// 지운다. 넘치면 메뉴 전용 항목부터 버리고 그 수를 센다.
final class InteractiveNoticeQueue: InteractiveNoticeSink, Sendable {
    static let capacity = 64
    static let droppedEventName = "interactive_notice_dropped"

    private struct State: Sendable {
        var buffer: [LaneNotice] = []
        var dropped = 0
        var drainScheduled = false
        var closed = false
    }

    private let capacity: Int
    private let scheduleDrain: @Sendable () -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// `scheduleDrain` 은 배출을 예약만 하고 곧바로 돌아와야 한다 — 게이트 잠금 아래에서 불릴 수 있다.
    init(capacity: Int = InteractiveNoticeQueue.capacity, scheduleDrain: @escaping @Sendable () -> Void) {
        self.capacity = capacity
        self.scheduleDrain = scheduleDrain
    }

    func post(_ notice: InteractiveNotice) {
        enqueue(.interactive(notice))
    }

    func enqueue(_ notice: LaneNotice) {
        let capacity = self.capacity
        let schedule: Bool = state.withLock { s in
            guard !s.closed else { return false }
            s.buffer.append(notice)
            if s.buffer.count > capacity {
                // 메뉴 전용 가운데 가장 오래된 것부터. 없으면 가장 오래된 것.
                let victim = s.buffer.firstIndex { SchedulerNoticePresentation.surface($0) == .menuOnly } ?? 0
                s.buffer.remove(at: victim)
                s.dropped += 1
            }
            guard !s.drainScheduled else { return false }
            s.drainScheduled = true
            return true
        }
        if schedule { scheduleDrain() }
    }

    /// 쌓인 것을 모두 꺼내고 예약 표시를 지운다. 메인의 배출이 부른다.
    func take() -> LaneNoticeBatch {
        state.withLock { s in
            let batch = LaneNoticeBatch(notices: s.buffer, dropped: s.dropped)
            s.buffer = []
            s.dropped = 0
            s.drainScheduled = false
            return batch
        }
    }

    /// 종료. 이후의 게시는 무시하고 남은 것도 버린다.
    func close() {
        state.withLock { s in
            s.closed = true
            s.buffer = []
            s.dropped = 0
        }
    }

    /// 버린 수를 남길 감사 행. 감사 기록은 배출하는 델리게이트가 한다.
    static func droppedAuditEvent(count: Int) -> AuditEvent {
        AuditEvent(event: droppedEventName, actor: .menubar, fields: ["dropped": .int(count)])
    }
}
