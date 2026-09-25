import Testing
import Foundation
import CCLaneKit

@Suite struct MutationClockTests {
    @Test func idleClockHasNoInFlight() {
        let clock = MutationClock()
        #expect(clock.inFlightSince() == nil)
    }

    @Test func shutdownDrainReturnsImmediatelyWhenIdle() {
        let clock = MutationClock()
        let start = Date()
        shutdownDrain(grace: .seconds(5), clock: clock, now: { Date() })
        #expect(Date().timeIntervalSince(start) < 1.0)   // idle면 grace를 기다리지 않는다
    }
}
