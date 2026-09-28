import Testing
import Darwin
import Foundation
@testable import CCLaneKit

/// 실제 자식 프로세스와 실제 `DarwinProcessTable` 로 도는 종단 시험.
///
/// 실제 claude CLI 없이 식별하려고 C 스텁을 컴파일해 `bin/claude`(이름 규칙)와
/// `claude/versions/9.9.9`(버전 경로 규칙)로 내놓는다. 이 기계와 러너에는 무관한 실제 claude
/// 프로세스가 표를 함께 쓰므로 센 집합은 하한이다 — 합계는 단언하지 않고 소속만 본다. 판정을
/// 통째로 비교하지 않는 것도 같은 이유다: 실패 시 두 피연산자가 로그에 찍혀 남의 프로세스의 원문
/// 설정 디렉터리 철자가 샌다.
@Suite struct DirLivenessSmokeTests {
    private let trash = FixtureTrash()

    private static let pollInterval: Duration = .milliseconds(50)
    private static let pollLimit: Duration = .seconds(5)
    private static let reapTimeout: TimeInterval = 5

    private struct Child {
        let label: String
        let pid: pid_t
    }

    /// 질의 순서. 인덱스로 판정을 읽는다.
    private enum Query: Int, CaseIterable {
        case cfgA, cfgB, alias, home, account
    }

    @Test func realChildrenAreAttributedToTheirDirectories() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cc-lane-census-\(UUID().uuidString)")
        trash.track(root)
        let base = root.path
        // 질의하는 디렉터리는 모두 질의 전에 있어야 한다. 없으면 질의가 `.queryNonexistent` 로
        // 판정불가가 되어, 소속 실패가 아닌 다른 실패로 보인다.
        let fileManager = FileManager.default
        for directory in ["cfgA", "cfgB", "home/.claude", "account/.claude", "bin", "claude/versions", "link"] {
            try fileManager.createDirectory(atPath: "\(base)/\(directory)", withIntermediateDirectories: true)
        }
        try fileManager.createSymbolicLink(atPath: "\(base)/alias", withDestinationPath: "\(base)/cfgB")

        let namedStub = "\(base)/bin/claude"
        try await CensusChildSpawn.compileStub(in: root, output: URL(fileURLWithPath: namedStub))
        try fileManager.copyItem(atPath: namedStub, toPath: "\(base)/claude/versions/9.9.9")
        try fileManager.createSymbolicLink(atPath: "\(base)/link/claude", withDestinationPath: "../claude/versions/9.9.9")

        let queries = ["\(base)/cfgA", "\(base)/cfgB", "\(base)/alias", "\(base)/home/.claude", "\(base)/account/.claude"]
        let census = DirLivenessCensus(accountHome: "\(base)/account")
        let children = CensusChildren()
        // 동기 안전망일 뿐이다. 기다리지도 단언하지도 않는다. 정리 단계는 아래에서 await 한다.
        defer { children.killAndTryReap() }

        var spawned: [Child] = []
        do {
            func spawn(_ label: String, _ path: String, _ arguments: [String], _ environment: [String]) throws -> pid_t {
                let pid = try CensusChildSpawn.spawn(path, arguments: arguments, environment: environment)
                children.track(pid)
                spawned.append(Child(label: label, pid: pid))
                return pid
            }
            let a = try spawn("A", namedStub, ["sleep", "30"], ["CLAUDE_CONFIG_DIR=\(base)/cfgA/", "HOME=\(base)/home"])
            let b = try spawn("B", namedStub, ["sleep", "30"], ["CLAUDE_CONFIG_DIR=\(base)/alias", "HOME=\(base)/home"])
            let c = try spawn("C", namedStub, ["sleep", "30"], ["HOME=\(base)/home"])
            let d = try spawn("D", namedStub, ["sleep", "30"], [])
            let e = try spawn("E", "\(base)/link/claude", ["sleep", "30"], ["CLAUDE_CONFIG_DIR=\(base)/cfgA"])
            let f = try spawn("F", namedStub, ["title", "sleep", "30"], ["CLAUDE_CONFIG_DIR=\(base)/cfgB"])

            let expected: [(Query, ConfigDirSpelling, pid_t, String)] = [
                (.cfgA, .explicit("\(base)/cfgA/"), a, "A"),
                (.cfgB, .explicit("\(base)/alias"), b, "B"),
                (.home, .defaulted, c, "C"),
                (.account, .defaulted, d, "D"),
                (.cfgA, .explicit("\(base)/cfgA"), e, "E"),
                (.cfgB, .explicit("\(base)/cfgB"), f, "F"),
            ]
            let verdicts = try await poll(census, queries) { verdicts in
                expected.allSatisfy { query, spelling, pid, _ in Self.contains(verdicts[query.rawValue], spelling, pid) }
            }

            for (index, verdict) in verdicts.enumerated() {
                switch verdict {
                case .idle:
                    Issue.record("질의 \(index) 가 유휴로 읽혔다")
                case .live, .undeterminable:
                    break
                }
            }
            for (query, spelling, pid, label) in expected {
                #expect(Self.contains(verdicts[query.rawValue], spelling, pid), "자식 \(label) 가 제 디렉터리·철자에 없다")
            }

            let realB = try #require(Self.realpathOf("\(base)/cfgB"))
            #expect(resolvedPath(of: verdicts[Query.alias.rawValue]) == realB, "alias 가 cfgB 의 실경로로 풀리지 않았다")
            #expect(resolvedPath(of: verdicts[Query.cfgB.rawValue]) == realB, "cfgB 가 실경로로 풀리지 않았다")

            #expect(!Self.pids(verdicts[Query.account.rawValue]).contains(c), "C 가 계정 홈에 귀속됐다")
            #expect(!Self.pids(verdicts[Query.home.rawValue]).contains(d), "D 가 대상 HOME 에 귀속됐다")

            let childPids = Set(spawned.map(\.pid))
            for verdict in verdicts {
                #expect(Self.causePids(verdict).isDisjoint(with: childPids), "자식이 판정불가 원인에 올랐다")
            }
        } catch {
            await cleanUp(children, spawned, census, queries)
            throw error
        }
        await cleanUp(children, spawned, census, queries)
    }

    // MARK: - 정리

    /// 여섯을 SIGKILL, 좀비가 될 때까지 폴링, 센서스에서 없음, 제한된 거두기, 다시 센서스에서 없음.
    /// 시험 본문에서 await 하므로 단언이 그 시험에 귀속된다.
    private func cleanUp(_ children: CensusChildren, _ spawned: [Child],
                         _ census: DirLivenessCensus, _ queries: [String]) async {
        children.killAll()
        let table = DarwinProcessTable()
        let clock = ContinuousClock()
        let deadline = clock.now + Self.pollLimit
        var pending = spawned
        while !pending.isEmpty, clock.now < deadline {
            pending.removeAll { child in
                switch table.kernelEntry(child.pid) {
                case .zombie, .absent:
                    return true
                case .alive, .failed:
                    return false
                }
            }
            if !pending.isEmpty { try? await Task.sleep(for: Self.pollInterval) }
        }
        #expect(pending.isEmpty, "SIGKILL 뒤에도 끝나지 않은 자식: \(pending.map(\.label))")

        let childPids = Set(spawned.map(\.pid))
        for verdict in census.liveness(of: queries) {
            #expect(Self.pids(verdict).isDisjoint(with: childPids), "좀비가 된 자식이 세어졌다")
            #expect(Self.causePids(verdict).isDisjoint(with: childPids), "좀비가 된 자식이 원인에 올랐다")
        }

        let unreaped = (try? await CensusChildSpawn.onDedicatedThread {
            children.reapAllBlocking(timeout: Self.reapTimeout)
        }) ?? children.unreaped
        #expect(unreaped.isEmpty, "거두지 못한 자식: \(unreaped)")

        for verdict in census.liveness(of: queries) {
            #expect(Self.pids(verdict).isDisjoint(with: childPids), "거둔 자식이 세어졌다")
            #expect(Self.causePids(verdict).isDisjoint(with: childPids), "거둔 자식이 원인에 올랐다")
        }
    }

    // MARK: - 도우미

    /// 조건이 설 때까지 50 ms 간격으로 5 초까지 센서스한다. 풀 위에서 막지 않도록 `Task.sleep`.
    private func poll(_ census: DirLivenessCensus, _ queries: [String],
                      until satisfied: ([DirLiveness]) -> Bool) async throws -> [DirLiveness] {
        let clock = ContinuousClock()
        let deadline = clock.now + Self.pollLimit
        var verdicts = census.liveness(of: queries)
        while !satisfied(verdicts), clock.now < deadline {
            try await Task.sleep(for: Self.pollInterval)
            verdicts = census.liveness(of: queries)
        }
        return verdicts
    }

    private static func usage(_ verdict: DirLiveness) -> DirUsage {
        switch verdict {
        case .idle:
            return .empty
        case .live(_, let counted), .undeterminable(_, let counted, _):
            return counted
        }
    }

    private static func contains(_ verdict: DirLiveness, _ spelling: ConfigDirSpelling, _ pid: pid_t) -> Bool {
        usage(verdict).bySpelling[spelling]?.contains(pid) ?? false
    }

    private static func pids(_ verdict: DirLiveness) -> Set<pid_t> {
        Set(usage(verdict).bySpelling.values.joined())
    }

    private static func causePids(_ verdict: DirLiveness) -> Set<pid_t> {
        Set(causes(of: verdict).compactMap { reason in
            if case .process(let process) = reason { return process.pid }
            return nil
        })
    }

    /// 시험이 직접 Darwin `realpath(3)` 로 푼 실경로.
    private static func realpathOf(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
