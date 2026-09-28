import Testing
import Darwin
@testable import CCLaneKit

/// 시드 있는 성질 시험. 실패 메시지마다 시드를 찍어 그 경우를 다시 만들 수 있게 한다.
@Suite struct DirLivenessPropertyTests {
    private static let seeds: Range<UInt64> = 0..<300
    private static let accountHome = "/u/acct"
    private static let configDirs = ["/u/a", "/u/b", "/u/alias", "/u/gone"]
    private static let queryPool = configDirs + ["/u/home/.claude", "/u/acct/.claude", "/u/c", "rel/a"]

    /// 생성한 경우 하나.
    private struct Scenario {
        var processes: [FixtureProcess] = []
        var queries: [String] = []
        var tableFails = false
        /// 판정불가 원인이 반드시 생기는 프로세스가 있다.
        var hasUndetermining = false
        /// 같은 uid 이고 살아 있으며 claude 로 식별되는 pid — 셀 수 있는 것의 상한.
        var countable: Set<pid_t> = []
        var bystanders: Set<pid_t> = []
        var zombies: Set<pid_t> = []
        var otherUser: Set<pid_t> = []

        func table(_ processes: [FixtureProcess]? = nil) -> FixtureProcessTable {
            tableFails ? FixtureProcessTable(snapshotFailure: EIO) : FixtureProcessTable(processes ?? self.processes)
        }
    }

    private static func resolver() -> FixtureResolver {
        FixtureResolver(["/u/alias": .resolved("/u/a"), "/u/gone": .nonexistent, "/u/gone/.claude": .nonexistent])
    }

    private static func census(_ table: FixtureProcessTable) -> DirLivenessCensus {
        DirLivenessCensus(accountHome: accountHome, invokingUID: FixtureUID.me, source: table, resolver: resolver())
    }

    private static func scenario(_ rng: inout SeededGenerator) -> Scenario {
        var scenario = Scenario()
        scenario.tableFails = Int.random(in: 0..<16, using: &rng) == 0
        var pids = Array(pid_t(100)..<pid_t(200))
        pids.shuffle(using: &rng)
        for pid in pids.prefix(Int.random(in: 0..<8, using: &rng)) {
            let dir = configDirs.randomElement(using: &rng)!
            switch Int.random(in: 0..<16, using: &rng) {
            case 0...2:
                scenario.processes.append(.bystander(pid: pid, isZombie: Bool.random(using: &rng)))
                scenario.bystanders.insert(pid)
            case 3...6:
                scenario.processes.append(.nativeClaude(pid: pid, environment: ["CLAUDE_CONFIG_DIR=\(dir)"]))
                scenario.countable.insert(pid)
            case 7...8:
                let environment = Bool.random(using: &rng) ? ["HOME=/u/home"] : ["PATH=/bin"]
                scenario.processes.append(.nativeClaude(pid: pid, environment: environment))
                scenario.countable.insert(pid)
            case 9...10:
                scenario.processes.append(.node(pid: pid, argv: ["claude", "", ""], environment: ["CLAUDE_CONFIG_DIR=\(dir)"]))
                scenario.countable.insert(pid)
            case 11:
                scenario.processes.append(.node(pid: pid, argv: ["node", "server.js"], environment: ["CLAUDE_CONFIG_DIR=\(dir)"]))
            case 12...13:
                var zombie = FixtureProcess.nativeClaude(pid: pid, environment: ["CLAUDE_CONFIG_DIR=\(dir)"])
                zombie.isZombie = true
                scenario.processes.append(zombie)
                scenario.zombies.insert(pid)
            case 14:
                scenario.processes.append(.nativeClaude(pid: pid, uid: FixtureUID.other, environment: ["CLAUDE_CONFIG_DIR=\(dir)"]))
                scenario.otherUser.insert(pid)
                scenario.hasUndetermining = true
            case 15:
                var broken = FixtureProcess.nativeClaude(pid: pid, environment: ["CLAUDE_CONFIG_DIR=\(dir)"])
                broken.argumentArea = .failed(errno: EINVAL)
                if Bool.random(using: &rng) { broken.recheck = .absent }
                scenario.processes.append(broken)
                scenario.hasUndetermining = true
            default:
                Issue.record("생성기 범위 밖")
            }
        }
        for _ in 0..<Int.random(in: 1..<6, using: &rng) {
            scenario.queries.append(queryPool.randomElement(using: &rng)!)
        }
        return scenario
    }

    /// 시드마다 경우를 만들어 `body` 에 넘긴다.
    private func forEachSeed(_ body: (UInt64, Scenario) -> Void) {
        for seed in Self.seeds {
            var rng = SeededGenerator(seed: seed)
            body(seed, Self.scenario(&rng))
        }
    }

    private func isUndeterminable(_ verdict: DirLiveness) -> Bool {
        switch verdict {
        case .undeterminable:
            return true
        case .idle, .live:
            return false
        }
    }

    // MARK: - 판정 집합

    @Test func undeterminedProcessOrUnreadableTableMakesEveryQueryUndeterminable() {
        forEachSeed { seed, scenario in
            guard scenario.tableFails || scenario.hasUndetermining else { return }
            for verdict in Self.census(scenario.table()).liveness(of: scenario.queries) {
                #expect(isUndeterminable(verdict), "시드 \(seed): 판정불가여야 할 질의가 판정됐다")
            }
        }
    }

    @Test func idleNeverCarriesCountsOrCauses() {
        forEachSeed { seed, scenario in
            for verdict in Self.census(scenario.table()).liveness(of: scenario.queries) {
                switch verdict {
                case .idle:
                    #expect(counted(of: verdict) == .empty && causes(of: verdict).isEmpty, "시드 \(seed)")
                case .live(_, let usage):
                    #expect(usage.count > 0, "시드 \(seed): 센 것이 없는 .live")
                case .undeterminable(_, _, let reasons):
                    #expect(!reasons.isEmpty, "시드 \(seed): 원인이 없는 판정불가")
                }
            }
        }
    }

    @Test func addingProcessesNeverCreatesIdle() {
        forEachSeed { seed, scenario in
            guard !scenario.tableFails, !scenario.processes.isEmpty else { return }
            let fewer = Array(scenario.processes.dropLast())
            let before = Self.census(FixtureProcessTable(fewer)).liveness(of: scenario.queries)
            let after = Self.census(FixtureProcessTable(scenario.processes)).liveness(of: scenario.queries)
            for (old, new) in zip(before, after) where !old.isProvenIdle {
                #expect(!new.isProvenIdle, "시드 \(seed): 프로세스를 더했더니 유휴가 생겼다")
            }
        }
    }

    @Test func permutingSnapshotChangesNoVerdict() {
        forEachSeed { seed, scenario in
            var rng = SeededGenerator(seed: seed ^ 0xA5A5)
            let shuffled = scenario.processes.shuffled(using: &rng)
            let original = Self.census(scenario.table()).liveness(of: scenario.queries)
            let permuted = Self.census(scenario.table(shuffled)).liveness(of: scenario.queries)
            #expect(original == permuted, "시드 \(seed): 스냅숏 순서가 판정을 바꿨다")
        }
    }

    @Test func outputCountEqualsInputCount() {
        forEachSeed { seed, scenario in
            #expect(Self.census(scenario.table()).liveness(of: scenario.queries).count == scenario.queries.count,
                    "시드 \(seed)")
        }
    }

    @Test func pidIsInAtMostOneGroup() {
        forEachSeed { seed, scenario in
            var homes: [pid_t: Set<String>] = [:]
            for verdict in Self.census(scenario.table()).liveness(of: scenario.queries) {
                let lists = Array(counted(of: verdict).bySpelling.values)
                let all = lists.flatMap { $0 }
                #expect(Set(all).count == all.count, "시드 \(seed): 한 판정 안에서 pid 가 두 번 나왔다")
                guard let path = resolvedPath(of: verdict) else { continue }
                for pid in all { homes[pid, default: []].insert(path) }
            }
            for (pid, paths) in homes {
                #expect(paths.count <= 1, "시드 \(seed): pid \(pid) 가 두 묶음에 있다")
            }
        }
    }

    @Test func countedIsSubsetOfAcceptedLivePids() {
        forEachSeed { seed, scenario in
            for verdict in Self.census(scenario.table()).liveness(of: scenario.queries) {
                let pids = Set(counted(of: verdict).bySpelling.values.joined())
                #expect(pids.isSubset(of: scenario.countable), "시드 \(seed): 셀 수 없는 pid 를 셌다")
            }
        }
    }

    @Test func readBudgetHolds() {
        forEachSeed { seed, scenario in
            let table = scenario.table()
            _ = Self.census(table).liveness(of: scenario.queries)
            #expect(table.snapshotCount == 1, "시드 \(seed): 호출당 스냅숏이 한 번이 아니다")
            if scenario.tableFails {
                #expect(table.perPidReadCount == 0, "시드 \(seed): 스냅숏 실패 뒤 pid 별 판독")
                return
            }
            for pid in scenario.bystanders.union(scenario.zombies) {
                #expect(table.perPidReadCount(pid) == 0, "시드 \(seed): pid \(pid) 는 판독 0 이어야 한다")
            }
            for pid in scenario.otherUser {
                #expect(table.count(.imagePath, pid) == 1 && table.perPidReadCount(pid) == 1,
                        "시드 \(seed): 다른 uid pid \(pid) 는 이미지 경로만 읽어야 한다")
            }
        }
    }

    // MARK: - 결정적 순서

    @Test func pidArraysAscend() {
        forEachSeed { seed, scenario in
            for verdict in Self.census(scenario.table()).liveness(of: scenario.queries) {
                for list in counted(of: verdict).bySpelling.values {
                    #expect(list == list.sorted(), "시드 \(seed): pid 배열이 오름차순이 아니다")
                }
            }
        }
    }

    @Test func causesAreCanonicallyOrderedWithOnePerPid() {
        forEachSeed { seed, scenario in
            for verdict in Self.census(scenario.table()).liveness(of: scenario.queries) {
                var rank: [Int] = []
                var pids: [pid_t] = []
                for reason in causes(of: verdict) {
                    switch reason {
                    case .queryNotAbsolute, .queryNonexistent, .queryUnresolvable:
                        rank.append(0)
                    case .processTableUnreadable:
                        rank.append(1)
                    case .process(let process):
                        rank.append(2)
                        pids.append(process.pid)
                    }
                }
                #expect(rank == rank.sorted(), "시드 \(seed): 원인 순서가 질의·표·프로세스 순이 아니다")
                #expect(rank.filter { $0 == 0 }.count <= 1 && rank.filter { $0 == 1 }.count <= 1, "시드 \(seed)")
                #expect(pids == pids.sorted() && Set(pids).count == pids.count,
                        "시드 \(seed): 프로세스 원인이 pid 오름차순 하나씩이 아니다")
            }
        }
    }

    @Test func equalInputsGiveEqualVerdicts() {
        forEachSeed { seed, scenario in
            let queries = scenario.queries + scenario.queries
            let verdicts = Self.census(scenario.table()).liveness(of: queries)
            let half = scenario.queries.count
            #expect(Array(verdicts[..<half]) == Array(verdicts[half...]), "시드 \(seed): 같은 질의가 다른 판정을 받았다")
        }
    }

    /// 빈 입력은 퇴화 경우가 아니라 따로 확인한다.
    @Test func emptyQueryListTakesOneSnapshot() {
        let table = FixtureProcessTable([.nativeClaude(pid: 10, environment: ["CLAUDE_CONFIG_DIR=/u/a"])])
        #expect(Self.census(table).liveness(of: []).isEmpty)
        #expect(table.snapshotCount == 1, "빈 입력에서 스냅숏을 건너뛰었다")
    }
}
