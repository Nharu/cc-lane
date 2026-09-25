import Foundation

/// 사람이 레인을 본 순간의 관측. 재바인딩은 이 관측을 들고 와야 한다.
struct RebindTicket: Equatable, Sendable {
    let lane: LaneID
    /// 그 순간의 레거시 generation. 실행 시점에 이 값이 바뀌었으면 레거시 도구가 끼어든 것이다.
    let legacy: LegacyGenerationReading
}

/// 앞문이 조정자에 넘기기 전에 거절한 이유.
enum RebindRefusal: Error, Equatable, Sendable {
    case unknownLane(String)
    case directory(DirectoryMutationVerdict)
    case legacy(LegacyInterlockVerdict)
}

/// 앞문의 결과.
enum InteractiveRebindResult: Equatable, Sendable {
    /// 조정자에 **아무것도 제출하지 않았다.**
    case refused(RebindRefusal)
    /// 조정자가 돌려준 결과.
    case completed(MutationOutcome)
}

/// 대화형 재바인딩의 앞문.
///
/// 두 판정을 조정자 **앞에서** 한다 — 살아 있는 임대를 쥔 디렉터리인지, 그리고 사람이 본 뒤
/// 레거시 도구가 그 레인을 스왑했는지. 거절이면 조정자에 요청을 넣지 않는다. 조정자 안으로 넘긴
/// 뒤의 거절은 게이트·레인 락·사이드카·감사 로그를 거친 「실패한 변형」으로 기록되지만, 이 둘은
/// 변형이 시작되지도 않은 거절이라 그 경로에 태울 이유가 없다.
///
/// 판정과 락 취득 사이의 창은 남는다. 임대 기록자와 레거시 도구 모두 이쪽의 락을 잡지 않으므로,
/// 이 앞문이 할 수 있는 것은 실행 직전에 새로 읽는 것까지다.
struct InteractiveRebind: Sendable {
    let env: EngineEnv
    let directoryGuard: DirectoryMutationGuard
    let interlock: LegacyCoexistenceInterlock
    let coordinator: MutationCoordinator

    init(env: EngineEnv, directoryGuard: DirectoryMutationGuard,
         interlock: LegacyCoexistenceInterlock, coordinator: MutationCoordinator) {
        self.env = env
        self.directoryGuard = directoryGuard
        self.interlock = interlock
        self.coordinator = coordinator
    }

    /// 사람에게 레인을 보여 주는 시점에 부른다.
    func prepare(lane: LaneID) -> Result<RebindTicket, RebindRefusal> {
        let layout: LaneConfigLayout
        do { layout = try env.laneConfig(lane.rawValue) } catch { return .failure(.unknownLane(lane.rawValue)) }
        switch interlock.observe(documentFile: layout.documentFile) {
        case .success(let reading):
            return .success(RebindTicket(lane: lane, legacy: reading))
        case .failure(let fault):
            return .failure(.legacy(.refusedUndecidable(fault)))
        }
    }

    func rebind(_ ticket: RebindTicket, targetSlug: String,
                precondition: MutationPrecondition = .none,
                actor: AuditActor = .cli) async -> InteractiveRebindResult {
        let layout: LaneConfigLayout
        do { layout = try env.laneConfig(ticket.lane.rawValue) } catch {
            return .refused(.unknownLane(ticket.lane.rawValue))
        }
        let directory = directoryGuard.admit(.rebind, directory: layout.root)
        guard directory == .allow else { return .refused(.directory(directory)) }
        let legacy = interlock.admit(documentFile: layout.documentFile, since: ticket.legacy)
        guard legacy == .allow else { return .refused(.legacy(legacy)) }

        let request = MutationRequest(intent: .rebind(lane: ticket.lane, targetSlug: targetSlug),
                                      precondition: precondition, actor: actor,
                                      coalescingKey: .rebind(ticket.lane))
        return .completed(await coordinator.submit(request).outcome)
    }
}
