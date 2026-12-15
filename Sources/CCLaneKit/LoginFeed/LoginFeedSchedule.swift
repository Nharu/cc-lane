import Foundation

// 상주 발행 루프의 시간 규칙.
//
// 틱 주기는 발행 주기에서, 원격 간격 하한과 배치 마감은 판정기 정책에서 유도하고 여기 숫자로 다시 적지
// 않는다 — 정책값이 바뀌면 루프의 원격 주기가 함께 따라간다. 이 파일만의 상수는 수명 상한·판정 나이
// 창·감시견·폴·수명 잠금 재시도·앞쓰기 표지 한도다.
//
// 벽시계는 원장에 남는 시각과 발행 시각에만 쓴다. 수명 안의 원격 기한·수명 상한은 잠자기를 포함하는
// 단조 시계로 재고, 감시견은 잠자기를 빼는 단조 시계로 잰다 — 벽시계가 뒤로 걸려도 원격 주기와 수명
// 종료가 그만큼 밀리지 않고, 잠자기에서 깬 직후의 감시견이 잔 시간을 막힘으로 읽지 않는다.

/// 루프가 읽는 시계 셋. 단조 시계 둘은 임의의 기점에서 지난 시간이다.
package struct LoginFeedClocks: Sendable {
    let wall: @Sendable () -> Date
    /// 잠자기를 포함한다. 틱·원격 기한·수명 상한.
    let continuous: @Sendable () -> Duration
    /// 잠자기를 뺀다. 감시견.
    let uptime: @Sendable () -> Duration

    package init(wall: @escaping @Sendable () -> Date, continuous: @escaping @Sendable () -> Duration,
                 uptime: @escaping @Sendable () -> Duration) {
        self.wall = wall
        self.continuous = continuous
        self.uptime = uptime
    }

    /// 프로덕션 시계. 단조 시계의 기점은 이 값을 만든 순간이다.
    package static func system() -> LoginFeedClocks {
        let continuousOrigin = ContinuousClock.now
        let uptimeOrigin = SuspendingClock.now
        return LoginFeedClocks(wall: { Date() },
                               continuous: { continuousOrigin.duration(to: .now) },
                               uptime: { uptimeOrigin.duration(to: .now) })
    }
}

/// 원장의 전역 원격 배치 표지. 정수 밀리초.
struct LoginFeedRemoteBatch: Sendable, Equatable {
    var startedAt: Int64?
    var finishedAt: Int64?
}

/// 앞 틱이 온 순간.
struct LoginFeedTickMark: Sendable, Equatable {
    let wall: Date
    let continuous: Duration
}

struct LoginFeedSchedule: Sendable {
    /// 수명 상한. 이 뒤로는 원격 기한에 시작한 배치가 끝날 때 끝난다.
    static let lifetime: Duration = .seconds(3600)
    /// 판정 나이 창. 라우터의 신선도와 배치 마감을 더한 값이다.
    static let ageWindow: Duration = .seconds(300)
    /// 발행이 이만큼 한 번도 끝나지 않으면 감시견이 수명을 끝낸다.
    static let watchdog: Duration = .seconds(180)
    static let poll: Duration = .seconds(5)
    /// 수명 잠금의 재시도 예산. 등록기가 옛 수명을 내리는 시간보다 길다.
    static let lockBudget: Duration = .seconds(10)
    /// 원격 배치 시작 표지의 내구 쓰기가 이보다 오래 걸리면 그 배치는 presence 로 한다.
    static let markerLimit: Duration = .seconds(5)

    /// 틱 주기. 정책과 무관하다 — 정책이 없는 수명도 틱마다 발행한다.
    static let tick: Duration = .seconds(PublishSchedule.intervalSeconds)
    /// 사용량 수집 회차의 주기. 발행 틱과 같다.
    static let collectionPeriod: Duration = tick
    /// 수집 회차 한 번의 시간 상한. 감시견에서 틱 하나를 뺀 값이라 회차 하나가 감시견보다 먼저 끝난다.
    static let collectionRoundLimit: Duration = watchdog - tick
    /// 원격 배치 사이의 간격 — 앞 원격 배치 완료부터 잰다.
    let spacing: Duration
    let batchDeadline: Duration

    init(policy: LoginJudgePolicy) {
        spacing = policy.minRemoteSpacing
        batchDeadline = policy.batchDeadline
    }

    /// 끝나지 못한 배치의 시작이나 원장 적재에서 잰 간격. 배치가 마감까지 가도 한 계정의 송신 시각에서
    /// 간격 하한을 지킨다.
    var unfinishedSpacing: Duration { spacing + batchDeadline }

    /// 원장 적재 때 한 번 정하는 첫 원격 기한(벽시계). 표지는 이미 적재 시각 이하로 깎인 값이다.
    func firstRemoteDeadline(marker: LoginFeedRemoteBatch, loadedAt: Date) -> Date {
        if let finished = marker.finishedAt, finished >= (marker.startedAt ?? finished) {
            return loginDate(milliseconds: finished).addingTimeInterval(loginInterval(spacing))
        }
        if let started = marker.startedAt {
            return loginDate(milliseconds: started).addingTimeInterval(loginInterval(unfinishedSpacing))
        }
        return loadedAt.addingTimeInterval(loginInterval(unfinishedSpacing))
    }

    /// 벽시계 기한을 적재 순간의 연속 시계 값에 붙여 단조 기한으로 한 번 바꾼다.
    func continuousDeadline(_ deadline: Date, loadedAt: Date, loadedContinuous: Duration) -> Duration {
        loadedContinuous + .seconds(deadline.timeIntervalSince(loadedAt))
    }

    /// 수명 안의 다음 원격 기한 — 앞 원격 완료(단조)에서 간격만큼 뒤.
    func nextRemoteDeadline(completedAt continuous: Duration) -> Duration {
        continuous + spacing
    }

    /// 벽시계로든 연속 시계로든 앞 틱에서 틱 주기가 지났으면 틱이다. 첫 폴은 언제나 틱이다.
    static func isTick(wall: Date, continuous: Duration, previous: LoginFeedTickMark?) -> Bool {
        guard let previous else { return true }
        return wall.timeIntervalSince(previous.wall) >= loginInterval(tick)
            || continuous - previous.continuous >= tick
    }

    static func isLifetimeOver(started: Duration, now: Duration) -> Bool {
        now - started >= lifetime
    }

    /// `0 ≤ 지금 − observedAt ≤ 나이 창`. 밀리초로 잰다.
    static func isFresh(observedAt: Int64, now: Date) -> Bool {
        let age = loginMilliseconds(now) - observedAt
        return age >= 0 && age <= ageWindow.components.seconds * 1000
    }
}
