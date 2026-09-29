import Foundation

// 협력 스레드풀의 **유효 폭**을 재는 프로브의 자식 프로세스 본체.
//
// `CCLaneKitTests.PoolWidthCanaryTests`가 이 실행 파일을 띄우고 출력 1줄을 그대로 중계한다. 재는 방법은
// 테스트 번들 안에 있던 것과 같다 — 취소 불응 blocking 바디 24개를 120ms씩 협력 풀에 올리고 동시 진입
// 최대치를 센다. 측정이 별도 프로세스에서 돌므로, 폭 1(`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`) 실행에서
// 24 × 120ms의 독점이 테스트 번들의 유일한 협력 워커가 아니라 이 프로세스의 워커를 차지한다. 환경변수는
// 부모에게서 그대로 물려받으므로 재는 조건은 같다.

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

/// 취소를 관측하지 않는 동기 대기.
func blockUncancellably(for duration: Duration) {
    let seconds = Double(duration.components.seconds)
        + Double(duration.components.attoseconds) / 1_000_000_000_000_000_000
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline { usleep(2000) }
}

/// 취소 불응 blocking 바디의 **동시 진입 최대치**를 잰다. 블록된 워커는 보충되지 않으므로
/// peak이 곧 유효 폭이다.
func measurePeakConcurrency(tasks: Int, hold: Duration) async -> Int {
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

let tasks = 24
let peak = await measurePeakConcurrency(tasks: tasks, hold: .milliseconds(120))
let cores = ProcessInfo.processInfo.activeProcessorCount
let strict = ProcessInfo.processInfo.environment["LIBDISPATCH_COOPERATIVE_POOL_STRICT"] == "1" ? 1 : 0
print("CC_LANE_POOL_WIDTH width=\(peak) threads=\(tasks) cores=\(cores) strict=\(strict)")
