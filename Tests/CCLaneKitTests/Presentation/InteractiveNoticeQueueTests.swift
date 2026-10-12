import Testing
import Foundation
@testable import CCLaneKit

/// 배출 예약을 세기만 하고 배출하지 않는 썽크.
private final class DrainRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    func record() { lock.lock(); calls += 1; lock.unlock() }

    var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
}

// 대화형 레인 알림 큐 — 유한 버퍼의 버림 순서, 게시자를 막지 않는 싱크, 배출 예약 한 번.
@Suite struct InteractiveNoticeQueueTests {
    private let trash = FixtureTrash()

    private static func slugs(_ batch: LaneNoticeBatch) -> [String] {
        batch.notices.compactMap {
            if case .interactive(.laneBoundToUnreserved(let slug)) = $0 { return slug }
            return nil
        }
    }

    /// 메뉴 전용 알림을 용량 넘게 넣고 래치 알림 하나를 섞으면, 래치 알림이 남고 버림 수가 오른다.
    @Test func overflowDropsMenuOnlyBeforeBanners() {
        let drains = DrainRecorder()
        let queue = InteractiveNoticeQueue { drains.record() }
        let incident = UUID()
        for i in 0..<10 { queue.post(.laneBoundToUnreserved(slug: "s\(i)")) }
        queue.post(.latched(incident: incident, kind: .rollbackStateUnknown))
        let capacity = InteractiveNoticeQueue.capacity
        for i in 10..<(capacity + 20) { queue.post(.laneBoundToUnreserved(slug: "s\(i)")) }

        let batch = queue.take()
        #expect(batch.notices.count == capacity)
        #expect(batch.dropped == 21)
        #expect(batch.notices.contains(.interactive(.latched(incident: incident, kind: .rollbackStateUnknown))))
        // 메뉴 전용 가운데 가장 오래된 것부터 버렸다.
        #expect(Self.slugs(batch) == (21..<(capacity + 20)).map { "s\($0)" })
        #expect(drains.count == 1)
    }

    /// 배너 알림만 남았을 때는 가장 오래된 배너를 버린다.
    @Test func overflowWithOnlyBannersDropsTheOldest() {
        let queue = InteractiveNoticeQueue(capacity: 3) {}
        for target in ["a", "b", "c", "d"] { queue.post(.swapRolledBack(target: target)) }
        let batch = queue.take()
        #expect(batch.notices == ["b", "c", "d"].map { .interactive(.swapRolledBack(target: $0)) })
        #expect(batch.dropped == 1)
    }

    /// 배출 예약은 꺼낼 때까지 한 번이다. 꺼내면 예약 표시가 지워진다.
    @Test func drainIsScheduledOncePerTake() {
        let drains = DrainRecorder()
        let queue = InteractiveNoticeQueue { drains.record() }
        queue.post(.noCandidate)
        queue.enqueue(.tickSilent(elapsedSeconds: 120))
        #expect(drains.count == 1)
        #expect(queue.take().notices == [.interactive(.noCandidate), .tickSilent(elapsedSeconds: 120)])
        #expect(queue.take() == .empty)
        queue.enqueue(.runtimeUnavailable(reason: "legacy_field_rejected"))
        #expect(drains.count == 2)
    }

    /// 닫힌 뒤의 게시는 무시하고 배출도 예약하지 않는다.
    @Test func closedQueueIgnoresPosts() {
        let drains = DrainRecorder()
        let queue = InteractiveNoticeQueue { drains.record() }
        queue.post(.noCandidate)
        queue.close()
        queue.post(.sessionOpen)
        queue.enqueue(.tickSilent(elapsedSeconds: 120))
        #expect(queue.take() == .empty)
        #expect(drains.count == 1)
    }

    /// 버린 수의 감사 행.
    @Test func droppedAuditRowCarriesTheCount() {
        let event = InteractiveNoticeQueue.droppedAuditEvent(count: 7)
        #expect(event.event == "interactive_notice_dropped")
        #expect(event.fields == ["dropped": .int(7)])
    }

    /// 메인 액터가 세마포어에 묶인 동안 배경 큐에서 1000번 게시해도 합쳐 50 ms 안에 돌아오고, 배출 예약은
    /// 한 번이며, 뒤에 꺼내면 용량 안의 항목이 순서대로 나온다.
    @Test func postsReturnWhileMainIsBlocked() async throws {
        let drains = DrainRecorder()
        let queue = InteractiveNoticeQueue { drains.record() }
        let mainBlocked = DispatchSemaphore(value: 0)
        let releaseMain = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            mainBlocked.signal()
            releaseMain.wait()
        }
        let elapsed: Duration = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                guard mainBlocked.wait(timeout: .now() + 10) == .success else {
                    continuation.resume(returning: .seconds(3600))
                    return
                }
                let clock = ContinuousClock()
                let start = clock.now
                for i in 0..<1000 { queue.post(.laneBoundToUnreserved(slug: "s\(i)")) }
                let took = clock.now - start
                releaseMain.signal()
                continuation.resume(returning: took)
            }
        }
        #expect(elapsed < .milliseconds(50))
        #expect(drains.count == 1)
        let batch = queue.take()
        #expect(batch.dropped == 1000 - InteractiveNoticeQueue.capacity)
        #expect(Self.slugs(batch) == ((1000 - InteractiveNoticeQueue.capacity)..<1000).map { "s\($0)" })
    }

    /// 통합 경우: 실제 큐를 싱크로 둔 실제 래치 게이트를 보고 경로로 건다. `report` 가 돌아오고, 배출 예약이
    /// 한 번 기록되되 불리지 않으며, 게이트가 걸린다 — 게이트 잠금 아래에서 메인으로 재진입하지 않는다.
    @Test func gateEngagesThroughTheQueueWithoutADrain() throws {
        let vault = testTemporaryRoot.appendingPathComponent("cc-lane-notice-queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        trash.track(vault)
        let paths = SchedulerPaths(vaultRoot: vault)
        try paths.ensureDirectory()
        let drains = DrainRecorder()
        let queue = InteractiveNoticeQueue { drains.record() }
        let io = ManualLatchIO()
        let gate = SafeIdleGate.load(store: SafeIdleLatchStore(paths: paths), audit: InMemoryAuditLog(),
                                     notices: NoticeGate(sink: queue), now: Date.init, io: io)
        let fault = MutationFault.rollbackFailedStateUnknown(
            RollbackFailure(lane: .cc, stage: "restore", cause: .other("injected")))

        gate.report(.fault(fault), from: .scheduler)
        io.drain()

        guard case .engaged(let incident, _, _) = gate.state else {
            Issue.record("게이트가 걸리지 않았다"); return
        }
        #expect(incident.kind == .rollbackStateUnknown)
        #expect(drains.count == 1)
        let batch = queue.take()
        #expect(batch.notices.contains(.interactive(.latched(incident: incident.id, kind: .rollbackStateUnknown))))
    }
}
