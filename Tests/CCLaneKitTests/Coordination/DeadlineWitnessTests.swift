import Testing
import Foundation
import CCLaneKit

/// 데드라인 증인의 회귀 게이트.
@Suite struct DeadlineWitnessTests {
    private let trash = FixtureTrash()

    private func makeCoordinator(_ mechanism: FakeMutationMechanism,
                                 config: CoordinatorConfig,
                                 spawner: any ChildProcessSpawning,
                                 audit: InMemoryAuditLog) throws -> MutationCoordinator {
        let vault = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-witness-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        trash.track(vault)
        return MutationCoordinator(vaultDirectory: vault,
                                   laneLock: try LaneLock(vaultDirectory: vault),
                                   mechanism: mechanism,
                                   childSpawner: spawner,
                                   audit: audit,
                                   sidecarWriter: InMemoryAtomicWriter(),
                                   config: config)
    }

    /// 유기 시점의 자식은 **데드라인 발화 시점의 증인**에서 나온다.
    ///
    /// 보고값과 감사 이벤트가 같은 증인에서 나오므로 둘은 반드시 일치한다. 라이브 미러를 뒤늦게
    /// 읽는 구현은 그 사이 끝난 스텝 때문에 둘이 갈리거나 둘 다 비게 된다.
    ///
    /// **이 테스트가 사살하지 못하는 arm이 하나 있다** — 자식이 발화와 종단 사이의 액터 홉 창
    /// 안에서 정확히 끝나는 경우다. 그 창은 결정적으로 구성할 수 없으므로 그 arm의 방어는
    /// 테스트가 아니라 구조(증인을 발화 시점에 찍는다)와 코드 검토가 맡는다.
    /// 전제는 스포너의 등록 시각이 나른다 — 감사 이벤트의 `step_started`는 `apply` 본문이 돌기
    /// 전에 켜지므로 "자식이 등록됐다"를 보증하지 않는다.
    ///
    /// 데드라인이 넉넉한 이유는 오퍼레이션이 협력 풀에서 시작하기 때문이다 — 같은 프로세스의 풀
    /// 점유 테스트와 스위트 전체의 부하가 겹치면 시작이 400 ms를 넘겨 밀리는 것이 CI에서 관측됐다.
    @Test func stuckReportSnapshotsChildAtDeadline() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.spawnsDuringApply = true }
        let audit = InMemoryAuditLog()
        let spawner = BlockingChildSpawner(pid: 31337, block: .seconds(30))
        defer { spawner.record.release() }
        let coord = try makeCoordinator(mech,
                                        config: CoordinatorConfig(stuckDeadline: .seconds(3)),
                                        spawner: spawner,
                                        audit: audit)

        // 코디네이터의 개시 시각은 이 시각 이후이므로 실제 데드라인은 이 하한보다 늦다.
        let earliestDeadline = Date().addingTimeInterval(3)
        let outcome = await coord.runBlocking(
            MutationRequest(intent: .rebind(lane: .cc, targetSlug: "b"), precondition: .none,
                            actor: .menubar, coalescingKey: .rebind(.cc)))
        guard case .fault(.unreapableChildLockRetained(let report)) = outcome else {
            Issue.record("expected unreapable, got \(outcome)"); return
        }
        guard let event = audit.last(event: "stuck_holder_lock_retained") else {
            Issue.record("전제 불성립: stuck_holder_lock_retained 이벤트가 없다"); return
        }
        guard let spawnedAt = spawner.record.spawnedAt, spawnedAt < earliestDeadline else {
            Issue.record("전제 불성립: 자식 등록이 데드라인 발화 이후였다 — 유기 시점에 in-flight 자식이 없었으므로 nil 이 옳은 동작이다")
            return
        }

        #expect(report.childPid == 31337)
        #expect(event.fields["child_pid"] == .int(31337))

        // 자식이 물러난 뒤에도 보고값은 그대로다 — 발화 시점의 사실을 담고 있기 때문이다.
        // 물러남은 수면 길이로 추정하지 않고 스포너의 기록으로 확인한 뒤에 잰다.
        spawner.record.release()
        guard await spawner.record.waitForExit(upTo: 5) else {
            Issue.record("전제 불성립: 풀어 준 자식이 상한 안에 물러나지 않았다"); return
        }
        #expect(report.childPid == 31337)
    }

    /// 무인 실행은 감사에서 사람이 친 변형과 같은 토큰으로 남지 않는다.
    @Test func unattendedActorIsDistinguishableInAudit() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(600) }
        let audit = InMemoryAuditLog()
        let coord = try makeCoordinator(mech,
                                        config: CoordinatorConfig(stuckDeadline: .milliseconds(50)),
                                        spawner: NoopChildSpawner(),
                                        audit: audit)

        _ = await coord.runBlocking(
            MutationRequest(intent: .migrate(lane: .cc), precondition: .none,
                            actor: .unattended, coalescingKey: .migrate(.cc)))

        let event = audit.last(event: "stuck_holder_lock_retained")
        #expect(event?.actor == .unattended)
        #expect(event?.fields["human_initiated"] == .bool(false))
        #expect(AuditActor.menubar.isHumanInitiated)
        #expect(!AuditActor.unattended.isHumanInitiated)
    }
}
