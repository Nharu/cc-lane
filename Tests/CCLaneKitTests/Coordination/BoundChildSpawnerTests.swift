import Testing
import Foundation
import CCLaneKit

@Suite struct BoundChildSpawnerTests {
    /// 성공 반환 경로에서 pid가 미러에서 제거된다.
    @Test func successPathReleasesPid() throws {
        let tracker = ChildProcessTracker()
        let bound = BoundChildSpawner(spawner: NoopChildSpawner(pid: 55), timeout: .seconds(2), tracker: tracker)
        #expect(tracker.inFlightPids().isEmpty)
        _ = try bound.run("/usr/bin/true", arguments: [])
        #expect(tracker.inFlightPids().isEmpty)
    }

    /// throw 경로에서도 제거된다 — 빠뜨리면 유령 항목이 남아 미러가 단조 증가하고,
    /// 이미 끝난 spawn의 낡은 pid(커널이 재사용했을 값)가 보고된다.
    @Test func throwPathReleasesPid() {
        let tracker = ChildProcessTracker()
        let bound = BoundChildSpawner(spawner: ThrowingChildSpawner(pid: 777), timeout: .seconds(2), tracker: tracker)
        #expect(throws: ThrowingChildSpawner.Boom.self) {
            _ = try bound.run("/usr/bin/true", arguments: [])
        }
        #expect(tracker.inFlightPids().isEmpty)
    }

    /// 바인딩된 timeout이 감싼 conformer에 그대로 전달된다(dead knob이 아니다).
    @Test func boundTimeoutReachesWrappedSpawner() throws {
        let recorder = TimeoutRecordingSpawner()
        let bound = BoundChildSpawner(spawner: recorder, timeout: .milliseconds(1234), tracker: ChildProcessTracker())
        _ = try bound.run("/usr/bin/true", arguments: [])
        #expect(recorder.timeouts == [.milliseconds(1234)])
    }

    /// 미러는 참조 타입이라 struct 복사본 사이에서 발산하지 않는다.
    @Test func trackerIsSharedAcrossCopies() throws {
        let tracker = ChildProcessTracker()
        let bound = BoundChildSpawner(spawner: BlockingChildSpawner(pid: 99, block: .zero),
                                      timeout: .seconds(1), tracker: tracker)
        let copy = bound
        _ = try copy.run("/usr/bin/true", arguments: [])
        // 복사본을 통해 돈 등록/해제가 원본이 들고 있던 같은 미러에 반영된다.
        #expect(tracker.inFlightPids().isEmpty)
    }
}
