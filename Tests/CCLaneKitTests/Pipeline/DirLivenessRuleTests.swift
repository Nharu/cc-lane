import Testing
import Darwin
@testable import CCLaneKit

/// 경합 표의 행마다 한 시험, 그리고 정체·질의·센서스 전체·판독 예산·스냅숏 재시도.
@Suite struct DirLivenessRuleTests {
    private static let accountHome = "/Users/me"
    private static let cfg = "/Users/me/cfg"

    private func census(_ table: FixtureProcessTable, resolver: FixtureResolver = FixtureResolver(),
                        accountHome: String = accountHome) -> DirLivenessCensus {
        DirLivenessCensus(accountHome: accountHome, invokingUID: FixtureUID.me, source: table, resolver: resolver)
    }

    private func verdict(_ table: FixtureProcessTable, resolver: FixtureResolver = FixtureResolver(),
                         accountHome: String = accountHome, query: String = cfg) -> DirLiveness {
        census(table, resolver: resolver, accountHome: accountHome).liveness(of: [query])[0]
    }

    private func claudeIn(_ dir: String, pid: pid_t = 10) -> FixtureProcess {
        .nativeClaude(pid: pid, environment: ["CLAUDE_CONFIG_DIR=\(dir)"])
    }

    private func pids(of verdict: DirLiveness) -> Set<pid_t> {
        Set(counted(of: verdict).bySpelling.values.joined())
    }

    // MARK: - 표를 읽지 못함

    @Test func tableUnreadableMakesEveryQueryUndeterminable() {
        let table = FixtureProcessTable(snapshotFailure: EPERM)
        let verdicts = census(table).liveness(of: ["/Users/me/a", "/Users/me/b"])
        #expect(verdicts.count == 2)
        for verdict in verdicts {
            #expect(!verdict.isProvenIdle, "표를 못 읽었는데 유휴로 읽혔다")
            #expect(causes(of: verdict) == [.processTableUnreadable(errno: EPERM)])
            #expect(counted(of: verdict) == .empty)
        }
        #expect(table.perPidReadCount == 0, "스냅숏 실패 뒤 pid 별 판독이 있었다")
    }

    @Test func tableUnreadableStillResolvesQueries() {
        let resolver = FixtureResolver(["/Users/me/alias": .resolved(Self.cfg)])
        let result = verdict(FixtureProcessTable(snapshotFailure: EPERM), resolver: resolver, query: "/Users/me/alias")
        #expect(resolvedPath(of: result) == Self.cfg, "표 실패에서도 질의는 정규화된다")
        #expect(resolver.calls == ["/Users/me/alias"])
    }

    // MARK: - 사전 거르기와 스냅숏 좀비

    @Test func nonCandidateCommGetsNoReads() {
        let table = FixtureProcessTable([.bystander(pid: 10), .bystander(pid: 11, imageName: "launchd", isZombie: true)])
        #expect(verdict(table).isProvenIdle)
        #expect(table.perPidReadCount == 0)
    }

    @Test func candidateZombieIsNotLive() {
        var zombie = claudeIn(Self.cfg)
        zombie.isZombie = true
        let table = FixtureProcessTable([zombie])
        #expect(verdict(table).isProvenIdle, "스냅숏 좀비는 살아 있지 않다")
        #expect(table.perPidReadCount == 0)
    }

    @Test func candidateWithOtherImageIsSkipped() {
        let other = FixtureProcess(
            pid: 10, imageName: "3to2", imagePath: .path("/opt/tools/3to2"),
            argumentArea: .bytes(CensusArgumentBytes(execPath: "/opt/tools/3to2", argv: ["claude"],
                                                     environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"]).area))
        let table = FixtureProcessTable([other])
        #expect(verdict(table).isProvenIdle)
        #expect(table.count(.argumentArea, 10) == 0, "claude 아닌 이미지의 인자 영역을 읽었다")
        #expect(table.count(.kernelEntry, 10) == 0)
    }

    // MARK: - 이미지 판독과 exec_path 대체

    @Test func absoluteExecPathFallbackIdentifiesImage() {
        var process = claudeIn(Self.cfg)
        process.imagePath = .failed(errno: EPERM)
        let result = verdict(FixtureProcessTable([process]))
        #expect(counted(of: result).bySpelling == [.explicit(Self.cfg): [10]])
        #expect(causes(of: result).isEmpty)
    }

    /// 상대이거나 빈 `exec_path` 는 풀지 않는다.
    @Test func relativeExecPathFallbackIsIdentityUnreadable() {
        for execPath in ["bin/claude", ""] {
            let process = FixtureProcess(
                pid: 10, imageName: "claude", imagePath: .failed(errno: EPERM),
                argumentArea: .bytes(CensusArgumentBytes(execPath: execPath, environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"]).area))
            let resolver = FixtureResolver()
            let result = verdict(FixtureProcessTable([process]), resolver: resolver)
            #expect(processCauses(of: result) == [.identityUnreadable(errno: EPERM)], "exec_path \"\(execPath)\"")
            #expect(resolver.calls == [Self.cfg], "exec_path 를 해석하려 했다: \(resolver.calls)")
        }
    }

    /// 절대 `exec_path` 라도 풀리지 않으면 정체를 정할 수 없다.
    @Test func unresolvableExecPathFallbackIsIdentityUnreadable() {
        for answer in [PathResolution.nonexistent, .failed(errno: EACCES)] {
            let execPath = "/opt/gone/claude"
            let process = FixtureProcess(
                pid: 10, imageName: "claude", imagePath: .failed(errno: EPERM),
                argumentArea: .bytes(CensusArgumentBytes(execPath: execPath, environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"]).area))
            let resolver = FixtureResolver([execPath: answer])
            let result = verdict(FixtureProcessTable([process]), resolver: resolver)
            #expect(processCauses(of: result) == [.identityUnreadable(errno: EPERM)], "해석 답 \(answer)")
            #expect(resolver.calls.contains(execPath))
        }
    }

    @Test func unreadableIdentityThenExitedIsExitedDuringRead() {
        let changed = ProcessStartTime(seconds: 1_700_000_999, microseconds: 1)
        for recheck in [KernelEntryRead.absent, .zombie, .alive(imageName: "2.1.283", start: changed),
                        .alive(imageName: "zsh", start: ProcessStartTime(seconds: 1_700_000_000, microseconds: 250))] {
            var process = claudeIn(Self.cfg)
            process.imagePath = .failed(errno: ESRCH)
            process.argumentArea = .failed(errno: EINVAL)
            process.recheck = recheck
            #expect(processCauses(of: verdict(FixtureProcessTable([process]))) == [.exitedDuringRead], "재확인 \(recheck)")
        }
    }

    @Test func unreadableIdentityStillAliveIsIdentityUnreadable() {
        var sameUser = claudeIn(Self.cfg)
        sameUser.imagePath = .failed(errno: EPERM)
        sameUser.argumentArea = .failed(errno: EINVAL)
        let sameTable = FixtureProcessTable([sameUser])
        #expect(processCauses(of: verdict(sameTable)) == [.identityUnreadable(errno: EPERM)],
                "errno 는 이미지 경로 판독의 것이어야 한다")
        #expect(sameTable.count(.kernelEntry, 10) == 1)

        // 다른 uid 는 이미지 경로만 읽고 재확인하지 않는다.
        var otherUser = claudeIn(Self.cfg)
        otherUser.uid = FixtureUID.other
        otherUser.imagePath = .failed(errno: EPERM)
        let otherTable = FixtureProcessTable([otherUser])
        #expect(processCauses(of: verdict(otherTable)) == [.identityUnreadable(errno: EPERM)])
        #expect(otherTable.count(.kernelEntry, 10) == 0, "다른 uid 를 재확인했다")
        #expect(otherTable.count(.argumentArea, 10) == 0)
    }

    // MARK: - 다른 uid

    @Test func otherUidClaudeImageIsEnvironmentDenied() {
        var native = claudeIn(Self.cfg, pid: 10)
        native.uid = FixtureUID.other
        let named = FixtureProcess(pid: 11, imageName: "claude", uid: FixtureUID.other,
                                   imagePath: .path("/usr/local/bin/claude"), argumentArea: .failed(errno: EINVAL))
        for process in [native, named] {
            let table = FixtureProcessTable([process])
            #expect(processCauses(of: verdict(table)) == [.environmentDenied(uid: FixtureUID.other)])
            #expect(table.count(.kernelEntry, process.pid) == 0)
        }
    }

    /// 다른 uid 는 스냅숏의 uid 로 정한다. 인자 영역이 읽힐 것처럼 대본을 줘도 읽지 않고, 같은 uid
    /// 의 `EINVAL` 은 권한 거부로 읽지 않는다.
    @Test func otherUidUsesSnapshotUidNotErrno() {
        var other = claudeIn(Self.cfg)
        other.uid = FixtureUID.other
        let otherTable = FixtureProcessTable([other])
        #expect(processCauses(of: verdict(otherTable)) == [.environmentDenied(uid: FixtureUID.other)])
        #expect(otherTable.count(.argumentArea, 10) == 0)

        var same = claudeIn(Self.cfg)
        same.argumentArea = .failed(errno: EINVAL)
        #expect(processCauses(of: verdict(FixtureProcessTable([same]))) == [.argumentAreaUnreadable(errno: EINVAL)])
    }

    @Test func otherUidNodeImageIsArgumentsDenied() {
        let node = FixtureProcess.node(pid: 10, uid: FixtureUID.other, argv: ["claude"], environment: [])
        let table = FixtureProcessTable([node])
        #expect(processCauses(of: verdict(table)) == [.argumentsDenied(uid: FixtureUID.other)])
        #expect(table.count(.argumentArea, 10) == 0)
    }

    // MARK: - 인자 영역 판독과 파싱

    @Test func argumentAreaFailureThenExitedIsExitedDuringRead() {
        var process = claudeIn(Self.cfg)
        process.argumentArea = .failed(errno: EINVAL)
        process.recheck = .absent
        #expect(processCauses(of: verdict(FixtureProcessTable([process]))) == [.exitedDuringRead])
    }

    @Test func argumentAreaFailureStillAliveIsArgumentAreaUnreadable() {
        var process = claudeIn(Self.cfg)
        process.argumentArea = .failed(errno: EINVAL)
        #expect(processCauses(of: verdict(FixtureProcessTable([process]))) == [.argumentAreaUnreadable(errno: EINVAL)])
    }

    @Test func hiddenEnvironmentIsEnvironmentHidden() {
        var process = claudeIn(Self.cfg)
        process.argumentArea = .bytes(CensusArgumentBytes(execPath: FixtureProcess.nativeImage, argv: ["claude"],
                                                          nulRunLength: 30, environment: [], apple: []).area)
        #expect(processCauses(of: verdict(FixtureProcessTable([process]))) == [.environmentHidden])
    }

    @Test func malformedArgumentAreaIsArgumentAreaMalformed() {
        let layouts = [
            CensusArgumentBytes(argc: -1, execPath: FixtureProcess.nativeImage),
            CensusArgumentBytes(argc: 4, execPath: FixtureProcess.nativeImage, argv: ["claude"], environment: [], apple: []),
            CensusArgumentBytes(execPath: FixtureProcess.nativeImage, environment: ["HOME=/Users/me"],
                                unterminatedTail: Array("th_port=".utf8)),
        ]
        for layout in layouts {
            var process = claudeIn(Self.cfg)
            process.argumentArea = .bytes(layout.area)
            #expect(processCauses(of: verdict(FixtureProcessTable([process]))) == [.argumentAreaMalformed])
        }
    }

    // MARK: - 재확인

    @Test func execBetweenReadsIsExitedDuringRead() {
        let original = claudeIn(Self.cfg)
        for recheck in [KernelEntryRead.alive(imageName: original.imageName,
                                              start: ProcessStartTime(seconds: 1_700_000_000, microseconds: 251)),
                        .alive(imageName: "node", start: original.start)] {
            var process = original
            process.recheck = recheck
            let result = verdict(FixtureProcessTable([process]))
            #expect(processCauses(of: result) == [.exitedDuringRead], "재확인 \(recheck)")
            #expect(counted(of: result) == .empty, "바뀐 프로세스의 환경을 셌다")
        }
    }

    @Test func zombieAtRecheckIsExitedDuringRead() {
        var process = claudeIn(Self.cfg)
        process.recheck = .zombie
        #expect(processCauses(of: verdict(FixtureProcessTable([process]))) == [.exitedDuringRead])
    }

    @Test func absentAtRecheckIsExitedDuringRead() {
        var process = claudeIn(Self.cfg)
        process.recheck = .absent
        #expect(processCauses(of: verdict(FixtureProcessTable([process]))) == [.exitedDuringRead])
    }

    @Test func failedRecheckIsKernelEntryUnreadable() {
        var process = claudeIn(Self.cfg)
        process.recheck = .failed(errno: EPERM)
        #expect(processCauses(of: verdict(FixtureProcessTable([process]))) == [.kernelEntryUnreadable(errno: EPERM)])
    }

    // MARK: - node 판별과 추출 값

    @Test func nodeWithoutCliJsOrTitleIsSkipped() {
        let node = FixtureProcess.node(pid: 10, argv: ["node", "server.js", "/srv/app/main.js"],
                                       environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"])
        let table = FixtureProcessTable([node])
        #expect(verdict(table).isProvenIdle)
        #expect(table.count(.kernelEntry, 10) == 0)
    }

    @Test func relativeConfigDirIsUndeterminable() {
        for value in ["", "cfg", "./cfg", "~/cfg", "~"] {
            let process = FixtureProcess.nativeClaude(pid: 10, environment: ["CLAUDE_CONFIG_DIR=\(value)"])
            #expect(processCauses(of: verdict(FixtureProcessTable([process]))) == [.relativeConfigDir], "값 \"\(value)\"")
        }
    }

    @Test func conflictingDuplicateIsUndeterminable() {
        let environments = [
            ["CLAUDE_CONFIG_DIR=/Users/me/a", "CLAUDE_CONFIG_DIR=/Users/me/b"],
            ["HOME=/Users/a", "HOME=/Users/b"],
        ]
        for environment in environments {
            let process = FixtureProcess.nativeClaude(pid: 10, environment: environment)
            #expect(processCauses(of: verdict(FixtureProcessTable([process]))) == [.conflictingDuplicate])
        }
    }

    @Test func undecodableValueIsUndeterminable() {
        for key in ["CLAUDE_CONFIG_DIR=", "HOME="] {
            var process = claudeIn(Self.cfg)
            process.argumentArea = .bytes(CensusArgumentBytes(
                execPath: FixtureProcess.nativeImage, rawEnvironment: [Array((key + "/Users/me").utf8) + [0xC3]]).area)
            #expect(processCauses(of: verdict(FixtureProcessTable([process]))) == [.undecodableValue], "키 \(key)")
        }
    }

    // MARK: - 설정 디렉터리 귀속과 묶기

    @Test func absoluteConfigDirGroupsByRealpathWithRawSpelling() {
        let alias = "/Users/me/alias/"
        let resolver = FixtureResolver([alias: .resolved(Self.cfg)])
        let table = FixtureProcessTable([claudeIn(Self.cfg, pid: 10), claudeIn(alias, pid: 11)])
        let result = verdict(table, resolver: resolver)
        #expect(result == .live(resolvedPath: Self.cfg,
                                counted: DirUsage(bySpelling: [.explicit(Self.cfg): [10], .explicit(alias): [11]])))
    }

    @Test func nonexistentConfigDirGroupsByLexicalPath() {
        let raw = "/Users/me//gone/./x/"
        let resolver = FixtureResolver(fallback: .nonexistent)
        let table = FixtureProcessTable([claudeIn(raw)])
        let result = verdict(table, resolver: resolver, query: "/Users/me/gone/x")
        #expect(causes(of: result) == [.queryNonexistent], "없는 디렉터리의 프로세스는 판정불가가 아니다")
        #expect(counted(of: result).bySpelling == [.explicit(raw): [10]])
    }

    @Test func otherRealpathErrnoIsResolutionFailed() {
        let locked = "/Users/me/locked"
        let resolver = FixtureResolver([locked: .failed(errno: EACCES)])
        let result = verdict(FixtureProcessTable([claudeIn(locked)]), resolver: resolver)
        #expect(processCauses(of: result) == [.resolutionFailed(errno: EACCES)])
    }

    @Test func defaultedUsesTargetHomeOnly() {
        let process = FixtureProcess.nativeClaude(pid: 10, environment: ["HOME=/Users/target"])
        let verdicts = census(FixtureProcessTable([process])).liveness(of: ["/Users/target/.claude", "/Users/me/.claude"])
        #expect(counted(of: verdicts[0]).bySpelling == [.defaulted: [10]])
        #expect(verdicts[1].isProvenIdle, "계정 홈에 귀속됐다")
    }

    @Test func emptyHomeUsesAccountHome() {
        for environment in [["HOME="], []] {
            let process = FixtureProcess.nativeClaude(pid: 10, environment: environment + ["PATH=/bin"])
            let result = verdict(FixtureProcessTable([process]), query: "/Users/me/.claude")
            #expect(counted(of: result).bySpelling == [.defaulted: [10]], "환경 \(environment)")
        }
    }

    @Test func relativeHomeIsUndeterminable() {
        let process = FixtureProcess.nativeClaude(pid: 10, environment: ["HOME=rel/home"])
        #expect(processCauses(of: verdict(FixtureProcessTable([process]))) == [.relativeConfigDir])
    }

    @Test func relativeAccountHomeIsUndeterminable() {
        let process = FixtureProcess.nativeClaude(pid: 10, environment: ["PATH=/bin"])
        let result = verdict(FixtureProcessTable([process]), accountHome: "me")
        #expect(processCauses(of: result) == [.relativeConfigDir])
    }

    @Test func processAbsentFromSnapshotIsNotSeen() {
        let table = FixtureProcessTable([.bystander(pid: 10)], unlisted: [claudeIn(Self.cfg, pid: 20)])
        #expect(verdict(table).isProvenIdle, "스냅숏 뒤의 프로세스는 이 호출에서 보이지 않는다")
        #expect(table.perPidReadCount(20) == 0)
    }

    // MARK: - 정체

    @Test func versionedImagePathIsClaude() {
        #expect(ClaudeIdentity.imageClass("/Users/me/.local/share/claude/versions/2.1.283") == .nativeVersioned)
        #expect(ClaudeIdentity.imageClass("/x/claude/versions/beta") == .other)
        #expect(ClaudeIdentity.isCandidate(imageName: "2.1.283"))
        #expect(pids(of: verdict(FixtureProcessTable([claudeIn(Self.cfg)]))) == [10])
    }

    @Test func claudeBasenameIsClaude() {
        #expect(ClaudeIdentity.imageClass("/usr/local/bin/claude") == .namedClaude)
        let named = FixtureProcess(
            pid: 10, imageName: "claude", imagePath: .path("/usr/local/bin/claude"),
            argumentArea: .bytes(CensusArgumentBytes(execPath: "/usr/local/bin/claude",
                                                     environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"]).area))
        #expect(pids(of: verdict(FixtureProcessTable([named]))) == [10])
    }

    @Test func imageBasenameMatchIsCaseSensitive() {
        #expect(!ClaudeIdentity.isCandidate(imageName: "Claude"))
        #expect(ClaudeIdentity.imageClass("/Applications/Claude.app/Contents/MacOS/Claude") == .other)
        #expect(ClaudeIdentity.imageClass("/usr/local/bin/CLAUDE") == .other)
        #expect(ClaudeIdentity.imageClass("/x/Claude/versions/2.1.0") == .other)
    }

    @Test func nodeWithCliJsArgumentIsClaude() {
        for script in ["/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js",
                       "lib/node_modules/@anthropic-ai/claude-code/cli.js"] {
            let node = FixtureProcess.node(pid: 10, argv: ["node", script], environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"])
            #expect(pids(of: verdict(FixtureProcessTable([node]))) == [10], "스크립트 \(script)")
        }
    }

    @Test func nodeWithSymlinkedAbsoluteCliJsIsClaude() {
        let link = "/opt/homebrew/bin/claude"
        let resolver = FixtureResolver([link: .resolved("/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js")])
        let node = FixtureProcess.node(pid: 10, argv: ["node", link], environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"])
        #expect(pids(of: verdict(FixtureProcessTable([node]), resolver: resolver)) == [10])
    }

    @Test func nodeRelativeArgumentIsNotRealpathed() {
        let resolver = FixtureResolver(["bin/claude": .resolved("/x/@anthropic-ai/claude-code/cli.js")])
        let node = FixtureProcess.node(pid: 10, argv: ["node", "bin/claude"], environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"])
        #expect(verdict(FixtureProcessTable([node]), resolver: resolver).isProvenIdle)
        #expect(!resolver.calls.contains("bin/claude"), "상대 argv 요소를 해석하려 했다")
    }

    @Test func titledNodeIsClaude() {
        let node = FixtureProcess.node(pid: 10, argv: ["claude", "", ""], environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"])
        #expect(pids(of: verdict(FixtureProcessTable([node]))) == [10])
    }

    @Test func claudeDaemonTitleIsClaude() {
        let daemon = FixtureProcess.node(pid: 10, argv: ["claude daemon"], environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"])
        #expect(pids(of: verdict(FixtureProcessTable([daemon]))) == [10])
        let lookalike = FixtureProcess.node(pid: 11, argv: ["claudex"], environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"])
        #expect(verdict(FixtureProcessTable([lookalike])).isProvenIdle, "claude 로 시작할 뿐인 제목을 셌다")
    }

    @Test func multiCallChildOfVersionedImageIsCounted() {
        let child = FixtureProcess.nativeClaude(pid: 10, argv: ["ugrep", "-r", "x"], environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"])
        #expect(pids(of: verdict(FixtureProcessTable([child]))) == [10])
    }

    @Test func argv0IsIgnoredForNonNodeImages() {
        let shell = FixtureProcess(
            pid: 10, imageName: "zsh", imagePath: .path("/bin/zsh"),
            argumentArea: .bytes(CensusArgumentBytes(execPath: "/bin/zsh", argv: ["claude"],
                                                     environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"]).area))
        let tool = FixtureProcess(
            pid: 11, imageName: "7z", imagePath: .path("/opt/homebrew/bin/7z"),
            argumentArea: .bytes(CensusArgumentBytes(execPath: "/opt/homebrew/bin/7z", argv: ["claude"],
                                                     environment: ["CLAUDE_CONFIG_DIR=\(Self.cfg)"]).area))
        let table = FixtureProcessTable([shell, tool])
        #expect(verdict(table).isProvenIdle, "argv0 이 claude 인 비 node 이미지를 셌다")
        #expect(table.perPidReadCount(10) == 0)
    }

    // MARK: - 질의

    @Test func relativeQueryIsQueryNotAbsolute() {
        let resolver = FixtureResolver()
        let result = verdict(FixtureProcessTable([]), resolver: resolver, query: "cfg")
        #expect(result == .undeterminable(resolvedPath: nil, counted: .empty, causes: [.queryNotAbsolute]))
        #expect(resolver.calls.isEmpty)
    }

    /// 실재하지 않는 질의는 절대 `.idle` 이 아니다.
    @Test func nonexistentQueryIsUndeterminable() {
        let gone = "/Users/me/gone"
        let resolver = FixtureResolver([gone: .nonexistent])
        let empty = verdict(FixtureProcessTable([.bystander(pid: 5)]), resolver: resolver, query: gone)
        #expect(!empty.isProvenIdle)
        #expect(causes(of: empty).first == .queryNonexistent)
        #expect(!causes(of: empty).contains { reason in
            if case .queryUnresolvable = reason { return true }
            return false
        }, ".queryUnresolvable 이 섞였다")
        #expect(counted(of: empty) == .empty)

        let withProcess = verdict(FixtureProcessTable([claudeIn(gone + "/")]), resolver: FixtureResolver(fallback: .nonexistent),
                                  query: gone)
        #expect(counted(of: withProcess).bySpelling == [.explicit(gone + "/"): [10]], "lexical 묶음에서 세지 않았다")
    }

    @Test func unresolvableQueryCarriesErrno() {
        let resolver = FixtureResolver([Self.cfg: .failed(errno: ELOOP)])
        let result = verdict(FixtureProcessTable([]), resolver: resolver)
        #expect(result == .undeterminable(resolvedPath: nil, counted: .empty, causes: [.queryUnresolvable(errno: ELOOP)]))
    }

    @Test func nonexistentQueryOnUnreadableTableListsBothReasons() {
        let resolver = FixtureResolver(fallback: .nonexistent)
        let result = verdict(FixtureProcessTable(snapshotFailure: EPERM), resolver: resolver)
        #expect(causes(of: result) == [.queryNonexistent, .processTableUnreadable(errno: EPERM)])
    }

    @Test func aliasAndTargetQueriesShareOneVerdict() {
        let resolver = FixtureResolver(["/Users/me/alias": .resolved(Self.cfg)])
        let verdicts = census(FixtureProcessTable([claudeIn(Self.cfg)]), resolver: resolver)
            .liveness(of: ["/Users/me/alias", Self.cfg])
        #expect(verdicts[0] == verdicts[1])
        #expect(!verdicts[0].isProvenIdle)
    }

    @Test func lexicalKeyCollapsesSlashesAndDotsButKeepsDotDot() {
        #expect(DirLivenessCensus.lexical("/a//b/./c/") == "/a/b/c")
        #expect(DirLivenessCensus.lexical("/a/../b") == "/a/../b")
        #expect(DirLivenessCensus.lexical("/") == "/")
        #expect(DirLivenessCensus.lexical("//") == "/")
        #expect(DirLivenessCensus.lexical("a/./b/") == "a/b")
    }

    // MARK: - 센서스 전체

    @Test func oneUndeterminedProcessMakesEveryQueryUndeterminable() {
        var broken = claudeIn("/Users/me/elsewhere", pid: 20)
        broken.argumentArea = .failed(errno: EINVAL)
        let verdicts = census(FixtureProcessTable([claudeIn(Self.cfg, pid: 10), broken]))
            .liveness(of: [Self.cfg, "/Users/me/unused"])
        for result in verdicts {
            #expect(!result.isProvenIdle)
            #expect(processCauses(of: result) == [.argumentAreaUnreadable(errno: EINVAL)])
        }
    }

    @Test func undeterminableCountedIsLowerBound() {
        var broken = claudeIn(Self.cfg, pid: 20)
        broken.argumentArea = .failed(errno: EINVAL)
        let result = verdict(FixtureProcessTable([claudeIn(Self.cfg, pid: 10), broken]))
        guard case .undeterminable(let path, let usage, let reasons) = result else {
            Issue.record("판정불가가 아니다")
            return
        }
        #expect(path == Self.cfg)
        #expect(usage.bySpelling == [.explicit(Self.cfg): [10]], "읽은 것만 센 하한이어야 한다")
        #expect(!reasons.isEmpty)
    }

    @Test func causesOrderQueryReasonThenTableThenPidsAscending() {
        var processes: [FixtureProcess] = []
        for pid: pid_t in [30, 10, 20] {
            var process = claudeIn(Self.cfg, pid: pid)
            process.argumentArea = .failed(errno: EINVAL)
            processes.append(process)
        }
        let result = verdict(FixtureProcessTable(processes), resolver: FixtureResolver(fallback: .nonexistent))
        let reasons = causes(of: result)
        #expect(reasons.first == .queryNonexistent)
        let order = reasons.dropFirst().compactMap { reason -> pid_t? in
            if case .process(let process) = reason { return process.pid }
            return nil
        }
        #expect(order == [10, 20, 30])

        let unreadable = verdict(FixtureProcessTable(snapshotFailure: EIO), resolver: FixtureResolver(fallback: .nonexistent))
        #expect(causes(of: unreadable) == [.queryNonexistent, .processTableUnreadable(errno: EIO)])
    }

    // MARK: - 판독 예산

    @Test func nonCandidatesAndSnapshotZombiesGetNoReads() {
        var zombie = claudeIn(Self.cfg, pid: 12)
        zombie.isZombie = true
        let table = FixtureProcessTable([.bystander(pid: 10), .bystander(pid: 11, isZombie: true), zombie])
        _ = census(table).liveness(of: [Self.cfg])
        #expect(table.perPidReadCount == 0)
    }

    @Test func otherUidCandidatesGetImagePathOnly() {
        var other = claudeIn(Self.cfg)
        other.uid = FixtureUID.other
        let table = FixtureProcessTable([other])
        _ = census(table).liveness(of: [Self.cfg])
        #expect(table.count(.imagePath, 10) == 1)
        #expect(table.count(.argumentArea, 10) == 0)
        #expect(table.count(.kernelEntry, 10) == 0)
    }

    @Test func oneSnapshotPerCall() {
        let table = FixtureProcessTable([claudeIn(Self.cfg)])
        let subject = census(table)
        _ = subject.liveness(of: [Self.cfg, "/Users/me/a", "/Users/me/b"])
        #expect(table.snapshotCount == 1)
        #expect(table.count(.argumentArea, 10) == 1, "질의마다 다시 읽었다")
        _ = subject.liveness(of: [Self.cfg])
        #expect(table.snapshotCount == 2)
    }

    @Test func inputOrderIsPreserved() {
        let queries = ["/Users/me/b", Self.cfg, "rel", "/Users/me/a"]
        let verdicts = census(FixtureProcessTable([claudeIn(Self.cfg)])).liveness(of: queries)
        #expect(verdicts.count == queries.count)
        #expect(resolvedPath(of: verdicts[0]) == "/Users/me/b")
        #expect(pids(of: verdicts[1]) == [10])
        #expect(causes(of: verdicts[2]) == [.queryNotAbsolute])
        #expect(resolvedPath(of: verdicts[3]) == "/Users/me/a")
    }

    // MARK: - 스냅숏 재시도

    @Test func snapshotRetriesAfterENOMEMThenSucceeds() {
        var sizes = [800, 1600]
        var capacities: [Int] = []
        let entry = ProcessTableEntry(pid: 1, imageName: "launchd", uid: 0, isZombie: false,
                                      start: ProcessStartTime(seconds: 1, microseconds: 0))
        let result = DarwinProcessTable.snapshotWithRetry(
            querySize: { .bytes(sizes.removeFirst()) },
            queryData: { capacity in
                capacities.append(capacity)
                return capacities.count == 1 ? .failed(errno: ENOMEM) : .entries([entry])
            })
        #expect(result == .entries([entry]))
        #expect(capacities == [900, 1800], "재시도마다 크기를 다시 재고 1/8 여유를 둬야 한다")
        #expect(sizes.isEmpty)
    }

    @Test func snapshotGivesUpAfterThreeENOMEM() {
        var dataCalls = 0
        let exhausted = DarwinProcessTable.snapshotWithRetry(
            querySize: { .bytes(64) },
            queryData: { _ in dataCalls += 1; return .failed(errno: ENOMEM) })
        #expect(exhausted == .failed(errno: ENOMEM))
        #expect(dataCalls == DarwinProcessTable.snapshotAttemptLimit)
        #expect(DarwinProcessTable.snapshotAttemptLimit == 3)

        var otherCalls = 0
        let other = DarwinProcessTable.snapshotWithRetry(
            querySize: { .bytes(64) },
            queryData: { _ in otherCalls += 1; return .failed(errno: EPERM) })
        #expect(other == .failed(errno: EPERM))
        #expect(otherCalls == 1, "ENOMEM 아닌 실패를 재시도했다")

        let sizeFailure = DarwinProcessTable.snapshotWithRetry(
            querySize: { .failed(errno: EFAULT) },
            queryData: { _ in .entries([]) })
        #expect(sizeFailure == .failed(errno: EFAULT))
    }
}
