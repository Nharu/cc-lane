import Testing
import Foundation
@testable import CCLaneKit

/// 깨어남 감지. 두 시계 차가 ε(2초)를 넘을 때만 잠으로 보고, 시작은 언제나 깨어남이다.
///
/// `#expect` 안에서는 변경 메서드를 부를 수 없으므로 관측 결과를 먼저 받아 둔다.
@Suite struct WakeDetectorTests {
    private static let wall0 = 1_700_000_000.0

    private func mark(_ continuous: Duration, _ suspending: Duration) -> ClockMark {
        ClockMark(continuous: continuous, suspending: suspending)
    }

    @Test func startIsAWake() {
        var detector = WakeDetector()
        let woke = detector.observe(mark(.seconds(100), .seconds(100)), wall: Self.wall0)
        #expect(woke)
        #expect(detector.wakeEpoch == Self.wall0)
    }

    @Test func epsilonIsTwoSeconds() {
        #expect(WakeDetector.epsilon == .seconds(2))
    }

    @Test func gapOfExactlyEpsilonIsNotSleep() {
        var detector = WakeDetector()
        _ = detector.observe(mark(.zero, .zero), wall: Self.wall0)
        // 연속 시계만 30초 + 2초 나아갔다 — 차가 정확히 ε 이다.
        let woke = detector.observe(mark(.seconds(32), .seconds(30)), wall: Self.wall0 + 32)
        #expect(!woke)
        #expect(detector.wakeEpoch == Self.wall0)
    }

    @Test func gapJustOverEpsilonIsSleep() {
        var detector = WakeDetector()
        _ = detector.observe(mark(.zero, .zero), wall: Self.wall0)
        let woke = detector.observe(mark(.seconds(32) + .milliseconds(1), .seconds(30)), wall: Self.wall0 + 32)
        #expect(woke)
        #expect(detector.wakeEpoch == Self.wall0 + 32)
    }

    @Test func steadyTicksAreNotWakes() {
        var detector = WakeDetector()
        _ = detector.observe(mark(.zero, .zero), wall: Self.wall0)
        var wakes = 0
        for step in 1...10 {
            let elapsed = Duration.seconds(30 * step)
            if detector.observe(mark(elapsed, elapsed), wall: Self.wall0 + Double(30 * step)) { wakes += 1 }
        }
        #expect(wakes == 0)
        #expect(detector.wakeEpoch == Self.wall0)
    }

    @Test func sleepIsMeasuredAgainstThePreviousObservationOnly() {
        var detector = WakeDetector()
        _ = detector.observe(mark(.zero, .zero), wall: Self.wall0)
        let slept = detector.observe(mark(.seconds(600), .seconds(30)), wall: Self.wall0 + 600)
        // 잠 뒤의 다음 틱은 새 기준점에서 잰다.
        let next = detector.observe(mark(.seconds(630), .seconds(60)), wall: Self.wall0 + 630)
        #expect(slept)
        #expect(!next)
        #expect(detector.wakeEpoch == Self.wall0 + 600)
    }

    /// 힌트는 다음 관측을 깨어남으로 만들 뿐이고, 한 번 쓰이면 사라진다.
    @Test func noteWakeOnlyAddsInvalidation() {
        var detector = WakeDetector()
        _ = detector.observe(mark(.zero, .zero), wall: Self.wall0)
        detector.noteWake(wall: Self.wall0 + 10)
        #expect(detector.hintPending)
        #expect(detector.wakeEpoch == Self.wall0 + 10)

        let hinted = detector.observe(mark(.seconds(30), .seconds(30)), wall: Self.wall0 + 30)
        #expect(hinted)
        #expect(!detector.hintPending)
        #expect(detector.wakeEpoch == Self.wall0 + 30)
        let after = detector.observe(mark(.seconds(60), .seconds(60)), wall: Self.wall0 + 60)
        #expect(!after)
    }

    /// 힌트가 없어도 시계 쌍이 같은 잠을 잡고, 힌트가 시계 쌍의 판정을 지우지 않는다.
    @Test func missingHintDoesNotHideSleep() {
        var withHint = WakeDetector()
        var withoutHint = WakeDetector()
        _ = withHint.observe(mark(.zero, .zero), wall: Self.wall0)
        _ = withoutHint.observe(mark(.zero, .zero), wall: Self.wall0)
        withHint.noteWake(wall: Self.wall0 + 5)
        let afterSleep = mark(.seconds(900), .seconds(30))
        let hinted = withHint.observe(afterSleep, wall: Self.wall0 + 900)
        let unhinted = withoutHint.observe(afterSleep, wall: Self.wall0 + 900)
        #expect(hinted)
        #expect(unhinted)
        #expect(withHint.wakeEpoch == withoutHint.wakeEpoch)
    }

    /// 벽시계가 뒤로 가도 깨어남 epoch 은 줄지 않는다.
    @Test func wakeEpochNeverMovesBackwards() {
        var detector = WakeDetector()
        _ = detector.observe(mark(.zero, .zero), wall: Self.wall0)
        detector.noteWake(wall: Self.wall0 - 3600)
        #expect(detector.wakeEpoch == Self.wall0)
        let woke = detector.observe(mark(.seconds(30), .seconds(30)), wall: Self.wall0 - 3570)
        #expect(woke)
        #expect(detector.wakeEpoch == Self.wall0)
    }

    @Test func sleptUsesTheSameEpsilon() {
        let before = mark(.seconds(10), .seconds(10))
        #expect(!mark(.seconds(12), .seconds(10)).slept(since: before))
        #expect(mark(.seconds(12) + .nanoseconds(1), .seconds(10)).slept(since: before))
    }
}
