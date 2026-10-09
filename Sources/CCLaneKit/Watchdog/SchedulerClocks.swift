import Foundation

/// 스케줄러와 watchdog 이 읽는 세 시계.
///
/// 셋은 잠자기에서 다르게 움직인다. 벽시계는 epoch 비교에만 쓰고, 지속 시간은 잠자는 동안 멈추는
/// `suspending` 으로, 입력의 신선도와 깨어남은 잠을 세는 `continuous` 로 잰다. 두 단조 시계는 원점이
/// 아니라 차이만 의미가 있다.
package protocol SchedulerClocks: Sendable {
    /// epoch 전용.
    func wall() -> Date
    /// 잠자는 동안 멈춘다. W1·W3·「진전 없는 대기」의 지속을 잰다.
    func suspending() -> Duration
    /// 잠을 센다. 신선도 가드와 깨어남 감지에 쓴다.
    func continuous() -> Duration
}

/// 시스템 시계. 두 단조 시계는 만든 순간을 원점으로 잰다.
package struct SystemSchedulerClocks: SchedulerClocks {
    private let suspendingOrigin: SuspendingClock.Instant
    private let continuousOrigin: ContinuousClock.Instant

    package init() {
        suspendingOrigin = SuspendingClock.now
        continuousOrigin = ContinuousClock.now
    }

    package func wall() -> Date { Date() }

    package func suspending() -> Duration { SuspendingClock.now - suspendingOrigin }

    package func continuous() -> Duration { ContinuousClock.now - continuousOrigin }
}

extension Duration {
    /// 초 단위 실수. 감사 필드와 비교에 쓴다.
    var schedulerSeconds: Double {
        let c = components
        return Double(c.seconds) + Double(c.attoseconds) / 1_000_000_000_000_000_000
    }
}
