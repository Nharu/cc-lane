import Testing
import Foundation
@testable import CCLaneKit

/// 데드라인 타이머 핸들러가 예정 시각보다 늦게 도는 조건의 회귀 게이트.
///
/// 각 시험은 자기 직렬 큐를 데드라인 큐로 넘기고, 변형을 내기 전에 그 큐를 세마포어로 막는다.
/// 막힌 동안 타이머 핸들러는 돌 수 없으므로 「타이머가 늦는」 조건이 호스트 부하 없이 결정적으로
/// 생긴다. 막는 스레드는 디스패치 큐의 스레드이고 협력 풀이 아니다.
///
/// 만료는 타이머가 도착한 순서가 아니라 스텝 완료 시각과 예정 시각의 비교로 정해져야 한다 — 타이머가
/// 늦어도 결과는 타이머가 제때 발화했을 때와 같아야 한다.
@Suite(.offPool) struct DeadlineLateFireTests {
    private let trash = FixtureTrash()

    private func makeVault() throws -> URL {
        let vault = testTemporaryRoot
            .appendingPathComponent("cc-lane-late-fire-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        return trash.track(vault)
    }

    private func makeCoordinator(_ mechanism: FakeMutationMechanism,
                                 stuckDeadline: Duration,
                                 deadlineQueue: DispatchQueue) throws -> MutationCoordinator {
        let vault = try makeVault()
        return MutationCoordinator(vaultDirectory: vault,
                                   laneLock: try LaneLock(vaultDirectory: vault),
                                   mechanism: mechanism,
                                   childSpawner: NoopChildSpawner(),
                                   audit: InMemoryAuditLog(),
                                   sidecarWriter: InMemoryAtomicWriter(),
                                   config: CoordinatorConfig(stuckDeadline: stuckDeadline),
                                   now: Date.init,
                                   borrow: nil,
                                   deadlineQueue: deadlineQueue)
    }

    private func rebind(_ slug: String) -> MutationRequest {
        MutationRequest(intent: .rebind(lane: .cc, targetSlug: slug), precondition: .none,
                        actor: .menubar, coalescingKey: .rebind(.cc))
    }

    /// 큐를 막는다. 돌려받은 세마포어를 `signal()`하면 풀린다.
    private func block(_ queue: DispatchQueue) -> DispatchSemaphore {
        let release = DispatchSemaphore(value: 0)
        queue.async { release.wait() }
        return release
    }

    /// 데드라인(100ms)이 지난 뒤(300ms) 끝난 스텝은 타이머가 아직 돌지 못했어도 유기된다.
    ///
    /// 스텝 지연은 벽시계 busy-wait 라 완료는 언제나 시작 뒤 300ms 이후이고, 예정 시각은 시작 뒤
    /// 100ms 이내다. 도착 순서로 승자를 정하는 구현에서는 막힌 타이머 대신 스텝 완료가 먼저 도착해
    /// 종단이 `.applied`가 된다.
    @Test func stepFinishedPastDueIsAbandonedEvenWhenTimerIsLate() async throws {
        let mech = FakeMutationMechanism()
        let binding = LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2)
        mech.configure {
            $0.applyResult = .rebound(binding)
            $0.applyDelay = .milliseconds(300)
        }
        let deadlineQueue = DispatchQueue(label: "cc-lane.test.late-fire.deadline")
        let coord = try makeCoordinator(mech, stuckDeadline: .milliseconds(100), deadlineQueue: deadlineQueue)
        let release = block(deadlineQueue)
        defer { release.signal() }

        let sink = OutcomeSink()
        let handle = coord.submit(rebind("b"))
        OffPool.observe { sink.set(await handle.outcome) }
        guard let outcome = await sink.wait(upTo: 5) else {
            Issue.record("타이머가 막힌 동안 변형이 종단하지 않았다"); return
        }
        guard case .fault(.unreapableChildLockRetained) = outcome else {
            Issue.record("데드라인 뒤에 끝난 스텝이 유기되지 않았다 — 종단이 \(outcome)"); return
        }
    }

    /// 예정 시각 전에 끝난 스텝은 타이머가 늦어도 결과로 정산된다.
    ///
    /// 새 판정 규칙이 제때 끝난 스텝을 시간 초과로 바꾸지 않는다는 것을 고정한다.
    @Test func stepFinishedBeforeDueAppliesEvenWhenTimerIsLate() async throws {
        let mech = FakeMutationMechanism()
        let binding = LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2)
        mech.configure {
            $0.applyResult = .rebound(binding)
            $0.applyDelay = .milliseconds(20)
        }
        let deadlineQueue = DispatchQueue(label: "cc-lane.test.late-fire.deadline")
        let coord = try makeCoordinator(mech, stuckDeadline: .seconds(2), deadlineQueue: deadlineQueue)
        let release = block(deadlineQueue)
        defer { release.signal() }

        let sink = OutcomeSink()
        let handle = coord.submit(rebind("b"))
        OffPool.observe { sink.set(await handle.outcome) }
        guard let outcome = await sink.wait(upTo: 5) else {
            Issue.record("예산 안에 끝난 변형이 종단하지 않았다"); return
        }
        #expect(outcome == .applied(binding), "예정 시각 전에 끝난 스텝이 결과로 정산되지 않았다 — 종단이 \(outcome)")
    }
}
