import Foundation
import os

/// 변형 진행 타임스탬프의 actor 격리 밖 미러. 독자는 정확히 둘 — watchdog(매 틱)과 종료 경로 — 둘 다
/// non-blocking이어야 관측하려는 멈춘 변형 뒤에 큐잉되지 않는다. actor 격리 읽기는 멈춘 변형 뒤 수 초
/// 블록되지만 이 미러 읽기는 즉시 반환한다.
///
/// 개시 시각은 **락 취득 이전**에 찍힌다. 취득 이후에 찍으면 락을 기다리는 구간이 watchdog에게
/// 보이지 않아, 다른 프로세스가 락을 붙들고 있는 동안 이 프로세스는 "아무 변형도 진행 중이 아님"으로
/// 보고된다 — 관측하려던 바로 그 정체가 사각지대에 들어간다.
package final class MutationClock: Sendable {
    private let state = OSAllocatedUnfairLock<Date?>(initialState: nil)

    package init() {}

    /// 코디네이터 내부: 변형 개시 시각 기록(락 대기 포함).
    func markStarted(_ t: Date) { state.withLock { $0 = t } }

    /// 코디네이터 내부: 변형 종료.
    func markFinished() { state.withLock { $0 = nil } }

    /// 독자 API. 액터에 진입/디스패치/락 취득하지 않는다. non-nil ⇒ 변형 in-flight.
    package func inFlightSince() -> Date? { state.withLock { $0 } }
}

/// 앱 종료 경로에서 호출. 절대 액터에 진입하지 않고 out-of-actor 미러만 폴링한다.
/// 변형이 in-flight면 짧은 고정 유예 동안 durable 지점 도달을 기다린 뒤 무조건 반환한다 —
/// 나머지는 커널이 한다(flock crash-exact). 우아한 "in-flight 대기"는 멈춤을 유일한 탈출구로
/// 전파해 종료가 곧 치료약인 순간 앱을 종료 불가로 만들기 때문에 하지 않는다.
package func shutdownDrain(grace: Duration, clock: MutationClock, now: @Sendable () -> Date) {
    guard clock.inFlightSince() != nil else { return }
    let deadline = now().addingTimeInterval(grace.asTimeInterval)
    while now() < deadline {
        if clock.inFlightSince() == nil { return }
        Thread.sleep(forTimeInterval: 0.005)
    }
}

extension Duration {
    /// Duration을 초 단위 TimeInterval로 환산.
    var asTimeInterval: TimeInterval {
        let c = components
        return Double(c.seconds) + Double(c.attoseconds) / 1_000_000_000_000_000_000
    }
}
