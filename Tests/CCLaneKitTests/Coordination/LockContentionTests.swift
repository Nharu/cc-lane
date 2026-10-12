import Testing
import Foundation
import Darwin
@testable import CCLaneKit

/// 유계 락 취득의 회귀 게이트.
///
/// 무바운드 취득에서는 이 네 술어가 전부 관측 불가능했다 — 대기가 미러에도 감사에도 나타나지 않고,
/// 취득 실패 경로 자체가 도달 불가능한 죽은 분기였다. 유계 취득이 그 분기를 살려낸 뒤에야 종단
/// 의무(미러 정리·hand-off)를 고정하는 것이 의미를 갖는다.
///
/// 홀더는 **별도 프로세스**다. 같은 프로세스에서 재취득하면 같은 open file description이라 rc=0
/// no-op이 되어 경합이 아예 만들어지지 않는다.
@Suite(.offPool) struct LockContentionTests {
    private let trash = FixtureTrash()

    private struct Fixture {
        let vault: URL
        let lockPath: String
        let scriptURL: URL
    }

    private func makeFixture() throws -> Fixture {
        let vault = testTemporaryRoot
            .appendingPathComponent("cc-lane-contend-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        trash.track(vault)
        return Fixture(vault: vault,
                       lockPath: vault.appendingPathComponent("cc-lane.lock").path,
                       scriptURL: try FlockHelper.materialize(trash: trash))
    }

    private func makeCoordinator(_ fixture: Fixture,
                                 mechanism: FakeMutationMechanism,
                                 budget: Duration,
                                 audit: InMemoryAuditLog = InMemoryAuditLog()) throws -> MutationCoordinator {
        MutationCoordinator(vaultDirectory: fixture.vault,
                            laneLock: try LaneLock(vaultDirectory: fixture.vault),
                            mechanism: mechanism,
                            childSpawner: NoopChildSpawner(),
                            audit: audit,
                            // 사이드카 쓰기를 메모리에 둔다 — 이 스위트는 **홀더가 남긴** 사이드카를
                            // 읽는 쪽을 재므로, 우리 쪽 쓰기가 그 파일을 덮어써서는 안 된다.
                            sidecarWriter: InMemoryAtomicWriter(),
                            config: CoordinatorConfig(lockAcquireBudget: budget,
                                                      debounceWindow: .zero))
    }

    private func rebind(_ target: String) -> MutationRequest {
        MutationRequest(intent: .rebind(lane: .cc, targetSlug: target),
                        precondition: .none, actor: .menubar, coalescingKey: .rebind(.cc))
    }

    /// 홀더가 남겼을 사이드카를 흉내낸다. 값은 전부 사이드카에서 온 것이며 우리가 추정한 것이 없다.
    private func writeHolderSidecar(_ fixture: Fixture, pid: Int, startedAt: String) throws {
        let json = """
        {"actor":"cli","lane":"cc","pid":\(pid),"slug":"held","startedAt":"\(startedAt)"}
        """
        try Data(json.utf8).write(to: fixture.vault.appendingPathComponent("cc-lane.lock.holder"))
    }

    /// 락 대기가 watchdog 미러에 보인다.
    ///
    /// 미러를 취득 **이후에** 찍는 구현에서는 이 대기 구간 전체가 "변형 없음"으로 보고된다 —
    /// 관측하려던 정체가 정확히 그 구간에 있는데 사각지대가 된다.
    @Test func lockWaitIsVisibleToWatchdog() async throws {
        let fixture = try makeFixture()
        let mech = FakeMutationMechanism()
        let coord = try makeCoordinator(fixture, mechanism: mech, budget: .seconds(5))
        let holder = try await FlockHelper.startHolder(scriptURL: fixture.scriptURL,
                                                 lockPath: fixture.lockPath, seconds: 1.2)
        defer { kill(holder.processIdentifier, SIGKILL); holder.release() }

        let handle = coord.submit(rebind("b"))

        // 홀더가 살아 있는 동안 미러가 켜져 있어야 한다. 대기는 유계다.
        var seenInFlight = false
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            if coord.clock.inFlightSince() != nil { seenInFlight = true; break }
            await OffPool.pause(.milliseconds(10))
        }
        #expect(seenInFlight, "락 대기 구간이 clock 미러에 나타나지 않았다 — 미러를 취득 이후에 찍고 있다")
        #expect(mech.read { $0.applyCount } == 0, "전제 불성립: 락을 이미 취득해 대기 구간이 없었다")

        let sink = OutcomeSink()
        OffPool.observe { sink.set(await handle.outcome) }
        let outcome = await sink.wait(upTo: 8)
        #expect(outcome != nil, "홀더가 물러난 뒤에도 변형이 종단하지 않았다")
    }

    /// 락을 취득하지 못하고 종단한 변형은 미러를 반드시 내린다.
    ///
    /// 미러를 취득 이전으로 옮긴 변경이 새로 만든 창이 정확히 이것이다 — 그 경로가 미러를 켠 채
    /// 도달하므로, 정리를 빠뜨리면 watchdog이 끝난 변형을 영원히 in-flight로 읽는다.
    @Test func abortedBeforeLockClearsClockMirror() async throws {
        let fixture = try makeFixture()
        let mech = FakeMutationMechanism()
        let coord = try makeCoordinator(fixture, mechanism: mech, budget: .milliseconds(150))
        let holder = try await FlockHelper.startHolder(scriptURL: fixture.scriptURL,
                                                 lockPath: fixture.lockPath, seconds: 2.0)
        defer { kill(holder.processIdentifier, SIGKILL); holder.release() }

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.lockHeldByOtherProcess) = outcome else {
            Issue.record("전제 불성립: 경합이 만들어지지 않아 종단이 \(outcome)"); return
        }
        #expect(coord.clock.inFlightSince() == nil, "락 취득 실패 경로가 미러를 켜 둔 채 종단했다")
        #expect(mech.read { $0.applyCount } == 0)
    }

    /// 예산이 소진되면 홀더 관측값을 실은 fault가 나온다. 값은 **사이드카에서 읽은 것뿐**이다.
    @Test func lockContentionSurfacesHolderFault() async throws {
        let fixture = try makeFixture()
        try writeHolderSidecar(fixture, pid: 424242, startedAt: "2026-01-01T00:00:00.000Z")
        let mech = FakeMutationMechanism()
        let audit = InMemoryAuditLog()
        let coord = try makeCoordinator(fixture, mechanism: mech, budget: .milliseconds(150), audit: audit)
        let holder = try await FlockHelper.startHolder(scriptURL: fixture.scriptURL,
                                                 lockPath: fixture.lockPath, seconds: 2.0)
        defer { kill(holder.processIdentifier, SIGKILL); holder.release() }

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.lockHeldByOtherProcess(let contention)) = outcome else {
            Issue.record("전제 불성립: 경합이 만들어지지 않아 종단이 \(outcome)"); return
        }
        #expect(ProcessExitCode.code(for: outcome) == 1)
        #expect(contention?.holderPid == 424242)
        #expect(contention?.waitedFor == .milliseconds(150))
        // 경합은 프리미티브 고장과 다른 사건이며 감사에서도 갈린다.
        #expect(audit.last(event: "lane_lock_contended") != nil)
        #expect(audit.last(event: "lane_lock_primitive_failed") == nil)
    }

    /// 사이드카가 없으면 값을 **지어내지 않고** 예산 소진 자체만 보고한다.
    @Test func lockContentionWithoutSidecarInventsNothing() async throws {
        let fixture = try makeFixture()
        let mech = FakeMutationMechanism()
        let coord = try makeCoordinator(fixture, mechanism: mech, budget: .milliseconds(150))
        let holder = try await FlockHelper.startHolder(scriptURL: fixture.scriptURL,
                                                 lockPath: fixture.lockPath, seconds: 2.0)
        defer { kill(holder.processIdentifier, SIGKILL); holder.release() }

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.lockHeldByOtherProcess(let contention)) = outcome else {
            Issue.record("전제 불성립: 경합이 만들어지지 않아 종단이 \(outcome)"); return
        }
        #expect(contention == nil)
    }

    /// 락 취득 실패 경로도 게이트를 반드시 넘긴다.
    ///
    /// 이 경로는 게이트를 **정상 취득한 상태**로 도달하므로 hand-off를 빠뜨리면 뒤따르는 변형이
    /// 영구 파킹된다. 그 실패는 값이 아니라 **미해소**로 나타나므로, 아래 대기는 유계여야 한다 —
    /// 무계로 두면 결함이 실패가 아니라 hang이 된다.
    @Test func lockContentionAbortsBeforeLockAndHandsOffGate() async throws {
        let fixture = try makeFixture()
        let mech = FakeMutationMechanism()
        let coord = try makeCoordinator(fixture, mechanism: mech, budget: .milliseconds(150))
        let requestB = rebind("b")
        let requestC = rebind("c")
        // 경합 구성은 홀더의 전용 스레드가 "ACQUIRED" 직후에 한다. 테스트 태스크에서 하면 태스크의 재개
        // 홉이 홀더 보유 시간을 잠식해, 첫 변형이 락을 시도할 때 홀더가 이미 물러나 있다.
        let (holder, handles) = try await FlockHelper.startHolder(scriptURL: fixture.scriptURL,
                                                                  lockPath: fixture.lockPath, seconds: 0.5) {
            let first = coord.submit(requestB)
            let spacing: Duration = .milliseconds(40)   // 두 번째가 게이트에 파킹하도록 구성
            // off-pool: 홀더 전용 스레드 위의 간격이며 협력 스레드를 붙잡지 않는다
            Thread.sleep(forTimeInterval: Double(spacing.components.seconds)
                                          + Double(spacing.components.attoseconds) / 1e18)
            let second = coord.submit(requestC)
            return (first: first, second: second)
        }
        defer { holder.release() }
        let (first, second) = handles

        let firstSink = OutcomeSink()
        let secondSink = OutcomeSink()
        OffPool.observe { firstSink.set(await first.outcome) }
        OffPool.observe { secondSink.set(await second.outcome) }

        guard let firstOutcome = await firstSink.wait(upTo: 5) else {
            Issue.record("첫 변형이 종단하지 않았다"); return
        }
        guard case .fault(.lockHeldByOtherProcess) = firstOutcome else {
            Issue.record("전제 불성립: 경합이 만들어지지 않아 첫 종단이 \(firstOutcome)"); return
        }
        let secondOutcome = await secondSink.wait(upTo: 5)
        #expect(secondOutcome != nil, "락 취득 실패 경로가 게이트를 넘기지 않아 후속 변형이 영구 파킹됐다")

        kill(holder.processIdentifier, SIGKILL)
        await holder.reap()

        // 홀더가 물러난 뒤에는 정상 변형이 통과한다 — 게이트도 락도 남아 있지 않다.
        let recovered = await coord.runBlocking(rebind("d"))
        guard case .applied = recovered else {
            Issue.record("경합 이후 정상 변형이 통과하지 못했다: \(recovered)"); return
        }
    }

    // MARK: - 한 핵심과 두 조정자

    /// 메커니즘이 `apply` 에 들어올 때까지 유계로 기다린다.
    private func waitForApply(_ mech: FakeMutationMechanism, count: Int = 1) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if mech.read({ $0.applyCount }) >= count { return true }
            await OffPool.pause(.milliseconds(10))
        }
        return false
    }

    /// 레인 핵심의 모양: 잠금 하나와 그 위의 조정자 하나. 차용 의도가 메커니즘에 붙잡힌 동안 낸 `.rebind` 는
    /// 잠금 예산을 쓰지 않고 게이트에서 기다렸다가 제출 순서대로 끝난다. 같은 잠금의 차용 탐침은 그 보유를
    /// 보고, 차용 틱은 잠금 바쁨으로 건너뛴다.
    @Test func oneCoreSerializesBorrowAndRebindWithoutContention() async throws {
        let fixture = try makeFixture()
        let laneLock = try LaneLock(vaultDirectory: fixture.vault)
        let probe = BorrowLaneLockProbe(laneLock)
        let borrowMech = makeBorrowFakeMechanism()
        borrowMech.configure { $0.applyDelay = .milliseconds(600) }
        let rebindMech = FakeMutationMechanism()
        let coord = MutationCoordinator(
            vaultDirectory: fixture.vault, laneLock: laneLock, mechanism: rebindMech,
            childSpawner: NoopChildSpawner(), audit: InMemoryAuditLog(), sidecarWriter: InMemoryAtomicWriter(),
            config: CoordinatorConfig(lockAcquireBudget: .milliseconds(50), debounceWindow: .zero),
            borrow: makeBorrowWiring(mechanism: borrowMech, store: InMemoryBorrowRecordStore(), root: fixture.vault))

        let reconcile = coord.submit(MutationRequest(intent: .reconcileBorrow(lane: .cc), precondition: .none,
                                                     actor: .scheduler, coalescingKey: .reconcileBorrow(.cc)))
        guard await waitForApply(borrowMech) else {
            Issue.record("전제 불성립: 차용 의도가 메커니즘에 닿지 않았다"); return
        }
        let rebindHandle = coord.submit(rebind("b"))

        // 붙잡힌 동안 차용 탐침은 보유를 보고, 차용 틱은 제출하지 않는다.
        #expect(probe.probe() == .heldByOther)
        let rig = BorrowControllerRig(record: .valid(BorrowRecordTests.record(.returning(.writeback))))
        let controller = rig.controller(lock: probe)
        await controller.tick(now: BorrowPolicyFixture.now)
        #expect(rig.submitted.isEmpty)
        #expect(await controller.takeTickReport()?.lockBusySkipped == true)

        let firstSink = OutcomeSink()
        let secondSink = OutcomeSink()
        OffPool.observe { firstSink.set(await reconcile.outcome) }
        OffPool.observe { secondSink.set(await rebindHandle.outcome) }
        guard let first = await firstSink.wait(upTo: 8), let second = await secondSink.wait(upTo: 8) else {
            Issue.record("두 변형이 모두 종단하지 않았다"); return
        }
        guard case .borrowTransitioned = first else {
            Issue.record("차용 의도가 끝나지 않았다: \(first)"); return
        }
        guard case .applied = second else {
            Issue.record("한 잠금 위의 리바인드가 다퉜다: \(second)"); return
        }
        #expect(borrowMech.read { $0.applyCompletedCount } == 1)
        #expect(rebindMech.read { $0.applyCount } == 1)
        #expect(probe.probe() == .free)
    }

    /// 접기 전의 모양: 잠금 둘과 조정자 둘. 첫째가 붙잡은 동안 둘째는 예산을 다 쓰고 같은 프로세스를
    /// 홀더로 보고한다.
    @Test func twoCoordinatorsOnTwoLocksContend() async throws {
        let fixture = try makeFixture()
        let holdingMech = FakeMutationMechanism()
        holdingMech.configure { $0.applyDelay = .milliseconds(600) }
        let config = CoordinatorConfig(lockAcquireBudget: .milliseconds(50), debounceWindow: .zero)
        let holding = MutationCoordinator(
            vaultDirectory: fixture.vault, laneLock: try LaneLock(vaultDirectory: fixture.vault),
            mechanism: holdingMech, childSpawner: NoopChildSpawner(), audit: InMemoryAuditLog(),
            sidecarWriter: FileSystemAtomicWriter(), config: config)
        let waitingMech = FakeMutationMechanism()
        let waiting = MutationCoordinator(
            vaultDirectory: fixture.vault, laneLock: try LaneLock(vaultDirectory: fixture.vault),
            mechanism: waitingMech, childSpawner: NoopChildSpawner(), audit: InMemoryAuditLog(),
            sidecarWriter: InMemoryAtomicWriter(), config: config)

        let held = holding.submit(rebind("b"))
        guard await waitForApply(holdingMech) else {
            Issue.record("전제 불성립: 첫 조정자가 메커니즘에 닿지 않았다"); return
        }
        let outcome = await waiting.runBlocking(rebind("c"))
        guard case .fault(.lockHeldByOtherProcess(let contention)) = outcome else {
            Issue.record("두 잠금 위의 두 조정자가 다투지 않았다: \(outcome)"); return
        }
        #expect(contention?.holderPid == getpid())
        #expect(waitingMech.read { $0.applyCount } == 0)

        let sink = OutcomeSink()
        OffPool.observe { sink.set(await held.outcome) }
        #expect(await sink.wait(upTo: 8) != nil)
    }
}
