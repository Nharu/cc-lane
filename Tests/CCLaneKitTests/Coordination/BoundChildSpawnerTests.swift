import Testing
import Foundation
import CCLaneKit

@Suite struct BoundChildSpawnerTests {
    /// 성공 반환 경로에서 pid가 미러에서 제거된다.
    @Test func successPathReleasesPid() async throws {
        let tracker = ChildProcessTracker()
        let bound = BoundChildSpawner(spawner: NoopChildSpawner(pid: 55), timeout: .seconds(2), tracker: tracker)
        #expect(tracker.inFlightPids().isEmpty)
        _ = try await bound.run("/usr/bin/true", arguments: [])
        #expect(tracker.inFlightPids().isEmpty)
    }

    /// throw 경로에서도 제거된다 — 빠뜨리면 유령 항목이 남아 미러가 단조 증가하고,
    /// 이미 끝난 spawn의 낡은 pid(커널이 재사용했을 값)가 보고된다.
    @Test func throwPathReleasesPid() async {
        let tracker = ChildProcessTracker()
        let bound = BoundChildSpawner(spawner: ThrowingChildSpawner(pid: 777), timeout: .seconds(2), tracker: tracker)
        await #expect(throws: ThrowingChildSpawner.Boom.self) {
            _ = try await bound.run("/usr/bin/true", arguments: [])
        }
        #expect(tracker.inFlightPids().isEmpty)
    }

    /// 바인딩된 timeout이 감싼 conformer에 그대로 전달된다(dead knob이 아니다).
    @Test func boundTimeoutReachesWrappedSpawner() async throws {
        let recorder = TimeoutRecordingSpawner()
        let bound = BoundChildSpawner(spawner: recorder, timeout: .milliseconds(1234), tracker: ChildProcessTracker())
        _ = try await bound.run("/usr/bin/true", arguments: [])
        #expect(recorder.timeouts == [.milliseconds(1234)])
    }

    /// 미러는 참조 타입이라 struct 복사본 사이에서 발산하지 않는다.
    @Test func trackerIsSharedAcrossCopies() async throws {
        let tracker = ChildProcessTracker()
        let bound = BoundChildSpawner(spawner: BlockingChildSpawner(pid: 99, block: .zero),
                                      timeout: .seconds(1), tracker: tracker)
        let copy = bound
        _ = try await copy.run("/usr/bin/true", arguments: [])
        // 복사본을 통해 돈 등록/해제가 원본이 들고 있던 같은 미러에 반영된다.
        #expect(tracker.inFlightPids().isEmpty)
    }

    /// tracker를 몰라도 seam을 조립할 수 있다 — 하류가 자기 mechanism을 테스트하려면 이 경로가 필요하다.
    @Test func convenienceInitializerNeedsNoTracker() async throws {
        let bound = BoundChildSpawner(spawner: NoopChildSpawner(pid: 12), timeout: .seconds(1))
        let result = try await bound.run("/usr/bin/true", arguments: [])
        #expect(result.pid == 12)
    }

    /// **자식의 blocking은 호출자의 협력 워커 위에서 일어나지 않는다.**
    ///
    /// 이 표면이 동기이거나 오프로드가 빠지면 최대 `timeout + 0.9초`의 blocking이 호출자의 워커를
    /// 점유하고, 그 점유가 곧 데드라인 감시자가 발화하지 못하는 조건이다.
    ///
    /// **판정을 스레드 동일성으로 한다.** 앞선 판본은 `for _ in 0..<10` 안에서 센 `ticks == 10`을
    /// 유일한 단언으로 삼았는데, 그 값은 반복 횟수라 **어떤 구현에서도 10**이었다. 시간 상한도
    /// 없어 「협력 태스크가 계속 돌았는가」를 재는 술어가 실질적으로 없었고, 오프로드를 제거해도
    /// 스위트가 초록이었다. 벽시계를 더하는 것으로는 부족하다 — 협력 풀 폭이 넓은 실행에서는
    /// 오프로드가 사라져도 호출자 태스크가 다른 워커에서 계속 돌기 때문이다. 스레드 동일성은
    /// 폭에 의존하지 않으므로 러너와 개발 기기가 같은 것을 잰다.
    @Test func childBlockingDoesNotOccupyCallerCooperativeWorker() async throws {
        let recorder = ThreadRecordingSpawner(block: .milliseconds(200))
        let bound = BoundChildSpawner(spawner: recorder, timeout: .seconds(2))

        // `async let`으로 감싸지 않는다 — 자식 태스크로 보내면 blocking이 그 태스크의 워커에서
        // 일어나 이 스레드와 다른 것이 당연해지고, 오프로드가 없어도 동일성 비교가 통과한다.
        let caller = currentThreadIdentity()
        _ = try await bound.run("/usr/bin/true", arguments: [])

        let ran = try #require(recorder.runThread, "스포너가 호출되지 않았다")
        #expect(ran != caller, "자식 blocking이 호출자 스레드에서 일어났다 — 오프풀 오프로드가 없다")
    }
}
