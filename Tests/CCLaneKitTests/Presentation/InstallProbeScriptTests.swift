import Testing
import Foundation
@testable import CCLaneKit

// `Scripts/mkapp.sh --check-installed` 의 세 종료 코드(0 수렴 / 2 적용 필요 / 4 판정 불가)를 픽스처 위에서 잰다.
// 경우마다 스크립트 사본을 커밋한 임시 git 레포, 스텁 실행 파일을 넣은 `cc-lane.app`, 임시 bin 디렉터리를
// 만들고 임시 `--install-dir`·`--bin-dir`·`--launch-agents-dir` 를 넘긴다 — 기본 경로·`/Applications`·실제
// `~/Library/LaunchAgents`·실제 `launchctl` 에는 닿지 않는다. 발행 에이전트 상태는 스텁 CLI 의
// `publish-agent status` 종료 코드로 흉내 낸다. 스크립트는 시작할 때 `TMPDIR` 아래에 작업 디렉터리를
// 만들므로 자식의 `TMPDIR` 은 그 경우의 픽스처 디렉터리다. 스크립트가 git 과 bash 를 여러 번 fork 하므로
// 직렬로 돌린다.
@Suite(.serialized) struct InstallProbeScriptTests {
    private static let script = packageRootDirectory().appendingPathComponent("Scripts/mkapp.sh")
    private static let undecidablePhrase = "mkapp: 판정 불가 — "

    enum Stamp { case matching, different, missing }
    enum Stub {
        case token(String, exit: Int32)
        /// 끝나지 않는다. pid 를 남기고 `sleep` 으로 자신을 바꾸므로 자식 프로세스가 없다.
        case hang
    }
    enum Link { case absent, correct, elsewhere, regularFile }
    enum Repo { case clean, untrackedInSources, notARepo }
    /// 발행 에이전트 plist 의 `ProgramArguments.0`. `elsewhere` 는 옛 libexec 사본을 고정한 경우다.
    enum AgentPlist { case bundle, elsewhere, absent, unparseable }

    static let elsewherePin = "/Users/nobody/.local/libexec/cc-lane/cc-lane"

    struct Fixture {
        var bundle = true
        var stamp = Stamp.matching
        var stub = Stub.token("enabled", exit: 0)
        var cli = true
        var link = Link.correct
        var repo = Repo.clean
        var agentPlist = AgentPlist.bundle
        /// 스텁 CLI 의 `publish-agent status` 종료 코드.
        var agentStatus: Int32 = 0
    }

    struct Outcome {
        let status: Int32
        let stderr: String
        let elapsed: TimeInterval
        /// 끝나지 않는 스텁이 남긴 pid. 스크립트가 끝난 뒤 살아 있으면 `stubAlive` 다.
        let stubPid: pid_t?
        let stubAlive: Bool
    }

    // MARK: - 픽스처

    private struct Paths {
        let root: URL
        let repo: URL
        let install: URL
        let bin: URL
        let launchAgents: URL
        let scratch: URL
        /// 셸의 `pwd -P` 와 같은 정규형의 설치 디렉터리.
        let installCanonical: String
        var bundle: URL { install.appendingPathComponent("cc-lane.app", isDirectory: true) }
        var stubPidFile: URL { root.appendingPathComponent("stub-pid") }
        var agentPlist: URL { launchAgents.appendingPathComponent("cc-lane.usage-publisher.plist") }
        var bundleCLI: String { installCanonical + "/cc-lane.app/Contents/MacOS/cc-lane" }
    }

    /// 심볼릭 링크를 끝까지 푼 절대 경로. `resolvingSymlinksInPath()` 는 `/private` 를 떼므로 `pwd -P` 와
    /// 다른 철자가 된다.
    private static func physicalPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func childEnvironment(tmp: URL) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["TMPDIR"] = tmp.path
        return environment
    }

    private static func write(_ text: String, to url: URL, executable: Bool = false) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }

    /// 동기 실행. 협력 풀 위에서 부르지 않는다 — 본문은 `OffPool.run` 안에서만 돈다.
    private static func runBlocking(_ executable: String, _ arguments: [String],
                                    environment: [String: String],
                                    directory: URL? = nil) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        if let directory { process.currentDirectoryURL = directory }
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus,
                String(decoding: outData, as: UTF8.self),
                String(decoding: errData, as: UTF8.self))
    }

    private struct FixtureError: Error, CustomStringConvertible {
        let description: String
    }

    private static func git(_ arguments: [String], in repo: URL, environment: [String: String]) throws -> String {
        let result = try runBlocking("/usr/bin/git", arguments, environment: environment, directory: repo)
        guard result.status == 0 else {
            throw FixtureError(description: "git \(arguments.joined(separator: " ")) rc=\(result.status): \(result.stderr)")
        }
        return result.stdout
    }

    /// 레포·설치본·링크를 만든다. 블로킹 — `OffPool.run` 안에서 부른다.
    private static func prepare(_ fixture: Fixture, at paths: Paths) throws {
        let environment = childEnvironment(tmp: paths.scratch)
        let fm = FileManager.default
        try fm.createDirectory(at: paths.scratch, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.install, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.bin, withIntermediateDirectories: true)

        try fm.createDirectory(at: paths.repo.appendingPathComponent("Scripts"), withIntermediateDirectories: true)
        try fm.copyItem(at: script, to: paths.repo.appendingPathComponent("Scripts/mkapp.sh"))
        try write("// swift-tools-version: 6.0\n", to: paths.repo.appendingPathComponent("Package.swift"))
        try write("x\n", to: paths.repo.appendingPathComponent("Sources/x"))
        try write("x\n", to: paths.repo.appendingPathComponent("Plugins/x"))

        var expected = "unused"
        if fixture.repo != .notARepo {
            _ = try git(["-c", "init.defaultBranch=main", "init", "-q"], in: paths.repo, environment: environment)
            _ = try git(["add", "-A"], in: paths.repo, environment: environment)
            _ = try git(["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                         "-c", "user.name=t", "-c", "user.email=t@t",
                         "commit", "-q", "--no-verify", "-m", "fixture"],
                        in: paths.repo, environment: environment)
            expected = try git(["rev-parse", "HEAD:Package.swift", "HEAD:Sources", "HEAD:Plugins", "HEAD:Scripts/mkapp.sh"],
                               in: paths.repo, environment: environment)
                .split(separator: "\n").joined(separator: ",")
        }
        if fixture.repo == .untrackedInSources {
            try write("y\n", to: paths.repo.appendingPathComponent("Sources/untracked"))
        }

        if fixture.bundle {
            let contents = paths.bundle.appendingPathComponent("Contents", isDirectory: true)
            var info: [String: Any] = ["CFBundleIdentifier": "cc-lane.app", "CFBundleExecutable": "CCLaneApp"]
            switch fixture.stamp {
            case .matching: info["CCLaneBuildInputs"] = expected
            case .different: info["CCLaneBuildInputs"] = "0000000000000000000000000000000000000000,1111111111111111111111111111111111111111"
            case .missing: break
            }
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))

            let stub: String
            switch fixture.stub {
            case .token(let token, let code):
                stub = "#!/bin/bash\nprintf '%s\\n' '\(token)'\nexit \(code)\n"
            case .hang:
                stub = "#!/bin/bash\necho $$ > '\(paths.stubPidFile.path)'\nexec /bin/sleep 120\n"
            }
            try write(stub, to: contents.appendingPathComponent("MacOS/CCLaneApp"), executable: true)
            if fixture.cli {
                let cli = """
                    #!/bin/bash
                    if [ "$1 $2" = "publish-agent status" ]; then
                        echo 'stub publish-agent status \(fixture.agentStatus)' >&2
                        exit \(fixture.agentStatus)
                    fi
                    exit 0

                    """
                try write(cli, to: contents.appendingPathComponent("MacOS/cc-lane"), executable: true)
            }
        }

        try fm.createDirectory(at: paths.launchAgents, withIntermediateDirectories: true)
        let agentArguments: [String]?
        switch fixture.agentPlist {
        case .bundle: agentArguments = [paths.bundleCLI, "publish-agent", "run"]
        case .elsewhere: agentArguments = [elsewherePin, "publish-agent", "run"]
        case .absent, .unparseable: agentArguments = nil
        }
        if let agentArguments {
            let agent: [String: Any] = ["Label": "cc-lane.usage-publisher", "ProgramArguments": agentArguments]
            let data = try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0)
            try data.write(to: paths.agentPlist)
        } else if fixture.agentPlist == .unparseable {
            try write("not a plist\n", to: paths.agentPlist)
        }

        let link = paths.bin.appendingPathComponent("cc-lane")
        switch fixture.link {
        case .absent:
            break
        case .correct:
            try fm.createSymbolicLink(atPath: link.path,
                                      withDestinationPath: paths.installCanonical + "/cc-lane.app/Contents/MacOS/cc-lane")
        case .elsewhere:
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/usr/bin/true")
        case .regularFile:
            try write("not a link\n", to: link)
        }
    }

    private static func makePaths() throws -> Paths {
        let root = try presentationTemporaryDirectory()
        let install = root.appendingPathComponent("install", isDirectory: true)
        try FileManager.default.createDirectory(at: install, withIntermediateDirectories: true)
        return Paths(root: root,
                     repo: root.appendingPathComponent("repo", isDirectory: true),
                     install: install,
                     bin: root.appendingPathComponent("bin", isDirectory: true),
                     launchAgents: root.appendingPathComponent("LaunchAgents", isDirectory: true),
                     scratch: root.appendingPathComponent("tmp", isDirectory: true),
                     installCanonical: physicalPath(install))
    }

    // MARK: - 실행

    private func probe(_ fixture: Fixture, extraArguments: [String] = []) async throws -> Outcome {
        let paths = try Self.makePaths()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        return try await OffPool.run("cc-lane.test.install-probe") {
            try Self.prepare(fixture, at: paths)
            let arguments = [paths.repo.appendingPathComponent("Scripts/mkapp.sh").path, "--check-installed"]
                + extraArguments + ["--install-dir", paths.install.path, "--bin-dir", paths.bin.path,
                                    "--launch-agents-dir", paths.launchAgents.path]
            let start = Date()
            let result = try Self.runBlocking("/bin/bash", arguments,
                                              environment: Self.childEnvironment(tmp: paths.scratch))
            let elapsed = Date().timeIntervalSince(start)
            var stubPid: pid_t?
            if let text = try? String(contentsOf: paths.stubPidFile, encoding: .utf8) {
                stubPid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let alive = stubPid.map { kill($0, 0) == 0 } ?? false
            if let stubPid, alive { kill(stubPid, SIGKILL) }
            return Outcome(status: result.status, stderr: result.stderr, elapsed: elapsed,
                           stubPid: stubPid, stubAlive: alive)
        }
    }

    /// 프로브가 아닌 인자 조합. 레포 사본 위에서 스크립트만 부른다.
    private func runScript(_ arguments: (Paths) -> [String]) async throws -> Outcome {
        let paths = try Self.makePaths()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let scriptArguments = [paths.repo.appendingPathComponent("Scripts/mkapp.sh").path] + arguments(paths)
        return try await OffPool.run("cc-lane.test.install-probe") {
            try Self.prepare(Fixture(), at: paths)
            let start = Date()
            let result = try Self.runBlocking(
                "/bin/bash", scriptArguments,
                environment: Self.childEnvironment(tmp: paths.scratch))
            return Outcome(status: result.status, stderr: result.stderr,
                           elapsed: Date().timeIntervalSince(start), stubPid: nil, stubAlive: false)
        }
    }

    private func expectUndecidable(_ outcome: Outcome) {
        #expect(outcome.status == 4, "\(outcome.stderr)")
        #expect(outcome.stderr.contains(Self.undecidablePhrase), "\(outcome.stderr)")
    }

    // MARK: - 적용 필요(2)

    @Test func emptyInstallDirectoryNeedsApply() async throws {
        let outcome = try await probe(Fixture(bundle: false, link: .absent))
        #expect(outcome.status == 2, "\(outcome.stderr)")
    }

    @Test func differentStampNeedsApply() async throws {
        let outcome = try await probe(Fixture(stamp: .different))
        #expect(outcome.status == 2, "\(outcome.stderr)")
    }

    @Test func missingStampNeedsApply() async throws {
        let outcome = try await probe(Fixture(stamp: .missing))
        #expect(outcome.status == 2, "\(outcome.stderr)")
    }

    /// 스탬프 없는 번들의 실행 파일은 부르지 않는다 — 끝나지 않는 스텁이어도 곧바로 끝난다.
    @Test func missingStampDoesNotCallStatusQuery() async throws {
        let outcome = try await probe(Fixture(stamp: .missing, stub: .hang))
        #expect(outcome.status == 2, "\(outcome.stderr)")
        #expect(outcome.elapsed < 5, "elapsed \(outcome.elapsed)")
        #expect(outcome.stubPid == nil)
    }

    @Test func notRegisteredNeedsApply() async throws {
        let outcome = try await probe(Fixture(stub: .token("notRegistered", exit: 0)))
        #expect(outcome.status == 2, "\(outcome.stderr)")
    }

    @Test func notFoundNeedsApply() async throws {
        let outcome = try await probe(Fixture(stub: .token("notFound", exit: 0)))
        #expect(outcome.status == 2, "\(outcome.stderr)")
    }

    @Test func missingLinkNeedsApply() async throws {
        let outcome = try await probe(Fixture(link: .absent))
        #expect(outcome.status == 2, "\(outcome.stderr)")
    }

    @Test func linkPointingElsewhereNeedsApply() async throws {
        let outcome = try await probe(Fixture(link: .elsewhere))
        #expect(outcome.status == 2, "\(outcome.stderr)")
    }

    @Test func incompleteBundleNeedsApply() async throws {
        let outcome = try await probe(Fixture(cli: false))
        #expect(outcome.status == 2, "\(outcome.stderr)")
    }

    /// 발행 에이전트가 옛 libexec 사본을 고정하면 적용 필요이고, 고정 경로와 상태 조회 종료 코드를 보고한다.
    @Test func agentPinnedElsewhereNeedsApply() async throws {
        let outcome = try await probe(Fixture(agentPlist: .elsewhere))
        #expect(outcome.status == 2, "\(outcome.stderr)")
        #expect(outcome.stderr.contains(Self.elsewherePin), "\(outcome.stderr)")
        #expect(outcome.stderr.contains("publish-agent status 종료 0"), "\(outcome.stderr)")
    }

    @Test func missingAgentPlistNeedsApply() async throws {
        let outcome = try await probe(Fixture(agentPlist: .absent))
        #expect(outcome.status == 2, "\(outcome.stderr)")
        #expect(outcome.stderr.contains("plist 없음"), "\(outcome.stderr)")
    }

    @Test func unparseableAgentPlistNeedsApply() async throws {
        let outcome = try await probe(Fixture(agentPlist: .unparseable))
        #expect(outcome.status == 2, "\(outcome.stderr)")
        #expect(outcome.stderr.contains("plist 해석 불가"), "\(outcome.stderr)")
    }

    /// 등록기가 옛 잡을 내린 뒤 죽은 경우: plist 는 번들 CLI 를 고정하지만 status 가 1 이다.
    @Test func agentDownAfterRegistrarDiedNeedsApply() async throws {
        let outcome = try await probe(Fixture(agentStatus: 1))
        #expect(outcome.status == 2, "\(outcome.stderr)")
        #expect(outcome.stderr.contains("publish-agent status 종료 1"), "\(outcome.stderr)")
    }

    @Test func agentPinnedElsewhereAndDownReportsStatus() async throws {
        let outcome = try await probe(Fixture(agentPlist: .elsewhere, agentStatus: 1))
        #expect(outcome.status == 2, "\(outcome.stderr)")
        #expect(outcome.stderr.contains("publish-agent status 종료 1"), "\(outcome.stderr)")
    }

    // MARK: - 수렴(0)

    @Test func convergedInstallationIsZero() async throws {
        let outcome = try await probe(Fixture())
        #expect(outcome.status == 0, "\(outcome.stderr)")
    }

    /// 고정 경로가 번들 CLI 이면 드리프트(3)는 적용 필요로 보지 않는다.
    @Test func driftedAgentStatusStillConverges() async throws {
        let outcome = try await probe(Fixture(agentStatus: 3))
        #expect(outcome.status == 0, "\(outcome.stderr)")
    }

    // MARK: - 판정 불가(4)

    @Test func requiresApprovalIsUndecidable() async throws {
        expectUndecidable(try await probe(Fixture(stub: .token("requiresApproval", exit: 0))))
    }

    @Test func unknownTokenIsUndecidable() async throws {
        expectUndecidable(try await probe(Fixture(stub: .token("unknown:7", exit: 0))))
    }

    @Test func failingStatusQueryIsUndecidable() async throws {
        expectUndecidable(try await probe(Fixture(stub: .token("enabled", exit: 3))))
    }

    /// 상태 조회가 10초 안에 끝나지 않으면 프로브가 그 프로세스를 내리고 4 로 끝난다.
    @Test func hangingStatusQueryIsUndecidableAndReaped() async throws {
        let outcome = try await probe(Fixture(stub: .hang))
        expectUndecidable(outcome)
        #expect(outcome.stubPid != nil, "스텁이 불리지 않았다")
        #expect(!outcome.stubAlive, "스텁 프로세스가 남았다")
        #expect(outcome.elapsed >= 10, "elapsed \(outcome.elapsed)")
    }

    @Test func regularFileAtLinkIsUndecidable() async throws {
        expectUndecidable(try await probe(Fixture(link: .regularFile)))
    }

    @Test func untrackedInputIsUndecidable() async throws {
        expectUndecidable(try await probe(Fixture(repo: .untrackedInSources)))
    }

    @Test func nonRepositoryIsUndecidable() async throws {
        expectUndecidable(try await probe(Fixture(repo: .notARepo)))
    }

    @Test func probeUsageFailureIsUndecidable() async throws {
        let outcome = try await probe(Fixture(), extraArguments: ["--bogus"])
        #expect(outcome.status == 4, "\(outcome.stderr)")
    }

    // MARK: - 기존 옵션과 새 조합의 사용법 실패(2)

    @Test func unknownArgumentStaysUsageFailure() async throws {
        let outcome = try await runScript { _ in ["--bogus"] }
        #expect(outcome.status == 2, "\(outcome.stderr)")
    }

    @Test func allowAdhocAloneStaysUsageFailure() async throws {
        let outcome = try await runScript { _ in ["--allow-adhoc"] }
        #expect(outcome.status == 2, "\(outcome.stderr)")
    }

    @Test func installDirWithoutModeIsUsageFailure() async throws {
        let outcome = try await runScript { paths in ["--install-dir", paths.install.path] }
        #expect(outcome.status == 2, "\(outcome.stderr)")
    }

    @Test func installWithoutRegisterIsUsageFailure() async throws {
        let outcome = try await runScript { paths in
            ["--install", "--install-dir", paths.install.path, "--bin-dir", paths.bin.path]
        }
        #expect(outcome.status == 2, "\(outcome.stderr)")
    }

    @Test func launchAgentsDirInApplyModeIsUsageFailure() async throws {
        let outcome = try await runScript { paths in
            ["--install", "--register-login-item", "--launch-agents-dir", paths.launchAgents.path]
        }
        #expect(outcome.status == 2, "\(outcome.stderr)")
        #expect(outcome.stderr.contains("사용법"), "\(outcome.stderr)")
    }

    // MARK: - 적용 점검(CC_APPLY_CHECK)

    private struct CheckOutcome {
        let status: Int32
        let stdout: String
        let stderr: String
        let installEntries: [String]
        let binEntries: [String]
        var lastLine: String? {
            stdout.split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init)
        }
    }

    private static let stubIdentity = "Fake Identity"
    private static let securityStub = """
        #!/bin/bash
        [ "$*" = "find-identity -v -p codesigning" ] || exit 1
        printf '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "%s"\\n' '\(stubIdentity)'
        printf '     1 valid identities found\\n'

        """

    /// 적용 모드를 `CC_APPLY_CHECK` 와 함께 부른다. PATH 앞의 `security` 스텁이 가짜 신원 하나만 내므로 실제
    /// 키체인은 읽지 않는다. 끝난 뒤 설치·링크 디렉터리의 항목을 돌려줘 점검이 아무것도 바꾸지 않았는지 본다.
    private func applyCheck(_ mode: String,
                            fixture: Fixture = Fixture(bundle: false, link: .absent),
                            identity: String = "Fake Identity") async throws -> CheckOutcome {
        let paths = try Self.makePaths()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        return try await OffPool.run("cc-lane.test.install-probe") {
            try Self.prepare(fixture, at: paths)
            let stubBin = paths.root.appendingPathComponent("stubbin", isDirectory: true)
            try Self.write(Self.securityStub, to: stubBin.appendingPathComponent("security"), executable: true)
            var environment = Self.childEnvironment(tmp: paths.scratch)
            environment["PATH"] = stubBin.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
            environment["CC_APPLY_CHECK"] = mode
            let arguments = [paths.repo.appendingPathComponent("Scripts/mkapp.sh").path,
                             "--install", "--register-login-item", "--identity", identity,
                             "--install-dir", paths.install.path, "--bin-dir", paths.bin.path]
            let result = try Self.runBlocking("/bin/bash", arguments, environment: environment)
            let fm = FileManager.default
            return CheckOutcome(
                status: result.status, stdout: result.stdout, stderr: result.stderr,
                installEntries: ((try? fm.contentsOfDirectory(atPath: paths.install.path)) ?? []).sorted(),
                binEntries: ((try? fm.contentsOfDirectory(atPath: paths.bin.path)) ?? []).sorted())
        }
    }

    @Test(arguments: ["kickoff", "pre-apply"])
    func applyCheckPassesWithoutInstalling(mode: String) async throws {
        let outcome = try await applyCheck(mode)
        #expect(outcome.status == 0, "\(outcome.stderr)")
        #expect(outcome.lastLine == "cc-apply-check: ok", "\(outcome.stdout)")
        #expect(outcome.installEntries.isEmpty, "\(outcome.installEntries)")
        #expect(outcome.binEntries.isEmpty, "\(outcome.binEntries)")
    }

    /// 이미 설치된 자리에서도 점검은 옛 번들과 링크를 그대로 둔다.
    @Test func applyCheckLeavesExistingInstallation() async throws {
        let outcome = try await applyCheck("kickoff", fixture: Fixture())
        #expect(outcome.status == 0, "\(outcome.stderr)")
        #expect(outcome.lastLine == "cc-apply-check: ok", "\(outcome.stdout)")
        #expect(outcome.installEntries == ["cc-lane.app"], "\(outcome.installEntries)")
        #expect(outcome.binEntries == ["cc-lane"], "\(outcome.binEntries)")
    }

    @Test func applyCheckFailsOnUntrackedInput() async throws {
        let outcome = try await applyCheck("kickoff", fixture: Fixture(bundle: false, link: .absent, repo: .untrackedInSources))
        #expect(outcome.status == 1, "\(outcome.stderr)")
        #expect(!outcome.stdout.contains("cc-apply-check: ok"), "\(outcome.stdout)")
    }

    @Test func applyCheckFailsOnRegularFileAtLink() async throws {
        let outcome = try await applyCheck("kickoff", fixture: Fixture(bundle: false, link: .regularFile))
        #expect(outcome.status == 1, "\(outcome.stderr)")
        #expect(!outcome.stdout.contains("cc-apply-check: ok"), "\(outcome.stdout)")
    }

    @Test func applyCheckFailsWithoutIdentity() async throws {
        let outcome = try await applyCheck("kickoff", identity: "Missing Identity")
        #expect(outcome.status == 3, "\(outcome.stderr)")
        #expect(!outcome.stdout.contains("cc-apply-check: ok"), "\(outcome.stdout)")
    }

    @Test func unknownApplyCheckModeIsUsageFailure() async throws {
        let outcome = try await applyCheck("deploy")
        #expect(outcome.status == 2, "\(outcome.stderr)")
        #expect(outcome.stderr.contains("CC_APPLY_CHECK"), "\(outcome.stderr)")
        #expect(outcome.installEntries.isEmpty, "\(outcome.installEntries)")
        #expect(outcome.binEntries.isEmpty, "\(outcome.binEntries)")
    }

    // MARK: - 서명 신원 결정(CC_LANE_SECURITY)

    private static let developmentA = "Apple Development: Test Person (TEAM000001)"
    private static let developmentB = "Apple Development: Other Person (TEAM000002)"
    private static let developerID = "Developer ID Application: Test Person (TEAM000001)"
    private static let fingerprintA = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    private static let fingerprintB = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
    private static let fingerprintC = "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC"

    /// 가짜 `security` 가 내는 신원 목록 줄. 실제 `find-identity -v` 의 꼴(번호·지문·따옴표 이름)을 따른다.
    private static func identityLines(_ entries: [(fingerprint: String, name: String)]) -> [String] {
        entries.enumerated().map { "  \($0.offset + 1)) \($0.element.fingerprint) \"\($0.element.name)\"" }
            + ["     \(entries.count) valid identities found"]
    }

    private struct IdentityOutcome {
        let status: Int32
        let stdout: String
        let stderr: String
        /// 가짜 `security` 가 불린 횟수.
        let securityCalls: Int
    }

    enum IdentityMode { case build, preApply, probe, selfCheck }

    /// `CC_LANE_SECURITY` 로 가짜 `security` 를 끼워 스크립트를 부른다. 가짜는 부를 때마다 인자를 기록하고
    /// `lines` 를 낸다. 서명 모드는 PATH 앞의 `swift` 스텁이 실패해 빌드·서명에 이르지 않고 끝나므로, 신원
    /// 결정 뒤 다음 단계로 넘어갔는지는 그 실패의 종료 코드와 신원 줄로 잰다.
    private func identityRun(_ mode: IdentityMode,
                             lines: [String],
                             identityArgument: String? = nil,
                             signIdentity: String? = nil) async throws -> IdentityOutcome {
        let paths = try Self.makePaths()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        return try await OffPool.run("cc-lane.test.install-probe") {
            let fixture = mode == .preApply ? Fixture(bundle: false, link: .absent) : Fixture()
            try Self.prepare(fixture, at: paths)
            let stubBin = paths.root.appendingPathComponent("stubbin", isDirectory: true)
            let log = paths.root.appendingPathComponent("security-calls")
            let output = lines.map { "printf '%s\\n' '\($0)'" }.joined(separator: "\n")
            let security = """
                #!/bin/bash
                printf '%s\\n' "$*" >> '\(log.path)'
                [ "$*" = "find-identity -v -p codesigning" ] || exit 1
                \(output)

                """
            let fakeSecurity = stubBin.appendingPathComponent("fake-security")
            try Self.write(security, to: fakeSecurity, executable: true)
            try Self.write("#!/bin/bash\nexit 1\n", to: stubBin.appendingPathComponent("swift"), executable: true)

            var environment = Self.childEnvironment(tmp: paths.scratch)
            environment["CC_LANE_SIGN_IDENTITY"] = signIdentity
            environment["CC_LANE_SELF_CHECK_IDENTITY"] = nil
            environment["CC_APPLY_CHECK"] = nil
            environment["CC_LANE_SECURITY"] = fakeSecurity.path
            environment["PATH"] = stubBin.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")

            var arguments = [paths.repo.appendingPathComponent("Scripts/mkapp.sh").path]
            switch mode {
            case .build:
                arguments += ["--skip-build", "--out", paths.root.appendingPathComponent("out").path]
            case .preApply:
                environment["CC_APPLY_CHECK"] = "pre-apply"
                arguments += ["--install", "--register-login-item",
                              "--install-dir", paths.install.path, "--bin-dir", paths.bin.path]
            case .probe:
                arguments += ["--check-installed", "--install-dir", paths.install.path, "--bin-dir", paths.bin.path,
                              "--launch-agents-dir", paths.launchAgents.path]
            case .selfCheck:
                arguments += ["--self-check"]
            }
            if let identityArgument { arguments += ["--identity", identityArgument] }
            let result = try Self.runBlocking("/bin/bash", arguments, environment: environment)
            let calls = ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
                .split(separator: "\n").count
            return IdentityOutcome(status: result.status, stdout: result.stdout, stderr: result.stderr,
                                   securityCalls: calls)
        }
    }

    /// 서명 모드가 신원을 정한 뒤 빌드 단계로 넘어갔다 — `swift` 스텁의 실패(배선 실패 2)로 끝난다.
    private func expectProceeded(_ outcome: IdentityOutcome, with identity: String,
                                 sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(outcome.status == 2, "\(outcome.stderr)", sourceLocation: sourceLocation)
        #expect(outcome.stderr.contains("mkapp: 서명 신원 — \(identity)\n"), "\(outcome.stderr)",
                sourceLocation: sourceLocation)
        #expect(outcome.stderr.contains("빌드 산출물 경로를 해소하지 못했습니다"), "\(outcome.stderr)",
                sourceLocation: sourceLocation)
    }

    @Test func buildSignsWithTheSingleDevelopmentCandidate() async throws {
        let outcome = try await identityRun(.build, lines: Self.identityLines([
            (Self.fingerprintA, Self.developmentA), (Self.fingerprintC, Self.developerID)]))
        expectProceeded(outcome, with: Self.developmentA)
    }

    /// 같은 인증서가 키체인 두 곳에 있으면 같은 지문이 두 줄로 나온다 — 후보는 하나다.
    @Test func duplicateFingerprintIsOneCandidate() async throws {
        let outcome = try await identityRun(.build, lines: Self.identityLines([
            (Self.fingerprintA, Self.developmentA), (Self.fingerprintA, Self.developmentA)]))
        expectProceeded(outcome, with: Self.developmentA)
    }

    @Test func buildWithoutCandidateExitsThreeWithReason() async throws {
        let outcome = try await identityRun(.build, lines: Self.identityLines([(Self.fingerprintC, Self.developerID)]))
        #expect(outcome.status == 3, "\(outcome.stderr)")
        #expect(outcome.stderr.contains("서명 신원을 정하지 못했습니다"), "\(outcome.stderr)")
        #expect(outcome.stderr.contains("신원이 없습니다"), "\(outcome.stderr)")
        #expect(!outcome.stderr.contains("빌드 산출물"), "\(outcome.stderr)")
    }

    /// 후보가 없으면 목록을 한 번만 읽는다 — 빈 신원으로 키체인 대조를 하지 않는다.
    @Test func missingCandidateDoesNotLookUpAnEmptyIdentity() async throws {
        let outcome = try await identityRun(.build, lines: Self.identityLines([]))
        #expect(outcome.status == 3, "\(outcome.stderr)")
        #expect(outcome.securityCalls == 1, "\(outcome.securityCalls)")
    }

    @Test func buildWithTwoCandidatesExitsThreeWithReason() async throws {
        let outcome = try await identityRun(.build, lines: Self.identityLines([
            (Self.fingerprintA, Self.developmentA), (Self.fingerprintB, Self.developmentB)]))
        #expect(outcome.status == 3, "\(outcome.stderr)")
        #expect(outcome.stderr.contains("2개 있어 하나를 고를 수 없습니다"), "\(outcome.stderr)")
        #expect(outcome.securityCalls == 1, "\(outcome.securityCalls)")
    }

    @Test func identityArgumentPrecedesTheKeychainCandidate() async throws {
        let lines = Self.identityLines([(Self.fingerprintA, Self.developmentA), (Self.fingerprintC, Self.developerID)])
        let outcome = try await identityRun(.build, lines: lines, identityArgument: Self.developerID,
                                            signIdentity: Self.developmentA)
        expectProceeded(outcome, with: Self.developerID)
    }

    @Test func signIdentityVariablePrecedesTheKeychainCandidate() async throws {
        let lines = Self.identityLines([(Self.fingerprintA, Self.developmentA), (Self.fingerprintC, Self.developerID)])
        let outcome = try await identityRun(.build, lines: lines, signIdentity: Self.developerID)
        expectProceeded(outcome, with: Self.developerID)
    }

    @Test func preApplyCheckUsesTheSingleCandidate() async throws {
        let outcome = try await identityRun(.preApply, lines: Self.identityLines([
            (Self.fingerprintA, Self.developmentA), (Self.fingerprintC, Self.developerID)]))
        #expect(outcome.status == 0, "\(outcome.stderr)")
        #expect(outcome.stderr.contains("mkapp: 서명 신원 — \(Self.developmentA)\n"), "\(outcome.stderr)")
        #expect(outcome.stdout.hasSuffix("cc-apply-check: ok\n"), "\(outcome.stdout)")
    }

    @Test func preApplyCheckWithoutCandidateExitsThree() async throws {
        let outcome = try await identityRun(.preApply, lines: Self.identityLines([]))
        #expect(outcome.status == 3, "\(outcome.stderr)")
        #expect(outcome.stderr.contains("신원이 없습니다"), "\(outcome.stderr)")
        #expect(outcome.securityCalls == 1, "\(outcome.securityCalls)")
        #expect(!outcome.stdout.contains("cc-apply-check: ok"), "\(outcome.stdout)")
    }

    @Test func preApplyCheckWithTwoCandidatesExitsThree() async throws {
        let outcome = try await identityRun(.preApply, lines: Self.identityLines([
            (Self.fingerprintA, Self.developmentA), (Self.fingerprintB, Self.developmentB)]))
        #expect(outcome.status == 3, "\(outcome.stderr)")
        #expect(outcome.stderr.contains("2개 있어 하나를 고를 수 없습니다"), "\(outcome.stderr)")
        #expect(!outcome.stdout.contains("cc-apply-check: ok"), "\(outcome.stdout)")
    }

    /// 프로브는 서명하지 않으므로 신원 목록을 읽지 않는다.
    @Test func probeDoesNotResolveAnIdentity() async throws {
        let outcome = try await identityRun(.probe, lines: Self.identityLines([]))
        #expect(outcome.status == 0, "\(outcome.stderr)")
        #expect(outcome.securityCalls == 0, "\(outcome.securityCalls)")
    }

    /// 옵트인 없는 자기 점검은 신원을 정하지 않고 개발 신원 서명을 건너뛴다.
    @Test func selfCheckWithoutOptInDoesNotResolveAnIdentity() async throws {
        let outcome = try await identityRun(.selfCheck, lines: Self.identityLines([]))
        #expect(outcome.stdout.contains("mkapp self-check: PASS="), "\(outcome.stdout)\n\(outcome.stderr)")
        #expect(outcome.securityCalls == 0, "\(outcome.securityCalls)")
        #expect(outcome.stdout.contains("CC_LANE_SELF_CHECK_IDENTITY=1 옵트인이 없어"), "\(outcome.stdout)")
    }
}
