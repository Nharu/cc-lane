import Foundation

/// 한 틱의 A단계 사실.
struct GatheredFacts: Sendable, Equatable {
    let policy: PolicyFacts
    let lanes: LaneBindingPass
}

/// B단계 안전 사실. 후보 id 마다 판정 하나.
struct SafetyFacts: Sendable, Equatable {
    let laneRoot: DirSafety
    let candidates: [String: DirSafety]
}

/// 스케줄러가 읽는 사실의 출처. 시험은 읽기 횟수를 세는 가짜로 바꾼다.
protocol SchedulerFactSource: Sendable {
    /// A단계. 매 틱 읽는다.
    func gather(now: Double, wakeEpoch: Double) -> GatheredFacts
    /// B단계. 정책이 「진행」이라고 답할 때와 스왑이 착지한 뒤에만 읽는다.
    func safety(laneRoot: BorrowGroupMember, candidates: [BorrowGroupMember]) -> SafetyFacts
}

/// 제품 사실 출처. 읽는 것은 파일, sysctl 센서스, `kill(pid, 0)` 뿐이다.
struct SchedulerFactsGatherer: SchedulerFactSource {
    let laneRoot: String
    let inventory: InventoryStore
    let lanes: LaneBindingReader
    let usage: ReservedUsageReader
    let leases: RouterLeaseTable
    let census: DirLivenessCensus

    init(laneRoot: String, inventory: InventoryStore, lanes: LaneBindingReader, usage: ReservedUsageReader,
         leases: RouterLeaseTable, census: DirLivenessCensus) {
        self.laneRoot = laneRoot
        self.inventory = inventory
        self.lanes = lanes
        self.usage = usage
        self.leases = leases
        self.census = census
    }

    func gather(now: Double, wakeEpoch: Double) -> GatheredFacts {
        let inventoryFacts = readInventory()
        let pass = lanes.read()
        let usageFacts = usage.read()
        return GatheredFacts(
            policy: PolicyFacts(now: now, wakeEpoch: wakeEpoch, laneRoot: laneRoot, inventory: inventoryFacts,
                                usage: usageFacts, pool: pass.pool, cc: pass.cc, cci: pass.cci),
            lanes: pass)
    }

    /// 인벤토리 판독. 치명 위반이 하나라도 있으면 무효다 — 무효 판정의 범위를 좁히면 손으로 고친 파일의
    /// 어느 위반이 후보 판정에 닿는지를 여기서 다시 증명해야 한다. 연성 위반은 `interactive_lending` 에만
    /// 닿고 이 판독은 그 필드를 읽지 않으므로 무효 사유가 아니다.
    func readInventory() -> InventoryFacts {
        switch inventory.read() {
        case .absent:
            return .unusable("absent")
        case .unreadable(let reason):
            return .unusable(reason)
        case .present(let root):
            let violations = InventoryValidator.fatalViolations(of: root, prefix: inventory.prefix)
            guard violations.isEmpty else { return .unusable("invalid: \(violations.count)") }
            guard let draft = InventoryDraft(root) else { return .unusable("structure") }
            var accounts: [ReservedAccountFacts] = []
            for object in draft.accounts {
                guard let account = InventoryAccount(object) else { return .unusable("account") }
                accounts.append(ReservedAccountFacts(id: account.id, configDir: account.configDir,
                                                     interactiveReserved: account.interactiveReserved,
                                                     unattended: account.unattended))
            }
            return .valid(accounts)
        }
    }

    /// 임대 표를 먼저, 센서스를 다음에 본다. 센서스는 모든 디렉터리를 한 번에 센다.
    func safety(laneRoot: BorrowGroupMember, candidates: [BorrowGroupMember]) -> SafetyFacts {
        let members = [laneRoot] + candidates
        let liveness = census.liveness(of: members.map(\.configDir))
        var verdicts: [DirSafety] = []
        for (index, member) in members.enumerated() {
            verdicts.append(Self.combine(lease: leases.admit(group: [member]),
                                         census: index < liveness.count ? liveness[index] : nil))
        }
        var byCandidate: [String: DirSafety] = [:]
        for (offset, candidate) in candidates.enumerated() {
            byCandidate[candidate.id] = verdicts[offset + 1]
        }
        return SafetyFacts(laneRoot: verdicts[0], candidates: byCandidate)
    }

    static func combine(lease: RouterLeaseVerdict, census: DirLiveness?) -> DirSafety {
        switch lease {
        case .refusedLiveLease, .refusedRunnerLease: return .leased
        case .refusedUndecidable: return .undecidable
        case .allow: break
        }
        switch census {
        case .idle: return .idle
        case .live: return .live
        case .undeterminable, nil: return .undecidable
        }
    }
}
