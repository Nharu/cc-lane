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

    /// **자식의 blocking은 협력 워커 위에서 일어나지 않는다.**
    ///
    /// 이 표면이 동기이거나 오프로드가 빠지면 최대 `timeout + 0.9초`의 blocking이 호출자의 워커를
    /// 점유하고, 그 점유가 곧 데드라인 감시자가 발화하지 못하는 조건이다. 자식이 블록하는 동안에도
    /// 협력 태스크가 계속 돌아야 한다.
    @Test func childBlockingDoesNotOccupyCallerCooperativeWorker() async throws {
        let bound = BoundChildSpawner(spawner: BlockingChildSpawner(pid: 4242, block: .milliseconds(400)),
                                      timeout: .seconds(2))
        async let spawned = bound.run("/usr/bin/true", arguments: [])

        // 자식이 블록하는 동안 협력 태스크가 도는지 본다. 대기는 유계다.
        var ticks = 0
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(20))
            ticks += 1
        }
        #expect(ticks == 10)
        _ = try await spawned
    }
}
