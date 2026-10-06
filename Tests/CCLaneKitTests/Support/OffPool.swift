import Foundation
import Testing

/// 동기 blocking 본문을 협력 스레드풀 밖의 전용 `Thread`에서 돌리고 그 완료를 continuation으로 잇는다.
///
/// 협력 풀 폭이 1인 실행(`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`)에서는 테스트 하나가 워커 위에서
/// 동기로 멈추는 동안 같은 프로세스의 어떤 테스트도 재개하지 못하고, 무관한 벽시계 단언이 굶어
/// 빨개진다. `BoundChildSpawner.run`과 `InheritingSpawn.run`이 지키는 규칙을 테스트의 자식 프로세스
/// 기동·대기·폴링 전반에 적용하는 공용 통로다.
///
/// 두 가지를 본문 안에서 끝낸다.
/// - **시간 측정.** 재개 홉이 측정 구간에 섞이면 재는 창이 달라진다. 동기 호출의 소요를 단언하는
///   테스트는 시작·끝 시각을 모두 본문 안에서 찍어 값으로 돌려받는다.
/// - **판정은 밖에서.** 본문에서 `#expect`·`Issue.record`를 부르지 않는다 — 전용 스레드에는 테스트
///   문맥이 없다.
///
/// 본문은 `Sendable`을 요구하지 않는다. 호출자는 본문이 끝날 때까지 suspend된 채이므로 본문이 잡은
/// 값에 동시에 닿는 쪽이 없다 — 그 불변식이 아래 `Unchecked` 상자의 근거다.
enum OffPool {
    private struct Unchecked<Value>: @unchecked Sendable {
        let value: Value
    }

    static func run<T>(_ name: String = "cc-lane.test.off-pool",
                       _ body: @escaping () throws -> T) async throws -> T {
        let work = Unchecked(value: body)
        let boxed = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Unchecked<T>, any Error>) in
            let thread = Thread {
                do {
                    continuation.resume(returning: Unchecked(value: try work.value()))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            thread.name = name
            thread.stackSize = 512 * 1024
            thread.start()
        }
        return boxed.value
    }

    static func runNonThrowing<T>(_ name: String = "cc-lane.test.off-pool",
                                  _ body: @escaping () -> T) async -> T {
        let work = Unchecked(value: body)
        let boxed = await withCheckedContinuation { (continuation: CheckedContinuation<Unchecked<T>, Never>) in
            let thread = Thread {
                continuation.resume(returning: Unchecked(value: work.value()))
            }
            thread.name = name
            thread.stackSize = 512 * 1024
            thread.start()
        }
        return boxed.value
    }

    /// 시험의 관찰 간격 대기. `Task.sleep`과 같은 일을 하되 깨우는 쪽이 디스패치 타이머다.
    ///
    /// `Task.sleep`의 재개는 태스크가 전용 실행기를 선호해도 먼저 협력 풀을 거친다 — 풀이 포화되면
    /// 그만큼 늦게 깨어난다. continuation 재개는 선호 실행기로 곧장 가므로, `.offPool` 트레이트 아래의
    /// 본문은 이 대기로 풀과 무관하게 깨어난다. 트레이트 밖에서는 `Task.sleep`처럼 풀에서 깨어난다.
    /// 취소를 관측하지 않으므로 유계 폴링의 간격과 구성용 하한에만 쓴다.
    static func pause(_ duration: Duration) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            pauseQueue.asyncAfter(deadline: .now() + duration.asSeconds) { continuation.resume() }
        }
    }

    private static let pauseQueue = DispatchQueue(label: "cc-lane.test.off-pool.pause")

    /// 결과 관찰 태스크를 협력 풀 밖의 전용 실행기에서 띄운다.
    ///
    /// 태스크 실행기 선호는 구조적 자식에게만 물려지고 비구조 태스크(`Task {}`·`Task.detached {}`)에는
    /// 물려지지 않는다 — `.offPool` 아래에서 띄워도 관찰자는 협력 풀에서 재개하므로, 풀이 다른 시험에
    /// 포화되면 유계 대기가 변형의 종단이 아니라 풀 대기를 재게 된다. 구조적 자식은 범위가 끝날 때
    /// 암묵적으로 기다려 종단하지 않는 결과에서 실패 대신 hang이 되므로 쓰지 않고, 선호를 명시해 띄운다.
    /// 관찰자마다 새 실행기라 두 관찰자가 서로 줄 서지 않는다. 태스크 실행기 선호가 macOS 15부터라
    /// 그 아래에서는 `Task.detached`로 띄운다.
    static func observe(_ body: @escaping @Sendable () async -> Void) {
        if #available(macOS 15, *) {
            Task(executorPreference: ObserverExecutor()) { await body() }
        } else {
            Task.detached { await body() }
        }
    }
}

/// 시험 본문을 협력 스레드풀 밖의 전용 직렬 큐에서 돌리는 트레이트.
///
/// 본문이 그 큐를 실행기로 선호하므로 액터에서의 반환과 continuation 재개가 그 큐로 곧장 돌아온다.
/// 같은 프로세스의 다른 시험이 협력 풀을 붙잡고 있어도 본문의 벽시계 관찰이 그만큼 밀리지 않는다 —
/// 시간 창은 그대로 두고 관찰자만 풀에서 떼어 내는 격리다. 본문의 대기는 `Task.sleep`이 아니라
/// `OffPool.pause`여야 한다. 태스크 실행기 선호가 macOS 15부터라 그 아래에서는 본문을 그대로 돌린다.
struct OffPoolTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        guard testCase != nil, #available(macOS 15, *) else {
            try await function()
            return
        }
        // 시험마다 새 큐다. 한 큐를 나누면 병렬로 도는 시험들이 서로의 관찰을 줄 세운다.
        try await withTaskExecutorPreference(ObserverExecutor()) { try await function() }
    }
}

extension Trait where Self == OffPoolTrait {
    /// `OffPoolTrait`.
    static var offPool: Self { Self() }
}

/// 받은 잡을 자기 직렬 큐에서 돌리는 태스크 실행기.
@available(macOS 15, *)
private final class ObserverExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "cc-lane.test.observer")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}
