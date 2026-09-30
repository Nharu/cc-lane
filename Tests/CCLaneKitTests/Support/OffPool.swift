import Foundation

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
}
