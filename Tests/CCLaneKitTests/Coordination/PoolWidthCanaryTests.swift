import Testing
import Foundation
import CCLaneKit

/// 협력 스레드풀의 **유효 폭**을 재는 카나리.
///
/// 폭을 좁히는 환경변수가 무력화되면 그 변수에 기대는 게이트가 조용히 무의미해진다 — 게이트는
/// 계속 초록인데 재려던 조건이 사라진다. 이 프로브가 그 무력화를 관측 가능하게 만든다.
@Suite struct PoolWidthCanaryTests {

    /// 취소 불응 blocking 바디의 **동시 진입 최대치**를 잰다. 블록된 워커는 보충되지 않으므로
    /// peak이 곧 유효 폭이다.
    private func measurePeakConcurrency(tasks: Int, hold: Duration) async -> Int {
        let meter = ConcurrencyMeter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<tasks {
                group.addTask {
                    meter.enter()
                    blockUncancellably(for: hold)
                    meter.leave()
                }
            }
        }
        return meter.peak
    }

    /// **테스트는 판정하지 않는다.** 프로브 건전성만 단언하고 3조건 비교는 워크플로가 한다 —
    /// 판정을 여기 넣으면 빨간불이 "데드라인 회귀"인지 "카나리 붕괴"인지 구별되지 않는다.
    ///
    /// 출력은 기계 판독 1줄이다. `cores`는 로그 전용이며 판정에 쓰지 않는다 — 폭을 1로 좁힌
    /// 실행에서도 코어 수는 그대로 보고되므로 폭의 대리값이 될 수 없다.
    @Test func poolWidthProbeEmitsMachineReadableLine() async {
        let tasks = 24
        let peak = await measurePeakConcurrency(tasks: tasks, hold: .milliseconds(120))
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let strict = ProcessInfo.processInfo.environment["LIBDISPATCH_COOPERATIVE_POOL_STRICT"] == "1" ? 1 : 0
        print("CC_LANE_POOL_WIDTH width=\(peak) threads=\(tasks) cores=\(cores) strict=\(strict)")
        #expect(peak >= 1, "프로브가 동시 진입을 한 건도 관측하지 못했다")
    }
}

/// 동시 진입 수와 그 최대치를 세는 계수기.
final class ConcurrencyMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private var maximum = 0

    func enter() {
        lock.lock()
        current += 1
        maximum = max(maximum, current)
        lock.unlock()
    }

    func leave() { lock.lock(); current -= 1; lock.unlock() }

    var peak: Int { lock.lock(); defer { lock.unlock() }; return maximum }
}
