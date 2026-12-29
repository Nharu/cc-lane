import Testing
import Foundation
import CCLaneKit

private struct BoomError: Error {}

/// 여러 큐에서 불리는 주입 시계가 남기는 큐 레이블 기록.
private final class QueueLabelLog: @unchecked Sendable {
    private let lock = NSLock()
    private var labels: [String] = []

    func append(_ label: String) { lock.lock(); labels.append(label); lock.unlock() }
    func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return labels }
}

@Suite(.offPool) struct MutationCoordinatorTests {
    private let trash = FixtureTrash()

    private func makeVault() throws -> URL {
        let vault = testTemporaryRoot
            .appendingPathComponent("cc-lane-coord-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        return trash.track(vault)
    }

    private func makeCoordinator(_ mechanism: FakeMutationMechanism,
                                 config: CoordinatorConfig = .init(),
                                 spawner: any ChildProcessSpawning = NoopChildSpawner(),
                                 audit: InMemoryAuditLog = InMemoryAuditLog(),
                                 now: @escaping @Sendable () -> Date = Date.init) throws -> MutationCoordinator {
        let vault = try makeVault()
        let lock = try LaneLock(vaultDirectory: vault)
        return MutationCoordinator(vaultDirectory: vault,
                                   laneLock: lock,
                                   mechanism: mechanism,
                                   childSpawner: spawner,
                                   audit: audit,
                                   sidecarWriter: InMemoryAtomicWriter(),
                                   config: config,
                                   now: now)
    }

    private func rebind(_ slug: String) -> MutationRequest {
        MutationRequest(intent: .rebind(lane: .cc, targetSlug: slug), precondition: .none, actor: .menubar, coalescingKey: .rebind(.cc))
    }

    @Test func submitAppliesRebindAndReturnsImmediately() async throws {
        let mech = FakeMutationMechanism()
        let binding = LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2)
        mech.configure { $0.applyResult = .rebound(binding) }
        let coord = try makeCoordinator(mech)

        let start = Date()
        let handle = coord.submit(rebind("b"))
        #expect(Date().timeIntervalSince(start) < 0.5)   // submit은 즉시 반환
        #expect(await handle.outcome == .applied(binding))
    }

    @Test func runBlockingAppliesRebind() async throws {
        let mech = FakeMutationMechanism()
        let binding = LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2)
        mech.configure { $0.applyResult = .rebound(binding) }
        let coord = try makeCoordinator(mech)
        #expect(await coord.runBlocking(rebind("b")) == .applied(binding))
    }

    /// CAS drop-on-stale: precondition 불일치 시 apply를 결코 호출하지 않는다(진짜 CAS).
    @Test func casDropOnStaleSkipsApply() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.observation = LaneObservation(lane: .cc, boundSlug: "a", boundAccountUuid: "u", laneGeneration: 5) }
        let coord = try makeCoordinator(mech)
        let request = MutationRequest(intent: .rebind(lane: .cc, targetSlug: "b"),
                                      precondition: .expect(slug: "a", generation: 1),
                                      actor: .scheduler, coalescingKey: .rebind(.cc))
        let outcome = await coord.runBlocking(request)
        guard case .droppedPreconditionMismatch = outcome else { Issue.record("expected dropped, got \(outcome)"); return }
        #expect(mech.read { $0.applyCount } == 0)
        #expect(mech.read { $0.observeCount } == 1)
    }

    @Test func refreshSucceedsWithoutObserve() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyResult = .refreshed(slug: "acct") }
        let coord = try makeCoordinator(mech)
        let request = MutationRequest(intent: .refresh(slug: "acct"), precondition: .none, actor: .keepWarm, coalescingKey: .refresh(slug: "acct"))
        #expect(await coord.runBlocking(request) == .refreshed(slug: "acct"))
        #expect(mech.read { $0.observeCount } == 0)   // refresh는 laneless라 observe 미호출
    }

    /// 마이그레이션 의도는 lane-bearing forward 경로를 타고, 대상 slug가 없으므로 CAS 비교를 하지 않는다.
    @Test func migrateTakesForwardPathWithoutObserve() async throws {
        let mech = FakeMutationMechanism()
        let binding = LaneBinding(lane: .cc, slug: "existing", boundAccountUuid: "u", generationAfter: 4)
        mech.configure { $0.applyResult = .migrated(binding) }
        let coord = try makeCoordinator(mech)
        let request = MutationRequest(intent: .migrate(lane: .cc), precondition: .none,
                                      actor: .unattended, coalescingKey: .migrate(.cc))
        #expect(await coord.runBlocking(request) == .applied(binding))
        #expect(mech.read { $0.observeCount } == 0)
        #expect(mech.read { $0.verifyCount } == 1)
    }

    /// 마이그레이션 실패는 rebind와 같은 자동 롤백 경로를 타고, 그 원인이 payload에 실린다.
    @Test func migrateFailureAutoRollsBackCarryingCause() async throws {
        let mech = FakeMutationMechanism()
        mech.configure {
            $0.applyError = BoomError()
            $0.rollback = RollbackEffect(restoredGeneration: 3)
        }
        let coord = try makeCoordinator(mech)
        let request = MutationRequest(intent: .migrate(lane: .cc), precondition: .none,
                                      actor: .unattended, coalescingKey: .migrate(.cc))
        let outcome = await coord.runBlocking(request)
        guard case .autoRolledBack(let report) = outcome else {
            Issue.record("expected autoRolledBack, got \(outcome)"); return
        }
        #expect(report.lane == .cc)
        #expect(report.reason == .applyThrew)
        #expect(report.cause != nil)   // exit 2 경로에서 원인이 사라지지 않는다
    }

    @Test func userRollbackBypassesApplyAndReportsUserRequested() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.rollback = RollbackEffect(restoredGeneration: 7) }
        let coord = try makeCoordinator(mech)
        let request = MutationRequest(intent: .rollback(lane: .cc), precondition: .none, actor: .cli, coalescingKey: .rollback(.cc))
        let outcome = await coord.runBlocking(request)
        #expect(outcome == .rolledBack(RollbackReport(lane: .cc, restoredGeneration: 7, reason: .userRequested, cause: nil)))
        #expect(mech.read { $0.applyCount } == 0)
    }

    /// 롤백 레인은 코디네이터의 권위값이다 — mechanism이 에코를 돌려주지 않아도 payload가 옳다. mechanism의
    /// 결과에는 레인을 나를 필드가 없다.
    @Test func rollbackReportLaneComesFromCoordinatorNotMechanism() async throws {
        let mech = FakeMutationMechanism()
        let effect = RollbackEffect(restoredGeneration: 2)
        #expect(Mirror(reflecting: effect).children.map(\.label) == ["restoredGeneration"])
        mech.configure { $0.rollback = effect }
        let coord = try makeCoordinator(mech)
        let request = MutationRequest(intent: .rollback(lane: .cc), precondition: .none, actor: .cli, coalescingKey: .rollback(.cc))
        guard case .rolledBack(let report) = await coord.runBlocking(request) else {
            Issue.record("expected rolledBack"); return
        }
        #expect(report.lane == .cc)
    }

    @Test func verifyFailureTriggersAutoRollback() async throws {
        let mech = FakeMutationMechanism()
        mech.configure {
            $0.applyResult = .rebound(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2))
            $0.verifyError = BoomError()
            $0.rollback = RollbackEffect(restoredGeneration: 1)
        }
        let coord = try makeCoordinator(mech)
        guard case .autoRolledBack(let report) = await coord.runBlocking(rebind("b")) else {
            Issue.record("expected autoRolledBack"); return
        }
        #expect(report.lane == .cc)
        #expect(report.restoredGeneration == 1)
        #expect(report.reason == .verifyFailed)
        #expect(mech.read { $0.rollbackCount } == 1)
    }

    /// 자식 계층 실패는 문자열이 아니라 타입으로 실린다 — 하류가 "출력만 못 읽었다"와
    /// "mechanism 로직이 틀렸다"를 문자열 매칭 없이 가른다.
    @Test func childSpawnFailureIsCarriedAsTypedCause() async throws {
        let mech = FakeMutationMechanism()
        mech.configure {
            $0.applyError = ChildSpawnError.killedByTimeout(pid: 4242)
            $0.rollback = RollbackEffect(restoredGeneration: 1)
        }
        let coord = try makeCoordinator(mech)
        guard case .autoRolledBack(let report) = await coord.runBlocking(rebind("b")) else {
            Issue.record("expected autoRolledBack"); return
        }
        #expect(report.cause == .childSpawn(.killedByTimeout(pid: 4242)))
    }

    /// laneless refresh 실패도 원인을 타입으로 나른다.
    @Test func refreshFailureCarriesTypedCause() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyError = ChildSpawnError.waitFailed(errno: 10) }
        let coord = try makeCoordinator(mech)
        let request = MutationRequest(intent: .refresh(slug: "acct"), precondition: .none,
                                      actor: .keepWarm, coalescingKey: .refresh(slug: "acct"))
        let outcome = await coord.runBlocking(request)
        #expect(outcome == .fault(.refreshFailed(slug: "acct", cause: .childSpawn(.waitFailed(errno: 10)))))
        #expect(ProcessExitCode.code(for: outcome) == 1)
    }

    @Test func rollbackLaneDriftedSurfacesExitThree() async throws {
        let mech = FakeMutationMechanism()
        let drift = LaneDriftReport(lane: .cc, expectedPostAccountUuid: "e", liveAccountUuid: "l", expectedGenerationAfter: 2, liveLaneGeneration: 3)
        mech.configure {
            $0.applyResult = .rebound(LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2))
            $0.verifyError = BoomError()
            $0.rollbackError = MutationFault.rollbackRefusedLaneDrifted(drift)
        }
        let coord = try makeCoordinator(mech)
        let outcome = await coord.runBlocking(rebind("b"))
        #expect(outcome == .fault(.rollbackRefusedLaneDrifted(drift)))
        #expect(ProcessExitCode.code(for: outcome) == 3)
    }

    /// stuck-holder: apply가 stuckDeadline을 넘으면 락 보유 + .unreapableChildLockRetained,
    /// 이후 변형은 즉시 .lockHeldByStuckHolder로 거부.
    /// 페이크가 취소에 응답하지 않으므로 이 도달은 "취소가 스텝을 끊어서"가 아니라
    /// 진짜 데드라인 유기로 일어난다.
    @Test func stuckHolderRetainsLockThenRejectsSubsequent() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(800) }
        let coord = try makeCoordinator(mech, config: CoordinatorConfig(stuckDeadline: .milliseconds(50)))

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.unreapableChildLockRetained) = outcome else { Issue.record("expected unreapable, got \(outcome)"); return }
        #expect(await coord.runBlocking(rebind("c")) == .fault(.lockHeldByStuckHolder))
    }

    /// 유기 시점에 in-flight였던 자식의 실 pid가 보고된다(구조적 0 탈출).
    ///
    /// **전제를 값이 아니라 메시지로 단언한다** — 데드라인이 자식 등록보다 먼저 발화했다면
    /// `childPid`가 `nil`인 것은 옳은 동작이고, 그때 값을 단언하면 부하가 걸린 러너에서 결함이
    /// 없는데도 빨개진다.
    ///
    /// **전제는 감사 이벤트의 `step_started`가 아니라 스포너의 등록 시각이 나른다.** 그 플래그는
    /// `apply` 본문이 돌기 전에 켜지므로 "태스크가 시작했다"만 말하고, 태스크가 시작한 뒤 자식이
    /// 등록되기 전에 데드라인이 발화한 경우를 참으로 통과시킨다 — 병렬 스위트에서 실제로 관측된
    /// 형상이 그것이다.
    ///
    /// 데드라인을 넉넉히 잡는 이유는 전제가 자주 깨지면 검사가 결함이 아니라 러너 부하를 재게 되기
    /// 때문이다. 스위트 전체의 부하가 겹치면 자식 등록이 수백 ms 밀린다 — 400 ms 데드라인이 그렇게
    /// 모자랐던 것이 CI에서 관측됐다. 스포너는 테스트가 풀 때까지 자식을 붙잡으므로 데드라인을 늘려도
    /// 테스트 시간은 데드라인만큼만 는다. 전제가 깨진 실행은 조용히 통과하지 않고 위 메시지로 실패한다.
    @Test func stuckReportCarriesLiveChildPid() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.spawnsDuringApply = true }
        let audit = InMemoryAuditLog()
        let spawner = BlockingChildSpawner(pid: 4242, block: .seconds(30))
        defer { spawner.record.release() }
        let coord = try makeCoordinator(mech,
                                        config: CoordinatorConfig(stuckDeadline: .seconds(3)),
                                        spawner: spawner,
                                        audit: audit)

        // 코디네이터의 개시 시각은 이 시각 **이후**이므로 실제 데드라인은 이 하한보다 늦다.
        // 등록이 이 하한보다 이르면 실제 데드라인보다 이른 것이 확실하다.
        let earliestDeadline = Date().addingTimeInterval(3)
        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.unreapableChildLockRetained(let report)) = outcome else {
            Issue.record("expected unreapable, got \(outcome)"); return
        }
        guard let event = audit.last(event: "stuck_holder_lock_retained") else {
            Issue.record("전제 불성립: stuck_holder_lock_retained 이벤트가 없다"); return
        }
        guard let spawnedAt = spawner.record.spawnedAt else {
            Issue.record("전제 불성립: 자식이 한 번도 등록되지 않아 in-flight 보고를 관측할 수 없었다")
            return
        }
        guard spawnedAt < earliestDeadline else {
            Issue.record("전제 불성립: 자식 등록이 데드라인 발화 이후였다 — 유기 시점에 in-flight 자식이 없었으므로 nil 이 옳은 동작이다")
            return
        }
        #expect(report.childPid == 4242)
        #expect(event.fields["child_pid"] == .int(4242))
    }

    /// 자식이 없는 상태로 유기되면 `nil`을 싣는다. **sentinel `0`을 쓰지 않는다** —
    /// `kill(0, …)`는 no-op이 아니라 호출자의 프로세스 그룹 전체를 죽인다.
    @Test func stuckReportCarriesNilWhenNoChildInFlight() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(800) }   // spawn seam을 통과하지 않는다
        let audit = InMemoryAuditLog()
        let coord = try makeCoordinator(mech,
                                        config: CoordinatorConfig(stuckDeadline: .milliseconds(50)),
                                        audit: audit)

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.unreapableChildLockRetained(let report)) = outcome else {
            Issue.record("expected unreapable, got \(outcome)"); return
        }
        #expect(report.childPid == nil)
        // 키를 생략하지 않는 것과 값을 담지 않는 것은 다르다 — child_pid는 non-nil일 때만 실린다.
        #expect(audit.last(event: "stuck_holder_lock_retained")?.fields["child_pid"] == nil)
    }

    /// laneless intent는 건드린 적 없는 레인을 포렌식에 지어내지 않는다. "어디"는 slug가 담는다.
    @Test func lanelessStuckReportOmitsLaneAndCarriesSlug() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(800) }
        let audit = InMemoryAuditLog()
        let coord = try makeCoordinator(mech,
                                        config: CoordinatorConfig(stuckDeadline: .milliseconds(50)),
                                        audit: audit)
        let request = MutationRequest(intent: .refresh(slug: "some-slug"), precondition: .none,
                                      actor: .keepWarm, coalescingKey: .refresh(slug: "some-slug"))

        let outcome = await coord.runBlocking(request)
        guard case .fault(.unreapableChildLockRetained(let report)) = outcome else {
            Issue.record("expected unreapable, got \(outcome)"); return
        }
        #expect(report.lane == nil)
        #expect(report.slug == "some-slug")
        // 부재는 키 누락이 아니라 `.null`로 나간다 — 누락은 "이 버전이 그 필드를 쓰지 않는다"와
        // 구분되지 않는다.
        #expect(audit.last(event: "stuck_holder_lock_retained")?.fields["lane"] == .null)
    }

    /// 데드라인은 스텝 단위가 아니라 **변형 단위 절대값**이다.
    ///
    /// 두 스텝이 각각 예산 안(200ms < 300ms)이지만 합이 예산을 넘는다(400ms > 300ms). 스텝 단위
    /// 구현에서는 이 변형이 성공하고, 변형 단위 구현에서는 두 번째 스텝에서 유기된다.
    @Test func mutationDeadlineIsWholeMutationNotPerStep() async throws {
        let mech = FakeMutationMechanism()
        mech.configure {
            $0.applyDelay = .milliseconds(200)
            $0.verifyDelay = .milliseconds(200)
        }
        let coord = try makeCoordinator(mech, config: CoordinatorConfig(stuckDeadline: .milliseconds(300)))

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.unreapableChildLockRetained) = outcome else {
            Issue.record("변형 단위 데드라인이 아니다 — 두 스텝의 합이 예산을 넘었는데 종단이 \(outcome)")
            return
        }
    }

    /// 전진 스텝이 예산 일부를 쓰고 실패해도 자동 롤백은 `rollbackBudget`만큼의 잔여를 받는다.
    ///
    /// apply(300ms)와 롤백(1500ms)의 합이 `stuckDeadline`(1500ms)을 넘는다. 롤백이 전진 데드라인을
    /// 그대로 물려받는 구현에서는 롤백이 약 1200ms 만에 유기되어 exit 4로 끝나고, 잔여를 보장하는
    /// 구현에서는 깨끗한 롤백(exit 2)으로 끝난다.
    ///
    /// apply 와 데드라인 사이의 여유(1200ms)를 넉넉히 두는 이유는 전체 스위트가 병렬로 돌기
    /// 때문이다 — 스텝 태스크의 기동이 수백 ms 밀리면 apply 자체가 유기되어 이 테스트가 재려는 것과
    /// 무관한 사유로 stuck 종단이 난다(실측: 500ms/800ms 구성에서 재현).
    @Test func autoRollbackGetsBudgetAfterLateForwardFailure() async throws {
        let mech = FakeMutationMechanism()
        mech.configure {
            $0.applyDelay = .milliseconds(300)
            $0.applyError = BoomError()
            $0.rollbackDelay = .milliseconds(1500)
            $0.rollback = RollbackEffect(restoredGeneration: 1)
        }
        let coord = try makeCoordinator(mech, config: CoordinatorConfig(stuckDeadline: .milliseconds(1500),
                                                                        rollbackBudget: .seconds(3)))

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .autoRolledBack(let report) = outcome else {
            Issue.record("롤백이 소진된 전진 데드라인을 물려받았다 — 종단이 \(outcome)"); return
        }
        #expect(report.reason == .applyThrew)
        #expect(ProcessExitCode.code(for: outcome) == 2)
        #expect(mech.read { $0.rollbackCount } == 1)
    }

    /// 롤백 잔여 보장에도 절대 상한이 있다 — 롤백이 `rollbackBudget`을 넘기면 여전히 stuck 종단이다.
    @Test func autoRollbackStillStuckBeyondBudget() async throws {
        let mech = FakeMutationMechanism()
        mech.configure {
            $0.applyDelay = .milliseconds(100)
            $0.applyError = BoomError()
            $0.rollbackDelay = .milliseconds(1500)
        }
        let coord = try makeCoordinator(mech, config: CoordinatorConfig(stuckDeadline: .milliseconds(300),
                                                                        rollbackBudget: .milliseconds(200)))

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.unreapableChildLockRetained) = outcome else {
            Issue.record("롤백 예산에 상한이 없다 — 종단이 \(outcome)"); return
        }
        #expect(ProcessExitCode.code(for: outcome) == 4)
    }

    /// 주입 시계가 벽시계보다 **뒤처져** 있어도 데드라인이 즉시 발화하지 않는다.
    ///
    /// 데드라인은 주입 시계로 만들어지므로 벽시계 기준으로는 한 시간 전이다. 타이머가 벽시계로
    /// 남은 시간을 재면 0으로 잘려 첫 스텝에서 stuck 종단이 된다.
    @Test func laggingInjectedClockKeepsDeadlineBudget() async throws {
        let mech = FakeMutationMechanism()
        let binding = LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2)
        mech.configure {
            $0.applyDelay = .milliseconds(100)
            $0.applyResult = .rebound(binding)
        }
        let coord = try makeCoordinator(mech,
                                        config: CoordinatorConfig(stuckDeadline: .seconds(2)),
                                        now: { Date().addingTimeInterval(-3600) })

        let outcome = await coord.runBlocking(rebind("b"))
        #expect(outcome == .applied(binding),
                "뒤처진 주입 시계에서 데드라인이 예산을 쓰기 전에 발화했다 — 종단이 \(outcome)")
    }

    /// 주입 시계가 벽시계보다 **앞서** 있어도 데드라인이 변형을 끊는다.
    ///
    /// 데드라인은 벽시계 기준으로 한 시간 뒤다. 타이머가 벽시계로 남은 시간을 재면 발화하지 않아
    /// 변형의 유일한 상한이 사라지고, apply가 지연을 다 쓴 뒤 성공으로 끝난다.
    @Test func leadingInjectedClockStillBoundsMutation() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .seconds(1) }
        let coord = try makeCoordinator(mech,
                                        config: CoordinatorConfig(stuckDeadline: .milliseconds(200)),
                                        now: { Date().addingTimeInterval(3600) })

        let start = Date()
        let outcome = await coord.runBlocking(rebind("b"))
        let elapsed = Date().timeIntervalSince(start)
        guard case .fault(.unreapableChildLockRetained) = outcome else {
            Issue.record("앞선 주입 시계에서 데드라인이 발화하지 않았다 — 종단이 \(outcome)"); return
        }
        #expect(elapsed < 1.0, "데드라인이 apply 지연보다 늦게 끊었다 — 경과 \(elapsed)s")
    }

    /// 유기된 스텝은 취소되지 않고 뒤늦게 완주한다 — 데드라인 반환 시점에는 미완료였다가
    /// 지연을 다 소모한 뒤 완료 카운트가 오른다. 이것이 "보유가 곧 안전장치"의 전제다.
    @Test func abandonedStepCompletesLate() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(600) }
        let coord = try makeCoordinator(mech, config: CoordinatorConfig(stuckDeadline: .milliseconds(50)))

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.unreapableChildLockRetained) = outcome else { Issue.record("expected unreapable, got \(outcome)"); return }
        // 데드라인 반환 시점에는 아직 완주 전
        #expect(mech.read { $0.applyCompletedCount } == 0)

        // 지연을 다 소모할 시간을 준 뒤에는 완주해 있어야 한다(취소되지 않았다는 증거)
        var completed = 0
        for _ in 0..<200 {
            completed = mech.read { $0.applyCompletedCount }
            if completed > 0 { break }
            await OffPool.pause(.milliseconds(20))
        }
        #expect(completed == 1)
    }

    /// 종료/watchdog 계약: 변형 in-flight 동안 out-of-actor clock 미러가 non-blocking으로 non-nil.
    @Test func clockReportsInFlightDuringMutation() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(300) }
        let coord = try makeCoordinator(mech)
        let handle = coord.submit(rebind("b"))
        await OffPool.pause(.milliseconds(100))
        #expect(coord.clock.inFlightSince() != nil)
        _ = await handle.outcome
        #expect(coord.clock.inFlightSince() == nil)
    }

    /// 코디네이터의 액터 격리 코드는 **전용 직렬 큐 하나** 위에서만 돈다.
    ///
    /// `observe`는 데드라인 밖에서 액터 격리 상태로 호출되는 유일한 mechanism 훅이므로, 그 안에서
    /// 관측한 큐 레이블이 곧 코디네이터 실행자의 정체다. 전역 협력 실행자로 되돌리는 변경이나
    /// 인스턴스마다 큐를 새로 만드는 변경이 여기서 잡힌다.
    @Test func coordinatorRunsOnDedicatedSerialExecutor() async throws {
        let mech = FakeMutationMechanism()
        let coord = try makeCoordinator(mech)
        let request = MutationRequest(intent: .rebind(lane: .cc, targetSlug: "b"),
                                      precondition: .expect(slug: "slug-a", generation: 1),
                                      actor: .scheduler, coalescingKey: .rebind(.cc))
        _ = await coord.runBlocking(request)
        _ = await coord.runBlocking(request)

        let labels = mech.read { $0.observeQueueLabels }
        #expect(labels.count == 2)
        #expect(Set(labels).count == 1, "액터 격리 실행이 큐 여럿에 흩어졌다: \(labels)")
        #expect(labels.first == "cc-lane.coordinator", "전용 직렬 실행자가 아니다: \(labels)")
    }

    /// 데드라인 경로의 주입 시계는 **코디네이터 큐 위에서만** 읽힌다.
    ///
    /// 데드라인 레이스가 코디네이터 격리를 벗어나 비격리 함수로 돌면, 남은 시간을 재는 시계 호출이
    /// 협력 풀에서 일어나고 데드라인 효과의 전달이 풀 포화에 밀린다. 시간 창 없이 레이블로 잰다.
    @Test func injectedClockIsReadOnCoordinatorQueue() async throws {
        let labels = QueueLabelLog()
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(20) }
        let coord = try makeCoordinator(mech, now: {
            labels.append(currentQueueLabel())
            return Date()
        })

        _ = await coord.runBlocking(rebind("b"))

        let seen = labels.snapshot()
        #expect(!seen.isEmpty, "전제 불성립: 주입 시계가 한 번도 불리지 않았다")
        #expect(seen.allSatisfy { $0 == "cc-lane.coordinator" }, "주입 시계가 코디네이터 큐 밖에서 읽혔다: \(seen)")
    }

    /// mechanism 스텝은 진입부터 동기 지연을 마칠 때까지 **스텝 실행기의 큐에서** 돈다.
    ///
    /// 스텝을 분리 태스크로 되돌리면 스텝의 시작과 재개가 협력 풀을 거친다. 스텝 실행기는
    /// macOS 15부터이므로 그 아래에서는 레이블을 단언하지 않는다.
    @Test func fakeStepRunsOnStepExecutorQueue() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(20) }
        let coord = try makeCoordinator(mech)

        _ = await coord.runBlocking(rebind("b"))

        let labels = mech.read { $0.applyQueueLabels }
        if #available(macOS 15, *) {
            #expect(labels.count == 2, "전제 불성립: apply 진입·지연 뒤 레이블이 둘이 아니다: \(labels)")
            #expect(labels.allSatisfy { $0 == "cc-lane.coordinator.step" }, "스텝이 스텝 실행기 밖에서 돌았다: \(labels)")
        }
    }

    /// 디바운스 창 안 중복 submit은 첫 요청의 **종단 결과를 그대로 받는다**.
    ///
    /// 별도의 "병합됨" 결과를 돌려주면 소비자는 무엇이 일어났는지 알 수 없고 재제출 판단 근거도
    /// 갖지 못한다. 체이닝은 그 판단 근거를 결과 자체에 넣는다.
    @Test func rapidDuplicateSubmitInheritsTargetOutcome() async throws {
        let mech = FakeMutationMechanism()
        let binding = LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2)
        mech.configure {
            $0.applyResult = .rebound(binding)
            $0.applyDelay = .milliseconds(300)
        }
        let coord = try makeCoordinator(mech, config: CoordinatorConfig(debounceWindow: .seconds(5)))
        let first = coord.submit(rebind("b"))
        await OffPool.pause(.milliseconds(60))   // 첫 요청이 디바운스 원장에 기록될 시간
        let second = coord.submit(rebind("b"))

        #expect(await second.outcome == .applied(binding))
        #expect(await first.outcome == .applied(binding))
        #expect(mech.read { $0.applyCount } == 1)      // 실제 실행은 한 번뿐
    }

    /// 대상이 실패하면 병합된 요청도 **같은 fault·같은 exit code로** 종단한다.
    /// 병합이 성공을 지어내지 않는다는 것이 체이닝 계약의 핵심이다.
    @Test func coalescedRequestInheritsTargetFailure() async throws {
        let mech = FakeMutationMechanism()
        mech.configure {
            $0.applyDelay = .milliseconds(400)
            $0.applyError = ChildSpawnError.waitFailed(errno: 3)
            $0.rollbackError = MutationFault.rollbackFailedStateUnknown(
                RollbackFailure(lane: .cc, stage: "auto_rollback", cause: .other("boom")))
        }
        let coord = try makeCoordinator(mech, config: CoordinatorConfig(debounceWindow: .seconds(5)))
        let first = coord.submit(rebind("b"))
        await OffPool.pause(.milliseconds(60))
        let second = coord.submit(rebind("b"))

        let firstOutcome = await first.outcome
        let secondOutcome = await second.outcome
        #expect(firstOutcome == secondOutcome)
        #expect(ProcessExitCode.code(for: secondOutcome) == 4)
    }

    // MARK: - 볼트 잠금의 다른 보유자

    /// 같은 볼트의 잠금을 따로 연 보유자.
    private func collectorHolder(pid: pid_t) -> LaneLockHolder {
        LaneLockHolder(slug: "work", lane: "cc", actor: "usage-collector", startedAt: Date(), pid: pid)
    }

    /// 사용량 수집기가 볼트 잠금을 쥐고 있으면 변형은 아무것도 하지 않고 그 보유자의 pid 를 보고한다. 놓은 뒤의
    /// 같은 변형은 적용된다.
    @Test func mutationReportsTheCollectorHoldingTheVaultLock() async throws {
        let vault = try makeVault()
        let mech = FakeMutationMechanism()
        let binding = LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2)
        mech.configure { $0.applyResult = .rebound(binding) }
        let coord = MutationCoordinator(vaultDirectory: vault, laneLock: try LaneLock(vaultDirectory: vault),
                                        mechanism: mech, childSpawner: NoopChildSpawner(), audit: InMemoryAuditLog(),
                                        sidecarWriter: FileSystemAtomicWriter(),
                                        config: CoordinatorConfig(lockAcquireBudget: .milliseconds(150),
                                                                  debounceWindow: .zero),
                                        now: Date.init)
        let collector = try LaneLock(vaultDirectory: vault)
        let sidecar = LaneLockHolderSidecar(vaultDirectory: vault)
        #expect(try collector.acquireExclusive(within: .zero) == .acquired)
        sidecar.write(collectorHolder(pid: 4242), with: FileSystemAtomicWriter())

        let refused = await coord.runBlocking(rebind("b"))
        guard case .fault(.lockHeldByOtherProcess(let contention)) = refused else {
            Issue.record("다른 보유자가 있는데 잠금 경합으로 끝나지 않았다: \(refused)")
            return
        }
        #expect(contention?.holderPid == 4242)
        #expect(mech.read { $0.applyCount } == 0)

        sidecar.clear()
        try collector.release()
        #expect(await coord.runBlocking(rebind("b")) == .applied(binding))
    }

    /// 변형은 잠금을 놓기 전에 자기 사이드카를 지운다. 놓자마자 잠금을 쥔 다음 보유자의 사이드카는 남는다.
    @Test func finishedMutationLeavesTheNextHoldersSidecar() async throws {
        let vault = try makeVault()
        let mech = FakeMutationMechanism()
        let binding = LaneBinding(lane: .cc, slug: "b", boundAccountUuid: "u", generationAfter: 2)
        mech.configure {
            $0.applyResult = .rebound(binding)
            $0.applyDelay = .milliseconds(200)
        }
        let coord = MutationCoordinator(vaultDirectory: vault, laneLock: try LaneLock(vaultDirectory: vault),
                                        mechanism: mech, childSpawner: NoopChildSpawner(), audit: InMemoryAuditLog(),
                                        sidecarWriter: FileSystemAtomicWriter(), config: .init(), now: Date.init)
        let request = rebind("b")
        async let outcome = coord.runBlocking(request)
        for _ in 0..<500 where mech.read({ $0.applyCount }) == 0 { await OffPool.pause(.milliseconds(10)) }
        #expect(mech.read { $0.applyCount } == 1)

        let next = try LaneLock(vaultDirectory: vault)
        let sidecar = LaneLockHolderSidecar(vaultDirectory: vault)
        let holder = collectorHolder(pid: 4243)
        let acquired = try await OffPool.run { () -> Bool in
            guard try next.acquireExclusive(within: .seconds(5), pollInterval: .milliseconds(1)) == .acquired
            else { return false }
            sidecar.write(holder, with: FileSystemAtomicWriter())
            return true
        }
        #expect(acquired)
        #expect(await outcome == .applied(binding))
        await OffPool.pause(.milliseconds(100))
        #expect(sidecar.read(waitedFor: .zero)?.holderPid == 4243)
        sidecar.clear()
        try next.release()
    }

    // MARK: - 차용 의도

    /// 리바인드 페이크와 차용 배선을 함께 둔 코디네이터. 배선이 `nil` 이면 기본값 경로와 같다.
    private func makeBorrowCoordinator(rebind: FakeMutationMechanism, borrow: BorrowWiring?,
                                       config: CoordinatorConfig = .init()) throws -> MutationCoordinator {
        let vault = try makeVault()
        return MutationCoordinator(vaultDirectory: vault, laneLock: try LaneLock(vaultDirectory: vault),
                                   mechanism: rebind, childSpawner: NoopChildSpawner(), audit: InMemoryAuditLog(),
                                   sidecarWriter: InMemoryAtomicWriter(), config: config, borrow: borrow)
    }

    private func wiring(_ mechanism: FakeMutationMechanism,
                        store: InMemoryBorrowRecordStore = InMemoryBorrowRecordStore()) throws -> BorrowWiring {
        makeBorrowWiring(mechanism: mechanism, store: store, root: try makeVault())
    }

    private static let donor = BorrowDonor(id: "u1", configDir: "/fixture/.claude-u1", triggerWindow: .manual,
                                           homeWindows: .unknown)

    private func borrowRequest() -> MutationRequest {
        MutationRequest(intent: .borrow(lane: .cc, donor: Self.donor), precondition: .none, actor: .menubar,
                        coalescingKey: .borrow(.cc))
    }

    private func unborrowRequest() -> MutationRequest {
        MutationRequest(intent: .unborrow(lane: .cc), precondition: .none, actor: .menubar,
                        coalescingKey: .unborrow(.cc))
    }

    private func reconcileRequest() -> MutationRequest {
        MutationRequest(intent: .reconcileBorrow(lane: .cc), precondition: .none, actor: .scheduler,
                        coalescingKey: .reconcileBorrow(.cc))
    }

    /// 차용 적용이 타입 없는 오류를 던지면 롤백은 차용 메커니즘의 것이다. 리바인드 메커니즘은 손대지
    /// 않는다 — 그쪽 롤백은 리바인드 백업이 가리키는 계정으로 레인을 되돌린다.
    @Test func borrowApplyFailureRollsBackThroughTheBorrowMechanism() async throws {
        let rebind = FakeMutationMechanism()
        let borrow = makeBorrowFakeMechanism()
        borrow.configure {
            $0.applyError = BoomError()
            $0.rollback = RollbackEffect(restoredGeneration: 9)
        }
        let coord = try makeBorrowCoordinator(rebind: rebind, borrow: try wiring(borrow))
        let outcome = await coord.runBlocking(borrowRequest())
        guard case .autoRolledBack(let report) = outcome else {
            Issue.record("expected autoRolledBack, got \(outcome)"); return
        }
        #expect(report.lane == .cc && report.restoredGeneration == 9 && report.reason == .applyThrew)
        #expect(report.cause != nil)
        #expect(borrow.read { $0.rollbackCount } == 1)
        #expect(borrow.read { $0.rolledBackLanes } == [.cc])
        #expect(rebind.read { $0.rollbackCount } == 0)
        #expect(rebind.read { $0.applyCount } == 0)
        #expect(rebind.read { $0.observeCount } == 0)
    }

    @Test func borrowVerifyFailureRollsBackThroughTheBorrowMechanism() async throws {
        let rebind = FakeMutationMechanism()
        let borrow = makeBorrowFakeMechanism()
        borrow.configure { $0.verifyError = BoomError() }
        let coord = try makeBorrowCoordinator(rebind: rebind, borrow: try wiring(borrow))
        guard case .autoRolledBack(let report) = await coord.runBlocking(borrowRequest()) else {
            Issue.record("expected autoRolledBack"); return
        }
        #expect(report.reason == .verifyFailed)
        #expect(borrow.read { $0.rollbackCount } == 1)
        #expect(rebind.read { $0.rollbackCount } == 0 && rebind.read { $0.verifyCount } == 0)
    }

    /// 성공한 차용 단계는 적용 결과를 그대로 싣고, 검증도 차용 메커니즘이 받는다.
    @Test func borrowSuccessCarriesTheTransition() async throws {
        let rebind = FakeMutationMechanism()
        let borrow = makeBorrowFakeMechanism()
        let coord = try makeBorrowCoordinator(rebind: rebind, borrow: try wiring(borrow))
        let outcome = await coord.runBlocking(borrowRequest())
        #expect(outcome == .borrowTransitioned(BorrowTransition(lane: .cc, before: .none, after: .intent(.admit),
                                                                donorID: "u1", notBeforeEpoch: nil)))
        #expect(ProcessExitCode.code(for: outcome) == 0)
        #expect(borrow.read { $0.appliedIntents } == [.borrow(lane: .cc, donor: Self.donor)])
        #expect(borrow.read { $0.verifiedIntents } == [.borrow(lane: .cc, donor: Self.donor)])
        #expect(rebind.read { $0.applyCount } == 0 && rebind.read { $0.verifyCount } == 0)
    }

    /// 배선이 없으면 어떤 메커니즘도 부르지 않고 거부한다.
    @Test func unwiredBorrowIntentsAreRefusedBeforeAnyApply() async throws {
        let rebind = FakeMutationMechanism()
        let coord = try makeBorrowCoordinator(rebind: rebind, borrow: nil)
        for request in [borrowRequest(), unborrowRequest(), reconcileRequest()] {
            #expect(await coord.runBlocking(request) == .fault(.borrowRefused(.wiringAbsent)))
        }
        #expect(rebind.read { $0.applyCount } == 0)
        #expect(rebind.read { $0.verifyCount } == 0)
        #expect(rebind.read { $0.rollbackCount } == 0)
    }

    /// 타입 있는 결함은 롤백 없이 그대로 나간다. 기록 쓰기 실패 거부도 같고, 저장소에는 쓰기가 없다.
    @Test func typedBorrowFaultIsNotRolledBack() async throws {
        let rebind = FakeMutationMechanism()
        let borrow = makeBorrowFakeMechanism()
        borrow.configure { $0.applyError = MutationFault.borrowRefused(.recordWriteFailed) }
        let store = InMemoryBorrowRecordStore()
        let coord = try makeBorrowCoordinator(rebind: rebind, borrow: try wiring(borrow, store: store))
        #expect(await coord.runBlocking(borrowRequest()) == .fault(.borrowRefused(.recordWriteFailed)))
        #expect(borrow.read { $0.rollbackCount } == 0 && rebind.read { $0.rollbackCount } == 0)
        #expect(store.writeAttempts == 0)
    }

    /// 반환·진행의 실패는 되돌리지 않고 단계를 유지한다.
    @Test func unborrowAndReconcileFailuresAreStepFailuresWithoutRollback() async throws {
        for request in [unborrowRequest(), reconcileRequest()] {
            let rebind = FakeMutationMechanism()
            let borrow = makeBorrowFakeMechanism()
            borrow.configure { $0.applyError = BoomError() }
            let coord = try makeBorrowCoordinator(rebind: rebind, borrow: try wiring(borrow))
            let outcome = await coord.runBlocking(request)
            guard case .fault(.borrowStepFailed(.step(.other))) = outcome else {
                Issue.record("expected borrowStepFailed, got \(outcome)"); continue
            }
            #expect(ProcessExitCode.code(for: outcome) == 1)
            #expect(borrow.read { $0.rollbackCount } == 0 && rebind.read { $0.rollbackCount } == 0)
        }
    }

    /// 차용 중에는 레인 `cc` 의 리바인드가 메커니즘에 닿기 전에 거부되고, 잠금은 정상으로 풀려 뒤
    /// 요청이 그대로 돈다.
    @Test func exclusionRefusesBeforeAnyMechanismCall() async throws {
        let rebind = FakeMutationMechanism()
        let borrow = makeBorrowFakeMechanism()
        let store = InMemoryBorrowRecordStore(.valid(BorrowRecordTests.record(.borrowed(.steady))))
        let coord = try makeBorrowCoordinator(rebind: rebind, borrow: try wiring(borrow, store: store))
        let expectRebind = MutationRequest(intent: .rebind(lane: .cc, targetSlug: "b"),
                                           precondition: .expect(slug: "a", generation: 1),
                                           actor: .scheduler, coalescingKey: .rebind(.cc))
        #expect(await coord.runBlocking(expectRebind) == .fault(.laneHeldByBorrow(.borrowed(.steady))))
        #expect(await coord.runBlocking(self.rebind("b")) == .fault(.laneHeldByBorrow(.borrowed(.steady))))
        #expect(rebind.read { $0.observeCount } == 0 && rebind.read { $0.applyCount } == 0)
        // 차용 의도는 배제를 지난다.
        guard case .borrowTransitioned = await coord.runBlocking(reconcileRequest()) else {
            Issue.record("차용 의도는 배제를 지나야 한다"); return
        }
        #expect(store.writeAttempts == 0)
    }

    /// 대기 중인 같은 진행 둘은 큐에서 하나로 병합되고, 같은 차용 둘은 병합되지 않는다. 디바운스 창을
    /// 0 으로 두어 디바운스와 떼어 본다.
    @Test func pendingReconcilesCoalesceButBorrowsDoNot() async throws {
        for (request, expectedApplies) in [(reconcileRequest(), 1), (borrowRequest(), 2)] {
            let rebind = FakeMutationMechanism()
            rebind.configure { $0.applyDelay = .milliseconds(400) }
            let borrow = makeBorrowFakeMechanism()
            let coord = try makeBorrowCoordinator(rebind: rebind, borrow: try wiring(borrow),
                                                  config: CoordinatorConfig(debounceWindow: .zero))
            let holder = coord.submit(self.rebind("b"))
            await OffPool.pause(.milliseconds(60))     // 앞 변형이 게이트를 쥘 시간
            let first = coord.submit(request)
            await OffPool.pause(.milliseconds(60))     // 첫 요청이 대기열에 들어갈 시간
            let second = coord.submit(request)
            let firstOutcome = await first.outcome
            let secondOutcome = await second.outcome
            _ = await holder.outcome
            #expect(firstOutcome == secondOutcome)
            #expect(borrow.read { $0.applyCount } == expectedApplies, "\(request.intent)")
        }
    }
}
