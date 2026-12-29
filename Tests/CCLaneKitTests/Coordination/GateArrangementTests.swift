import Testing
import Foundation
import CCLaneKit

/// 게이트 축약 배치의 회귀 방어. 판정은 **mechanism 호출 횟수만**으로 한다.
///
/// 결과 케이스에서 병합 신호가 사라졌으므로 귀속을 단언할 대상이 없고, 그 대신 "무엇이 몇 번
/// 실행됐는가"가 술어를 온전히 나른다. 그 대가로 **파킹 전제가 단언된 것에서 구성된 것으로
/// 격하됐다** — 전제 실패와 술어 실패가 같은 빨강을 공유하므로, 아래 단언들의 실패 메시지는 두
/// 원인을 함께 명시한다. 완화는 셋이다: 홀더의 apply 진입은 유계 폴링으로 단언하고, 파킹은
/// 축약 술어가 걸린 테스트에서 `gate_parked` 감사 이벤트의 유계 폴링으로 단언하되 나머지에서는 하한
/// 정착으로 구성하고, 스위트가 짧아 카나리에서 반복 실행할 수 있다.
///
/// **모든 대기는 유계다.** 홀더가 살아 있는 동안의 무계 대기는 술어가 깨진 구현에서 실패가 아니라
/// hang이 되고, 그 hang은 어느 명제가 깨졌는지 말해 주지 않는다.
@Suite(.offPool) struct GateArrangementTests {
    private let trash = FixtureTrash()

    /// 파킹이 정착하기까지의 하한. 단언이 아니라 구성이다.
    private let parkingFloor = Duration.milliseconds(60)
    /// 홀더가 apply에 진입했는지 확인하는 유계 폴링의 상한.
    private let entryBudget = Duration.seconds(3)

    private func makeCoordinator(_ mechanism: FakeMutationMechanism,
                                 audit: InMemoryAuditLog = InMemoryAuditLog()) throws -> MutationCoordinator {
        let vault = testTemporaryRoot
            .appendingPathComponent("cc-lane-arrange-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        trash.track(vault)
        return MutationCoordinator(vaultDirectory: vault,
                                   laneLock: try LaneLock(vaultDirectory: vault),
                                   mechanism: mechanism,
                                   childSpawner: NoopChildSpawner(),
                                   audit: audit,
                                   sidecarWriter: InMemoryAtomicWriter(),
                                   // 디바운스 창을 0으로 두어 이 스위트가 재는 것이 **게이트 대기열
                                   // 축약**뿐임을 보장한다. 창이 열려 있으면 디바운스 원장이 먼저
                                   // 병합해 대기열 술어가 관측되지 않는다.
                                   config: CoordinatorConfig(debounceWindow: .zero))
    }

    private func rebind(_ lane: LaneID, _ target: String, key: CoalescingKey? = nil,
                        actor: AuditActor = .menubar) -> MutationRequest {
        MutationRequest(intent: .rebind(lane: lane, targetSlug: target),
                        precondition: .none, actor: actor, coalescingKey: key ?? .rebind(lane))
    }

    private func rollback(_ lane: LaneID = .cc) -> MutationRequest {
        MutationRequest(intent: .rollback(lane: lane),
                        precondition: .none, actor: .menubar, coalescingKey: .rollback(lane))
    }

    private func refresh(_ slug: String) -> MutationRequest {
        MutationRequest(intent: .refresh(slug: slug),
                        precondition: .none, actor: .menubar, coalescingKey: .refresh(slug: slug))
    }

    /// 홀더가 실제로 스텝에 진입했음을 **단언**한다. 이 전제가 서지 않으면 이후 요청은 파킹되지
    /// 않고 그냥 순차 실행되며, 그때 개수 단언은 술어와 무관한 이유로 통과하거나 실패한다.
    private func requireStepEntry(_ observed: @escaping @Sendable () -> Int,
                                  atLeast target: Int,
                                  what: String) async throws {
        let deadline = Date().addingTimeInterval(entryBudget.asSeconds)
        while Date() < deadline {
            if observed() >= target { return }
            await OffPool.pause(.milliseconds(10))
        }
        Issue.record("전제 불성립: \(what)이 \(entryBudget) 안에 \(target)회에 도달하지 못했다 (관측 \(observed())회)")
    }

    /// 게이트에 실제로 파킹된 요청 수. 코디네이터가 파킹 직전에 남기는 `gate_parked` 감사 이벤트를
    /// 센다 — 축약된 요청은 파킹 전에 반환하므로 이 이벤트를 남기지 않는다. 파킹 전제를 시간 하한으로
    /// 구성하는 대신 이 값으로 **단언**하면, 전제가 무너진 실행이 술어 실패와 구별된다.
    private func parkedCount(_ audit: InMemoryAuditLog) -> Int {
        audit.recorded().filter { $0.event == "gate_parked" }.count
    }

    /// 파킹된 롤백은 병합하지 않는다.
    ///
    /// 요청이 **셋**이어야 이 술어가 검출력을 갖는다. 둘이면 두 번째가 도착할 때 대기열이 비어 있어
    /// 축약 제외 여부와 무관하게 파킹되므로, 롤백을 제외 목록에서 빼는 변형이 생존한다. 세 번째가
    /// 있어야 그 변형이 "두 번째로 병합"을 시도하고 개수가 갈린다.
    @Test func parkedRollbacksBothExecuteThreeStage() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.rollbackDelay = .milliseconds(400) }
        let coord = try makeCoordinator(mech)

        let holder = coord.submit(rollback())
        try await requireStepEntry({ mech.read { $0.rollbackCount } }, atLeast: 1, what: "홀더 롤백의 스텝 진입")
        let parked = coord.submit(rollback())
        await OffPool.pause(parkingFloor)
        let third = coord.submit(rollback())
        await OffPool.pause(parkingFloor)

        _ = await holder.outcome
        _ = await parked.outcome
        _ = await third.outcome

        let count = mech.read { $0.rollbackCount }
        #expect(count == 3, "롤백 실행 횟수가 3이 아니라 \(count)다 — 파킹된 롤백이 병합됐거나(술어 실패) 파킹 자체가 구성되지 않았다(전제 실패)")
    }

    /// 축약 판정은 대기열 **전체 스캔**이다. 선두만 조회하면 큐 뒤쪽의 일치 waiter를 놓쳐 같은
    /// 스왑이 두 번 실행된다.
    @Test func coalescingScansWholeQueueNotJustHead() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(500) }
        let audit = InMemoryAuditLog()
        let coord = try makeCoordinator(mech, audit: audit)

        let holder = coord.submit(rebind(.cc, "b"))
        try await requireStepEntry({ mech.read { $0.applyCount } }, atLeast: 1, what: "홀더 rebind의 스텝 진입")
        // 선두 waiter는 일치하지 않는 요청이다.
        let head = coord.submit(refresh("c"))
        try await requireStepEntry({ parkedCount(audit) }, atLeast: 1, what: "선두 waiter의 파킹")
        // 뒤쪽 waiter가 일치 대상이다.
        let tail = coord.submit(rebind(.cc, "b"))
        try await requireStepEntry({ parkedCount(audit) }, atLeast: 2, what: "뒤쪽 waiter의 파킹")
        // 이 요청은 선두가 아니라 뒤쪽 waiter로 병합돼야 한다.
        let merged = coord.submit(rebind(.cc, "b"))
        await OffPool.pause(parkingFloor)

        _ = await holder.outcome
        _ = await head.outcome
        _ = await tail.outcome
        _ = await merged.outcome

        let count = mech.read { $0.applyCount }
        #expect(count == 3, "apply 실행 횟수가 3이 아니라 \(count)다 — 축약이 대기열 선두만 봤거나(술어 실패) 파킹 순서가 구성되지 않았다(전제 실패)")
    }

    /// 파킹된 동일 요청 뒤에 온 동일 요청은 **실제로 병합된다.**
    ///
    /// 나머지 테스트는 모두 「병합되지 않음」을 기대하므로, 대기열 축약을 통째로 지워도 그들은
    /// 초록이다 — 과잉 병합 방향만 닫고 과소 병합 방향은 열어 둔다. 이 테스트가 그 반대 방향을
    /// 잰다: 홀더 1 + 파킹 1 + 병합 1 이면 apply는 두 번이어야 하고, 병합된 요청은 파킹되지 않는다.
    @Test func identicalParkedRequestIsCoalesced() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(500) }
        let audit = InMemoryAuditLog()
        let coord = try makeCoordinator(mech, audit: audit)

        let holder = coord.submit(rebind(.cc, "b"))
        try await requireStepEntry({ mech.read { $0.applyCount } }, atLeast: 1, what: "홀더 rebind의 스텝 진입")
        let parked = coord.submit(rebind(.cc, "b"))
        try await requireStepEntry({ parkedCount(audit) }, atLeast: 1, what: "동일 요청의 파킹")
        let merged = coord.submit(rebind(.cc, "b"))
        await OffPool.pause(parkingFloor)

        _ = await holder.outcome
        _ = await parked.outcome
        _ = await merged.outcome

        let count = mech.read { $0.applyCount }
        #expect(count == 2, "apply 실행 횟수가 2가 아니라 \(count)다 — 파킹된 동일 요청으로 병합되지 않았다")
        #expect(parkedCount(audit) == 1, "병합돼야 할 요청이 파킹됐다 — 파킹 \(parkedCount(audit))건")
    }

    /// CLI 진입점은 축약 대상이 아니다 — 명시적 변형이 무동작이 되면 계약이 뚫린다.
    @Test func runBlockingIsNeverCoalescedThreeStage() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(400) }
        let coord = try makeCoordinator(mech)

        let holder = coord.submit(rebind(.cc, "b"))
        try await requireStepEntry({ mech.read { $0.applyCount } }, atLeast: 1, what: "홀더 rebind의 스텝 진입")
        let parked = coord.submit(rebind(.cc, "b"))
        await OffPool.pause(parkingFloor)
        let cli = await coord.runBlocking(rebind(.cc, "b", actor: .cli))

        _ = await holder.outcome
        _ = await parked.outcome

        if case .fault = cli { Issue.record("CLI 변형이 fault로 끝났다: \(cli)") }
        let count = mech.read { $0.applyCount }
        #expect(count == 3, "apply 실행 횟수가 3이 아니라 \(count)다 — CLI 요청이 축약됐거나(술어 실패) 파킹이 구성되지 않았다(전제 실패)")
    }

    /// 축약 술어는 **키 ∧ intent ∧ precondition**이다. 어느 한 축만으로 판정하면 다른 축이 다른
    /// 요청이 조용히 삼켜진다.
    ///
    /// 키를 명시로 받는 요청 표면을 이용해 "키만 다른 요청"과 "intent만 다른 요청"을 각각 만든다 —
    /// 그래야 키 비교를 제거하는 변형과 술어를 키만으로 축소하는 변형이 **둘 다** 잡힌다.
    @Test func divergentCoalescingKeysDoNotMerge() async throws {
        let mech = FakeMutationMechanism()
        mech.configure { $0.applyDelay = .milliseconds(600) }
        let coord = try makeCoordinator(mech)

        let holder = coord.submit(rebind(.cc, "b"))
        try await requireStepEntry({ mech.read { $0.applyCount } }, atLeast: 1, what: "홀더 rebind의 스텝 진입")
        let parked = coord.submit(rebind(.cc, "b"))
        await OffPool.pause(parkingFloor)
        // 같은 intent·precondition, 다른 키 → 키 비교를 제거하면 병합된다.
        let sameIntentOtherKey = coord.submit(rebind(.cc, "b", key: .refresh(slug: "b")))
        await OffPool.pause(parkingFloor)
        // 같은 키, 다른 intent → 술어를 키만으로 축소하면 병합된다.
        let sameKeyOtherIntent = coord.submit(rebind(.cc, "c"))
        await OffPool.pause(parkingFloor)

        _ = await holder.outcome
        _ = await parked.outcome
        _ = await sameIntentOtherKey.outcome
        _ = await sameKeyOtherIntent.outcome

        let count = mech.read { $0.applyCount }
        #expect(count == 4, "apply 실행 횟수가 4가 아니라 \(count)다 — 술어가 한 축으로 축소됐거나(술어 실패) 파킹이 구성되지 않았다(전제 실패)")
    }
}

extension Duration {
    /// 테스트가 유계 폴링 상한을 초로 환산할 때 쓴다.
    var asSeconds: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
