import Testing
import Foundation
@testable import CCLaneKit

/// `register`·`unregister`·`status` 의 순서. launchctl 은 가짜이고, `bootstrap` 이 잡의 한 번 실행을 흉내 낸다.
@Suite(.offPool) struct PublishAgentRegistrarTests {
    private let trash = FixtureTrash()
    private static let unchanged = PublishAgentRegistrar.unchanged
    private static let retained = PublishAgentRegistrar.retained
    private static let notReleased = "해제하지 못함"
    private static let lockBusy = "다른 발행 에이전트 등록이나 해제가 끝나지 않음(1초)"

    private func fixture() throws -> RunnerFixture { try RunnerFixture(trash: trash) }

    private func gui(_ fixture: RunnerFixture) -> String { "gui/\(fixture.uid)" }
    private func service(_ fixture: RunnerFixture) -> String { "gui/\(fixture.uid)/\(PublishAgentSpec.label)" }

    private func plistBytes(_ fixture: RunnerFixture) -> Data? { try? StoreIO.readData(at: fixture.plistURL) }

    private func writtenSpec(_ fixture: RunnerFixture) -> PublishAgentSpec? {
        guard let data = plistBytes(fixture), case .ours(let spec) = PublishAgentSpec.parse(data) else { return nil }
        return spec
    }

    private func bootstraps(_ launchctl: FakeLaunchctl) -> Int {
        launchctl.calls.filter { $0.first == "bootstrap" }.count
    }

    private func unanswered(_ fixture: RunnerFixture) -> String {
        "launchctl print \(service(fixture)) 가 답하지 않음 (exit -1): 잡이 올라와 있는지 확인하지 못함"
    }

    // MARK: register — 순서와 결과

    @Test func firstRegistrationRunsTheSequenceAndSucceeds() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl(onBootstrap: fixture.standardRun())
        let report = fixture.registrar(launchctl: launchctl).register()
        #expect(report.exit == .success, "\(report)")
        #expect(launchctl.calls == [["print", gui(fixture)], ["print", service(fixture)],
                                    ["bootstrap", gui(fixture), fixture.plistURL.path]])
        #expect(report.out.contains("프로그램 경로: \(RunnerFixture.programPath)"))
        #expect(report.out.contains("plist: \(fixture.plistURL.path)"))
        #expect(report.out.contains("  summary: published 1 account"))
        #expect(report.err.isEmpty)
        let spec = try #require(writtenSpec(fixture))
        #expect(spec.token == RunnerFixture.tokenA)
        #expect(spec.programPath == RunnerFixture.programPath)
        #expect(spec.interval == 60)
        var info = stat()
        #expect(stat(fixture.plistURL.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o644)
        #expect(stat(fixture.launchAgents.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
        #expect(stat(try fixture.log().directory.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
    }

    @Test func reRegistrationBootsOutAndChangesTheToken() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec(token: RunnerFixture.tokenB))
        let launchctl = FakeLaunchctl(serviceLoaded: true, onBootstrap: fixture.standardRun())
        let report = fixture.registrar(launchctl: launchctl, token: RunnerFixture.tokenC).register()
        #expect(report.exit == .success, "\(report)")
        #expect(launchctl.calls == [["print", gui(fixture)], ["print", service(fixture)], ["bootout", service(fixture)],
                                    ["print", service(fixture)],
                                    ["bootstrap", gui(fixture), fixture.plistURL.path]])
        #expect(writtenSpec(fixture)?.token == RunnerFixture.tokenC)
    }

    @Test func overlappingRunsOnlyAcceptTheNewToken() throws {
        let fixture = try fixture()
        let lines: (PublishAgentSpec) -> Void = { spec in
            let log = try? fixture.log()
            try? fixture.publish(into: fixture.usage.environment)
            try? RunnerFixture.append(["old summary", RunnerFixture.runnerLine(token: RunnerFixture.tokenB),
                                       "manual summary", RunnerFixture.runnerLine(token: nil),
                                       "new summary", RunnerFixture.runnerLine(token: spec.token)], to: log!)
        }
        let report = fixture.registrar(launchctl: FakeLaunchctl(onBootstrap: lines)).register()
        #expect(report.exit == .success, "\(report)")
        #expect(report.out.contains("  new summary"))
        #expect(!report.out.contains("  old summary"))
    }

    @Test func overlappingRunsWithoutTheNewTokenFailAfterTheBudget() throws {
        let fixture = try fixture()
        let lines: (PublishAgentSpec) -> Void = { _ in
            try? fixture.publish(into: fixture.usage.environment)
            try? RunnerFixture.append([RunnerFixture.runnerLine(token: RunnerFixture.tokenB),
                                       RunnerFixture.runnerLine(token: nil)], to: try! fixture.log())
        }
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: FakeLaunchctl(onBootstrap: lines), sleeps: sleeps).register()
        #expect(report.exit == .refused)
        #expect(report.err.first == Self.retained)
        #expect(sleeps.total == .seconds(20))
        #expect(writtenSpec(fixture) != nil)
    }

    @Test func silentJobFailsAfterTwentySecondsAndKeepsTheRegistration() throws {
        let fixture = try fixture()
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: FakeLaunchctl(), sleeps: sleeps).register()
        #expect(report.exit == .refused)
        #expect(report.err.first == Self.retained)
        #expect(sleeps.total == .seconds(20))
        #expect(writtenSpec(fixture)?.token == RunnerFixture.tokenA)
    }

    @Test func bootoutFailureChangesNothing() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec(token: RunnerFixture.tokenB))
        let before = plistBytes(fixture)
        let launchctl = FakeLaunchctl(serviceLoaded: true, onBootstrap: fixture.standardRun())
        launchctl.script(.bootout, exit: 5, stderr: "Boot-out failed: 5: Input/output error")
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps).register()
        #expect(report.exit == .refused)
        #expect(report.err.first == Self.unchanged)
        #expect(sleeps.total == .seconds(7))
        #expect(plistBytes(fixture) == before)
        #expect(!launchctl.calls.contains { $0.first == "bootstrap" })
    }

    @Test func bootstrapFailureOnFirstRegistrationRemovesThePlist() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl()
        launchctl.script(.bootstrap, exit: 5, stderr: "Bootstrap failed: 5: Input/output error\nmore")
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps).register()
        #expect(report.exit == .refused)
        #expect(report.err.first == PublishAgentRegistrar.notRegistered)
        #expect(report.err.contains("launchctl: Bootstrap failed: 5: Input/output error"))
        #expect(bootstraps(launchctl) == 3)
        #expect(sleeps.total == .seconds(2))
        #expect(plistBytes(fixture) == nil)
    }

    @Test func bootstrapFailureOnReRegistrationDoesNotRestoreTheOldPlist() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec(token: RunnerFixture.tokenB))
        let launchctl = FakeLaunchctl(serviceLoaded: true)
        launchctl.script(.bootstrap, exit: 5)
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps).register()
        #expect(report.exit == .refused)
        #expect(report.err.first == PublishAgentRegistrar.notRegistered)
        #expect(bootstraps(launchctl) == 3)
        #expect(sleeps.total == .seconds(2))
        #expect(plistBytes(fixture) == nil)
    }

    // MARK: register — 옛 잡의 종료 대기와 재시도

    @Test func registerWaitsForTheOldJobToExit() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec(token: RunnerFixture.tokenB))
        let launchctl = FakeLaunchctl(serviceLoaded: true, terminatingPrints: 3, onBootstrap: fixture.standardRun())
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps, token: RunnerFixture.tokenC).register()
        #expect(report.exit == .success, "\(report)")
        let printService = ["print", service(fixture)]
        #expect(launchctl.calls == [["print", gui(fixture)], printService, ["bootout", service(fixture)],
                                    printService, printService, printService, printService,
                                    ["bootstrap", gui(fixture), fixture.plistURL.path]])
        #expect(sleeps.total == .milliseconds(1500))
    }

    @Test func bootstrapIsTriedAfterTheTerminationBudget() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl(serviceLoaded: true, terminatingPrints: .max, onBootstrap: fixture.standardRun())
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps).register()
        #expect(report.exit == .success, "\(report)")
        #expect(report.err.isEmpty)
        #expect(sleeps.total == .seconds(7))
        #expect(bootstraps(launchctl) == 1)
    }

    @Test func failureAfterTheTerminationBudgetReportsTheUnconfirmedExit() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec(token: RunnerFixture.tokenB))
        let launchctl = FakeLaunchctl(serviceLoaded: true, terminatingPrints: .max)
        launchctl.script(.bootstrap, exit: 5, stderr: "Bootstrap failed: 5: Input/output error")
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps).register()
        #expect(report.exit == .refused)
        #expect(report.err == ["등록되지 않음", "launchctl bootstrap 실패 (exit 5)",
                               "launchctl: Bootstrap failed: 5: Input/output error",
                               "옛 잡의 종료를 확인하지 못함 (상한 7초)"])
        #expect(plistBytes(fixture) == nil)
        #expect(bootstraps(launchctl) == 3)
        #expect(sleeps.total == .seconds(9))
    }

    @Test func bootstrapSucceedsOnTheThirdAttempt() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec(token: RunnerFixture.tokenB))
        let launchctl = FakeLaunchctl(serviceLoaded: true, onBootstrap: fixture.standardRun())
        launchctl.script(.bootstrap, exits: [5, 5, 0])
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps, token: RunnerFixture.tokenC).register()
        #expect(report.exit == .success, "\(report)")
        #expect(bootstraps(launchctl) == 3)
        #expect(sleeps.total == .seconds(2))
        #expect(writtenSpec(fixture)?.token == RunnerFixture.tokenC)
    }

    /// 종료 코드 -1 은 launchctl 이 답하지 못한 결과다.
    @Test func unansweredBootstrapIsNotRetried() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl()
        launchctl.script(.bootstrap, exit: -1)
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps).register()
        #expect(report.exit == .refused)
        #expect(report.err.first == PublishAgentRegistrar.notRegistered)
        #expect(bootstraps(launchctl) == 1)
        #expect(sleeps.total == .zero)
        #expect(plistBytes(fixture) == nil)
    }

    @Test func bootoutFailureIsIgnoredOnceTheOldJobExits() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec(token: RunnerFixture.tokenB))
        let launchctl = FakeLaunchctl(serviceLoaded: true, terminatingPrints: 1, onBootstrap: fixture.standardRun())
        launchctl.script(.bootout, exit: 37)
        let report = fixture.registrar(launchctl: launchctl, token: RunnerFixture.tokenC).register()
        #expect(report.exit == .success, "\(report)")
        #expect(writtenSpec(fixture)?.token == RunnerFixture.tokenC)
    }

    @Test func unansweredBootoutAndPrintChangeNothing() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec(token: RunnerFixture.tokenB))
        let before = plistBytes(fixture)
        let launchctl = FakeLaunchctl(serviceLoaded: true, onBootstrap: fixture.standardRun())
        launchctl.script(.bootout, exit: -1)
        launchctl.script(.printService, exits: [0, -1])
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps).register()
        #expect(report.exit == .refused)
        #expect(report.err.first == Self.unchanged)
        #expect(plistBytes(fixture) == before)
        #expect(bootstraps(launchctl) == 0)
        #expect(sleeps.total == .zero)
    }

    @Test func bootstrapFailureAfterAConfirmedExitDoesNotReportTheOldJob() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl(serviceLoaded: true, terminatingPrints: 1)
        launchctl.script(.bootstrap, exit: 5)
        let report = fixture.registrar(launchctl: launchctl).register()
        #expect(report.exit == .refused)
        #expect(report.err == [PublishAgentRegistrar.notRegistered, "launchctl bootstrap 실패 (exit 5)"])
    }

    /// 0 과 -1 이 아닌 코드는 113 이 아니어도 잡이 내려간 것으로 읽는다.
    @Test func anotherPrintFailureAfterBootoutCountsAsAnExit() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl(serviceLoaded: true, onBootstrap: fixture.standardRun())
        launchctl.script(.printService, exits: [0, 3])
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps).register()
        #expect(report.exit == .success, "\(report)")
        #expect(sleeps.total == .zero)
    }

    @Test func bootstrapFailureReportsTheLastExitCode() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl()
        launchctl.script(.bootstrap, exits: [5, 5, 37])
        let report = fixture.registrar(launchctl: launchctl).register()
        #expect(report.err == [PublishAgentRegistrar.notRegistered, "launchctl bootstrap 실패 (exit 37)"])
        #expect(bootstraps(launchctl) == 3)
    }

    @Test func unansweredPrintAfterASuccessfulBootoutContinuesWithoutWaiting() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl(serviceLoaded: true, onBootstrap: fixture.standardRun())
        launchctl.script(.printService, exits: [0, -1])
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps).register()
        #expect(report.exit == .success, "\(report)")
        #expect(sleeps.total == .zero)
        #expect(bootstraps(launchctl) == 1)
    }

    @Test func registerRefusesWhenTheFirstPrintIsUnanswered() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec(token: RunnerFixture.tokenB))
        let before = plistBytes(fixture)
        let launchctl = FakeLaunchctl(serviceLoaded: true, onBootstrap: fixture.standardRun())
        launchctl.script(.printService, exit: -1, stderr: "launchctl timed out\n")
        let report = fixture.registrar(launchctl: launchctl, token: RunnerFixture.tokenC).register()
        #expect(report.exit == .refused)
        #expect(report.err == [Self.unchanged, unanswered(fixture), "launchctl: launchctl timed out"])
        #expect(launchctl.calls == [["print", gui(fixture)], ["print", service(fixture)]])
        #expect(plistBytes(fixture) == before)
    }

    /// 잡 실행의 종료 4 는 다른 0 아닌 종료와 같다 — 등록은 남고 확인 실패로 거부된다.
    @Test func runExitFourIsAnUnconfirmedRegistration() throws {
        let fixture = try fixture()
        let report = fixture.registrar(launchctl: FakeLaunchctl(onBootstrap: fixture.standardRun(exit: 4))).register()
        #expect(report.exit == .refused, "\(report)")
        #expect(report.err.first == Self.retained)
        #expect(report.err.contains("잡의 실행이 exit=4 로 끝남"))
        #expect(writtenSpec(fixture) != nil)
    }

    @Test func refusedRunExitIsOneWithRegistrationKept() throws {
        let fixture = try fixture()
        let report = fixture.registrar(launchctl: FakeLaunchctl(onBootstrap: fixture.standardRun(exit: 1))).register()
        #expect(report.exit == .refused)
        #expect(report.err.first == Self.retained)
        #expect(writtenSpec(fixture) != nil)
    }

    @Test func envelopeFailureIsOneWithRegistrationKept() throws {
        let fixture = try fixture()
        let onlyLine: (PublishAgentSpec) -> Void = { spec in
            try? RunnerFixture.append([RunnerFixture.runnerLine(token: spec.token)], to: try! fixture.log())
        }
        let report = fixture.registrar(launchctl: FakeLaunchctl(onBootstrap: onlyLine)).register()
        #expect(report.exit == .refused)
        #expect(report.err.first == Self.retained)
        #expect(report.out.contains { $0.hasPrefix("확인 봉투: 실패") })
    }

    // MARK: register — 사전 거부

    private func expectRefusedUntouched(_ report: PublishAgentReport, _ fixture: RunnerFixture,
                                        _ launchctl: FakeLaunchctl, calls: Int = 0,
                                        sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(report.exit == .refused, sourceLocation: sourceLocation)
        #expect(report.err.first == Self.unchanged, sourceLocation: sourceLocation)
        #expect(launchctl.calls.count == calls, "\(launchctl.calls)", sourceLocation: sourceLocation)
    }

    @Test func foreignAndUnparseablePlistAreLeftByteForByte() throws {
        for bytes in [Data("garbage <<<".utf8),
                      try PropertyListSerialization.data(fromPropertyList: ["Label": "com.example.other"],
                                                         format: .xml, options: 0)] {
            let fixture = try fixture()
            try StoreIO.ensureDirectory(at: fixture.launchAgents)
            try bytes.write(to: fixture.plistURL)
            let launchctl = FakeLaunchctl()
            let report = fixture.registrar(launchctl: launchctl).register()
            expectRefusedUntouched(report, fixture, launchctl)
            #expect(plistBytes(fixture) == bytes)
        }
    }

    @Test func ephemeralAndBuildPathsAreRefused() throws {
        let fixture = try fixture()
        for path in ["/tmp/cc-lane", "/private/tmp/x/cc-lane", "/private/var/folders/ab/T/cc-lane",
                     "/Users/fixture/repo/.build/release/cc-lane"] {
            let launchctl = FakeLaunchctl()
            let report = fixture.registrar(launchctl: launchctl, executablePath: path).register()
            expectRefusedUntouched(report, fixture, launchctl)
            #expect(report.err.contains { $0.contains("make clean") })
            #expect(report.err.contains(PublishAgentRegistrar.applyCommand))
        }
        #expect(!PublishAgentRegistrar.isEphemeral("/opt/x.build/cc-lane"))
        #expect(!PublishAgentRegistrar.isEphemeral("/tmpdir/cc-lane"))
        #expect(plistBytes(fixture) == nil)
    }

    @Test func missingOrNonExecutableProgramIsRefused() throws {
        let fixture = try fixture()
        let missing = FakeLaunchctl()
        expectRefusedUntouched(fixture.registrar(launchctl: missing, executablePath: nil).register(), fixture, missing)
        let blocked = FakeLaunchctl()
        expectRefusedUntouched(fixture.registrar(launchctl: blocked, isExecutable: { _ in false }).register(),
                               fixture, blocked)
    }

    @Test func unresolvableEnvironmentIsRefused() throws {
        let fixture = try fixture()
        for (home, state) in [("relative/home", nil), ("", nil), (fixture.home + "/", nil),
                              (fixture.home, "relative/state")] as [(String, String?)] {
            let launchctl = FakeLaunchctl()
            let report = fixture.registrar(launchctl: launchctl, home: home, xdgStateHome: state).register()
            expectRefusedUntouched(report, fixture, launchctl)
        }
    }

    @Test func missingGuiDomainIsRefusedWithoutTheStateLookup() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl()
        launchctl.script(.printDomain, exit: 113)
        let lookups = LookupCounter()
        let report = fixture.registrar(launchctl: launchctl, launchdStateHome: {
            lookups.hit()
            return .value("")
        }).register()
        expectRefusedUntouched(report, fixture, launchctl, calls: 1)
        #expect(lookups.count == 0)
    }

    @Test func stateHomeComparisonTable() throws {
        // 통과하는 경우는 등록을 끝까지 돌리므로 경우마다 새 홈을 쓴다. 상태 루트는 그 홈 아래다.
        let passing: [(String) -> (String?, PublishAgentRegistrar.LookupResult)] = [
            { _ in (nil, .value("")) },
            { _ in ("", .value("\n")) },
            { home in (home + "/state", .value(home + "/state\n")) },
            { home in (home + "/state", .value(home + "/state")) },
        ]
        for make in passing {
            let fixture = try self.fixture()
            let (shell, launchd) = make(fixture.home)
            let report = fixture.registrar(launchctl: FakeLaunchctl(onBootstrap: fixture.standardRun()),
                                           xdgStateHome: shell, launchdStateHome: { launchd }).register()
            #expect(report.exit == .success, "\(String(describing: shell)) \(launchd): \(report)")
        }
        let fixture = try fixture()
        let state = fixture.home + "/state"
        let other = fixture.home + "/other-state"
        let refused: [(String?, PublishAgentRegistrar.LookupResult)] = [
            (state, .value("")), (nil, .value(state)), (state, .value(other)), (state, .failed("getenv exit 1")),
            (nil, .failed("getenv exit 1")),
        ]
        for (shell, launchd) in refused {
            let launchctl = FakeLaunchctl()
            let report = fixture.registrar(launchctl: launchctl, xdgStateHome: shell,
                                           launchdStateHome: { launchd }).register()
            expectRefusedUntouched(report, fixture, launchctl, calls: 1)
            #expect(report.err.contains(RunnerFixture.prescription), "\(report)")
            #expect(report.err.contains { $0.hasPrefix("셸: ") })
        }
    }

    @Test func accountHomeComparison() throws {
        let fixture = try fixture()
        let link = fixture.home + "-link"
        #expect(symlink(fixture.home, link) == 0)
        trash.track(URL(fileURLWithPath: link))
        let refused: [PublishAgentRegistrar.LookupResult] = [
            .value("/Users/someone-else"), .failed("no entry"), .value(link),
        ]
        for result in refused {
            let launchctl = FakeLaunchctl()
            let report = fixture.registrar(launchctl: launchctl, accountHome: { result }).register()
            expectRefusedUntouched(report, fixture, launchctl)
            #expect(report.err.contains("셸의 HOME: \(fixture.home)"))
        }
        let report = fixture.registrar(launchctl: FakeLaunchctl(onBootstrap: fixture.standardRun()),
                                       accountHome: { .value(fixture.home) }).register()
        #expect(report.exit == .success)
    }

    // MARK: unregister

    @Test func unregisterWithNothingInstalled() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl()
        let report = fixture.registrar(launchctl: launchctl).unregister()
        #expect(report.exit == .success)
        #expect(report.out == [PublishAgentRegistrar.nothingInstalled])
        #expect(launchctl.calls == [["print", service(fixture)]])
    }

    @Test func unregisterBootsOutRemovesThePlistAndKeepsTheData() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl(onBootstrap: fixture.standardRun())
        #expect(fixture.registrar(launchctl: launchctl).register().exit == .success)
        let log = try fixture.log()
        try Data().write(to: log.lockPath)
        try Data("old\n".utf8).write(to: log.rotatedPath)
        let loaded = FakeLaunchctl(serviceLoaded: true)
        let report = fixture.registrar(launchctl: loaded).unregister()
        #expect(report.exit == .success)
        #expect(loaded.calls == [["print", service(fixture)], ["bootout", service(fixture)]])
        #expect(plistBytes(fixture) == nil)
        for kept in [fixture.usage.usageFile, log.path, log.rotatedPath, log.lockPath] {
            #expect(FileManager.default.fileExists(atPath: kept.path), "\(kept.path)")
        }
    }

    @Test func unregisterBootoutFailureKeepsThePlist() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec())
        let launchctl = FakeLaunchctl(serviceLoaded: true)
        launchctl.script(.bootout, exit: 5)
        let report = fixture.registrar(launchctl: launchctl).unregister()
        #expect(report.exit == .refused)
        #expect(plistBytes(fixture) != nil)
    }

    @Test func unregisterLeavesForeignPlistAlone() throws {
        let fixture = try fixture()
        try StoreIO.ensureDirectory(at: fixture.launchAgents)
        let bytes = try PropertyListSerialization.data(fromPropertyList: ["Label": "com.example.other"],
                                                       format: .xml, options: 0)
        try bytes.write(to: fixture.plistURL)
        let launchctl = FakeLaunchctl(serviceLoaded: true)
        let report = fixture.registrar(launchctl: launchctl).unregister()
        #expect(report.exit == .refused)
        #expect(launchctl.calls.isEmpty)
        #expect(plistBytes(fixture) == bytes)
    }

    @Test func unregisterRefusesWhenThePrintIsUnanswered() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec())
        let before = plistBytes(fixture)
        let launchctl = FakeLaunchctl(serviceLoaded: true)
        launchctl.script(.printService, exit: -1)
        let report = fixture.registrar(launchctl: launchctl).unregister()
        #expect(report.exit == .refused)
        #expect(report.err == [Self.notReleased, unanswered(fixture)])
        #expect(launchctl.calls == [["print", service(fixture)]])
        #expect(plistBytes(fixture) == before)
        close(try fixture.holdRegisterLock())
    }

    // MARK: unregister — 등록 잠금

    /// 등록이 옛 잡의 종료를 기다리는 동안과 `bootstrap` 을 다시 시도하기 전에 끼어든 해제.
    @Test func unregisterDuringARegistrationIsRefusedAndLeavesItIntact() throws {
        for retrying in [false, true] {
            let fixture = try fixture()
            try fixture.writePlist(try fixture.spec(token: RunnerFixture.tokenB))
            let launchctl = FakeLaunchctl(serviceLoaded: true, terminatingPrints: retrying ? 0 : 1,
                                          onBootstrap: fixture.standardRun())
            if retrying { launchctl.script(.bootstrap, exits: [5, 0]) }
            let overlapping = FakeLaunchctl(serviceLoaded: true)
            var reports: [PublishAgentReport] = []
            var kept: [Bool] = []
            let sleeps = SleepRecorder(onRecord: {
                guard reports.isEmpty else { return }
                let before = self.plistBytes(fixture)
                reports.append(fixture.registrar(launchctl: overlapping).unregister())
                kept.append(before != nil && self.plistBytes(fixture) == before)
            })
            let registered = fixture.registrar(launchctl: launchctl, sleeps: sleeps,
                                               token: RunnerFixture.tokenC).register()
            #expect(reports == [PublishAgentReport(exit: .refused, err: [Self.notReleased, Self.lockBusy])],
                    "\(retrying)")
            #expect(kept == [true], "\(retrying)")
            #expect(overlapping.calls.isEmpty, "\(retrying)")
            #expect(registered.exit == .success, "\(retrying): \(registered)")
            #expect(writtenSpec(fixture)?.token == RunnerFixture.tokenC, "\(retrying)")

            let released = fixture.registrar(launchctl: FakeLaunchctl(serviceLoaded: true)).unregister()
            #expect(released.exit == .success, "\(retrying): \(released)")
            #expect(plistBytes(fixture) == nil, "\(retrying)")
        }
    }

    @Test func unregisterReadsThePlistAfterTakingTheLock() throws {
        let fixture = try fixture()
        let written = try fixture.spec(token: RunnerFixture.tokenC)
        var held: Int32? = try fixture.holdRegisterLock()
        defer { if let held { close(held) } }
        let sleeps = SleepRecorder(onRecord: {
            guard let descriptor = held else { return }
            #expect(throws: Never.self) { try fixture.writePlist(written) }
            close(descriptor)
            held = nil
        })
        let launchctl = FakeLaunchctl(serviceLoaded: true)
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps).unregister()
        #expect(report.exit == .success, "\(report)")
        #expect(held == nil)
        #expect(launchctl.calls == [["print", service(fixture)], ["bootout", service(fixture)]])
        #expect(plistBytes(fixture) == nil)
    }

    @Test func unregisterWaitsForTheLockBudgetThenRefusesUnchanged() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec())
        let before = plistBytes(fixture)
        let held = try fixture.holdRegisterLock()
        defer { close(held) }
        let launchctl = FakeLaunchctl(serviceLoaded: true)
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps, lockBudget: .seconds(1)).unregister()
        #expect(report.exit == .refused)
        #expect(report.err == [Self.notReleased, Self.lockBusy], "\(report)")
        #expect(sleeps.total == .seconds(1))
        #expect(launchctl.calls.isEmpty)
        #expect(plistBytes(fixture) == before)
    }

    @Test func unregisterReleasesTheLockWhenItEnds() throws {
        let fixture = try fixture()
        try fixture.writePlist(try fixture.spec())
        let report = fixture.registrar(launchctl: FakeLaunchctl(serviceLoaded: true)).unregister()
        #expect(report.exit == .success, "\(report)")
        close(try fixture.holdRegisterLock())
    }

    @Test func unregisterRefusesWhenTheLockCannotBeTaken() throws {
        let prescription = "HOME 을 계정 홈으로 둔 셸(새 로그인 셸 등)에서 다시 해제한다."
        let cases: [(reason: String, tail: (RunnerFixture) -> [String],
                     registrar: (RunnerFixture, FakeLaunchctl) throws -> PublishAgentRegistrar)] = [
            ("HOME 이나 launchd 의 XDG_STATE_HOME 이 해석되지 않음: ", { _ in [] }, { fixture, launchctl in
                fixture.registrar(launchctl: launchctl, home: "relative/home")
            }),
            ("HOME 이나 launchd 의 XDG_STATE_HOME 이 해석되지 않음: ", { _ in [] }, { fixture, launchctl in
                fixture.registrar(launchctl: launchctl, launchdStateHome: { .value("relative/state\n") })
            }),
            ("launchd 사용자 문맥의 XDG_STATE_HOME 을 읽지 못함: getenv exit 1", { _ in [] }, { fixture, launchctl in
                fixture.registrar(launchctl: launchctl, launchdStateHome: { .failed("getenv exit 1") })
            }),
            ("계정 홈을 조회하지 못함: no entry", { ["셸의 HOME: \($0.home)", prescription] }, { fixture, launchctl in
                fixture.registrar(launchctl: launchctl, accountHome: { .failed("no entry") })
            }),
            ("셸의 HOME 이 계정 홈과 다름",
             { ["셸의 HOME: \($0.home)", "계정 홈: /Users/someone-else", prescription] }, { fixture, launchctl in
                fixture.registrar(launchctl: launchctl, accountHome: { .value("/Users/someone-else") })
            }),
            ("로그 디렉터리를 만들지 못함: ", { _ in [] }, { fixture, launchctl in
                let state = fixture.home + "/state-file"
                try Data().write(to: URL(fileURLWithPath: state))
                return fixture.registrar(launchctl: launchctl, launchdStateHome: { .value(state) })
            }),
            ("등록 잠금을 열지 못함: ", { _ in [] }, { fixture, launchctl in
                try StoreIO.ensureDirectory(at: PublishAgentRegistrar.registerLockPath(try fixture.log()))
                return fixture.registrar(launchctl: launchctl)
            }),
        ]
        for (reason, tail, make) in cases {
            let fixture = try fixture()
            try fixture.writePlist(try fixture.spec())
            let before = plistBytes(fixture)
            let launchctl = FakeLaunchctl(serviceLoaded: true)
            let report = try make(fixture, launchctl).unregister()
            #expect(report.exit == .refused, "\(reason)")
            #expect(report.err.first == Self.notReleased, "\(reason)")
            #expect(report.err.dropFirst().first?.hasPrefix(reason) == true, "\(reason): \(report.err)")
            #expect(Array(report.err.dropFirst(2)) == tail(fixture), "\(reason): \(report.err)")
            #expect(launchctl.calls.isEmpty, "\(reason)")
            #expect(plistBytes(fixture) == before, "\(reason)")
        }
    }

    /// 잠금 위치는 셸 값이 아니라 launchd 사용자 문맥의 값이 정한다.
    @Test func unregisterTakesTheLockUnderTheLaunchdStateHome() throws {
        let cases: [(name: String, shell: (String) -> String, held: String, exit: PublishAgentExit)] = [
            ("launchd 쪽이 잡힘", { $0 + "/shell-state" }, "/launchd-state", .refused),
            ("셸 쪽만 잡힘", { $0 + "/shell-state" }, "/shell-state", .success),
            ("셸 값이 상대 경로", { _ in "relative/state" }, "/shell-state", .success),
        ]
        for (name, shell, heldState, exit) in cases {
            let fixture = try fixture()
            try fixture.writePlist(try fixture.spec())
            let held = try fixture.holdRegisterLock(xdgStateHome: fixture.home + heldState)
            defer { close(held) }
            let launchd = fixture.home + "/launchd-state\n"
            let report = fixture.registrar(launchctl: FakeLaunchctl(serviceLoaded: true),
                                           xdgStateHome: shell(fixture.home),
                                           launchdStateHome: { .value(launchd) }).unregister()
            #expect(report.exit == exit, "\(name): \(report)")
            #expect(report.err == (exit == .refused ? [Self.notReleased, Self.lockBusy] : []), "\(name)")
            #expect((plistBytes(fixture) == nil) == (exit == .success), "\(name)")
        }
    }

    // MARK: status

    /// 정상 설치 — 실재하는 실행 파일을 고정 경로로 둔 plist, 로그의 실행 줄, 신선한 사용량 파일.
    private func installed(_ fixture: RunnerFixture, xdgStateHome: String? = nil,
                           interval: Int64 = RunnerFixture.interval) throws -> PublishAgentSpec {
        let program = try fixture.makeProgram()
        let spec = try fixture.spec(programPath: program, xdgStateHome: xdgStateHome, interval: interval)
        try fixture.writePlist(spec)
        let environment = try fixture.environment(xdgStateHome: xdgStateHome)
        try fixture.publish(into: environment)
        try RunnerFixture.append(["summary", RunnerFixture.runnerLine(token: spec.token)],
                                 to: PublishAgentLog(environment: environment))
        return spec
    }

    private func status(_ fixture: RunnerFixture, _ spec: PublishAgentSpec, loaded: Bool = true,
                        clock: Date = RunnerFixture.now, xdgStateHome: String? = nil,
                        launchd: PublishAgentRegistrar.LookupResult? = nil,
                        accountHome: PublishAgentRegistrar.LookupResult? = nil,
                        executablePath: String? = nil) -> PublishAgentReport {
        let launchdValue = launchd ?? .value(spec.xdgStateHome ?? "")
        let accountValue = accountHome ?? .value(fixture.home)
        return fixture.registrar(launchctl: FakeLaunchctl(serviceLoaded: loaded),
                                 executablePath: executablePath ?? spec.programPath,
                                 isExecutable: { access($0, X_OK) == 0 }, xdgStateHome: xdgStateHome, clock: clock,
                                 launchdStateHome: { launchdValue }, accountHome: { accountValue }).status()
    }

    @Test func statusHealthyIsZero() throws {
        let fixture = try fixture()
        let spec = try installed(fixture)
        let report = status(fixture, spec)
        #expect(report.exit == .success, "\(report)")
        #expect(report.out.contains("마지막 실행 줄: \(RunnerFixture.runnerLine(token: spec.token)) "
                                    + "(\(PublishAgentLog.fileName))"))
    }

    @Test func statusReportsEachDrift() throws {
        let cases: [(String, (RunnerFixture, PublishAgentSpec) throws -> PublishAgentReport)] = [
            ("고정 경로 없음", { fixture, spec in
                try FileManager.default.removeItem(atPath: spec.programPath)
                return self.status(fixture, spec)
            }),
            ("실행 불가", { fixture, spec in
                #expect(chmod(spec.programPath, 0o644) == 0)
                return self.status(fixture, spec)
            }),
            ("호출한 실행 파일과 다름", { fixture, spec in
                self.status(fixture, spec, executablePath: "/opt/elsewhere/cc-lane")
            }),
            ("로그 디렉터리 없음", { fixture, spec in
                try FileManager.default.removeItem(at: try fixture.log().directory)
                return self.status(fixture, spec)
            }),
            ("앱이 보는 상태 루트와 다름", { fixture, spec in
                self.status(fixture, spec, launchd: .value(fixture.home + "/elsewhere\n"))
            }),
            ("앱이 보는 상태 루트를 확인하지 못함", { fixture, spec in
                self.status(fixture, spec, launchd: .failed("getenv exit 1"))
            }),
            ("앱이 보는 홈과 다름", { fixture, spec in
                self.status(fixture, spec, accountHome: .value("/Users/someone-else"))
            }),
            ("앱이 보는 홈을 확인하지 못함", { fixture, spec in
                self.status(fixture, spec, accountHome: .failed("no entry"))
            }),
            ("파일 낡음", { fixture, spec in
                self.status(fixture, spec, clock: RunnerFixture.now.addingTimeInterval(181))
            }),
            ("봉투 틀림", { fixture, spec in
                #expect(chmod(fixture.usage.usageFile.path, 0o644) == 0)
                return self.status(fixture, spec)
            }),
        ]
        for (reason, run) in cases {
            let fixture = try fixture()
            let spec = try installed(fixture)
            let report = try run(fixture, spec)
            #expect(report.exit == .drifted, "\(reason): \(report)")
            #expect(report.err.contains { $0.hasPrefix(reason) }, "\(reason): \(report.err)")
        }
    }

    @Test func statusReportsStartIntervalDrift() throws {
        let fixture = try fixture()
        let spec = try installed(fixture, interval: 120)
        let report = status(fixture, spec)
        #expect(report.exit == .drifted)
        #expect(report.err.contains { $0.hasPrefix("StartInterval 어긋남") })
    }

    @Test func statusHalfOrNotInstalledIsOneAndOutranksDrift() throws {
        let fixture = try fixture()
        let spec = try installed(fixture)
        let half = status(fixture, spec, loaded: false, accountHome: .value("/Users/someone-else"))
        #expect(half.exit == .refused)
        #expect(half.err.first?.hasPrefix("반쯤 설치됨") == true)

        try FileManager.default.removeItem(at: fixture.plistURL)
        let jobOnly = status(fixture, spec, loaded: true)
        #expect(jobOnly.exit == .refused)
        let none = status(fixture, spec, loaded: false)
        #expect(none.exit == .refused)
        #expect(none.err == ["설치 안 됨"])
    }

    @Test func statusUsesThePlistEnvironmentForTheStateRoot() throws {
        let fixture = try fixture()
        let plistState = fixture.home + "/agent-state"
        let spec = try installed(fixture, xdgStateHome: plistState)
        let report = status(fixture, spec, xdgStateHome: fixture.home + "/shell-state")
        #expect(report.exit == .success, "\(report)")
        #expect(report.out.contains("이 plist 토큰의 마지막 실행 줄: \(RunnerFixture.runnerLine(token: spec.token)) "
                                    + "(\(PublishAgentLog.fileName))"))
    }

    @Test func statusPrintsTheLastLineAndTheLastLineOfThePlistToken() throws {
        let fixture = try fixture()
        let spec = try installed(fixture)
        let manual = RunnerFixture.runnerLine(at: RunnerFixture.nowEpoch + 1, token: nil)
        try RunnerFixture.append(["manual summary", manual], to: try fixture.log())
        let report = status(fixture, spec)
        #expect(report.exit == .success)
        #expect(report.out.contains("마지막 실행 줄: \(manual) (\(PublishAgentLog.fileName))"))
        #expect(report.out.contains("이 plist 토큰의 마지막 실행 줄: \(RunnerFixture.runnerLine(token: spec.token)) "
                                    + "(\(PublishAgentLog.fileName))"))
    }

    // MARK: 등록 잠금

    @Test func registerWaitsForTheLockBudgetThenRefusesUnchanged() throws {
        let fixture = try fixture()
        let held = try fixture.holdRegisterLock()
        defer { close(held) }
        let launchctl = FakeLaunchctl(onBootstrap: fixture.standardRun())
        let sleeps = SleepRecorder()
        let report = fixture.registrar(launchctl: launchctl, sleeps: sleeps, lockBudget: .seconds(1)).register()
        #expect(report.exit == .refused)
        #expect(report.err == [Self.unchanged, Self.lockBusy], "\(report)")
        #expect(sleeps.total == .seconds(1))
        #expect(!launchctl.calls.contains { $0.first == "bootout" || $0.first == "bootstrap" })
        #expect(plistBytes(fixture) == nil)
    }

    @Test func registerReleasesTheLockWhenItEnds() throws {
        let fixture = try fixture()
        let first = fixture.registrar(launchctl: FakeLaunchctl(onBootstrap: fixture.standardRun())).register()
        #expect(first.exit == .success, "\(first)")
        let held = try fixture.holdRegisterLock()
        close(held)
    }

    // MARK: ensure

    @Test func ensureRegistersWhenNothingIsInstalled() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl(onBootstrap: fixture.standardRun())
        let outcome = fixture.registrar(launchctl: launchctl).ensure()
        #expect(outcome == .registered)
        #expect(launchctl.calls.contains(["bootstrap", gui(fixture), fixture.plistURL.path]))
        #expect(writtenSpec(fixture)?.programPath == RunnerFixture.programPath)
    }

    @Test func ensureRepinsAnotherExecutable() throws {
        for existing in [true, false] {
            let fixture = try fixture()
            let other = existing ? try fixture.makeProgram("libexec/cc-lane") : fixture.home + "/gone/cc-lane"
            try fixture.writePlist(try fixture.spec(programPath: other, token: RunnerFixture.tokenB))
            try StoreIO.ensureDirectory(at: try fixture.log().directory)
            let launchctl = FakeLaunchctl(serviceLoaded: true, onBootstrap: fixture.standardRun())
            let outcome = fixture.registrar(launchctl: launchctl, token: RunnerFixture.tokenC).ensure()
            #expect(outcome == .registered, "\(existing)")
            #expect(launchctl.calls.contains(["bootout", service(fixture)]), "\(existing)")
            #expect(launchctl.calls.contains(["bootstrap", gui(fixture), fixture.plistURL.path]), "\(existing)")
            #expect(writtenSpec(fixture)?.programPath == RunnerFixture.programPath, "\(existing)")
        }
    }

    @Test func ensureWaitsForTheOldJobToExit() throws {
        let fixture = try fixture()
        let other = try fixture.makeProgram("libexec/cc-lane")
        try fixture.writePlist(try fixture.spec(programPath: other, token: RunnerFixture.tokenB))
        let launchctl = FakeLaunchctl(serviceLoaded: true, terminatingPrints: 3, onBootstrap: fixture.standardRun())
        let sleeps = SleepRecorder()
        let outcome = fixture.registrar(launchctl: launchctl, sleeps: sleeps, token: RunnerFixture.tokenC).ensure()
        #expect(outcome == .registered)
        #expect(sleeps.total == .milliseconds(1500))
        #expect(bootstraps(launchctl) == 1)
        #expect(writtenSpec(fixture)?.programPath == RunnerFixture.programPath)
    }

    @Test func ensureLeavesAMatchingConfigurationWithAStaleEnvelope() throws {
        let fixture = try fixture()
        let spec = try installed(fixture)
        let stale = RunnerFixture.now.addingTimeInterval(181)
        let launchctl = FakeLaunchctl(serviceLoaded: true)
        let registrar = fixture.registrar(launchctl: launchctl, executablePath: spec.programPath,
                                          isExecutable: { access($0, X_OK) == 0 }, clock: stale)
        #expect(registrar.status().exit == .drifted)
        #expect(registrar.ensure() == .current)
        #expect(!launchctl.calls.contains { $0.first == "bootout" || $0.first == "bootstrap" })
        #expect(writtenSpec(fixture)?.token == spec.token)
    }

    @Test func ensureFailsWithoutTouchingAMatchingJobWhenThePrintIsUnanswered() throws {
        let fixture = try fixture()
        let spec = try installed(fixture)
        let before = plistBytes(fixture)
        let launchctl = FakeLaunchctl(serviceLoaded: true, onBootstrap: fixture.standardRun())
        launchctl.script(.printService, exits: [-1, 0])
        let outcome = fixture.registrar(launchctl: launchctl, executablePath: spec.programPath,
                                        isExecutable: { access($0, X_OK) == 0 }).ensure()
        #expect(outcome == .failed(reason: unanswered(fixture), lines: [Self.unchanged, unanswered(fixture)]))
        #expect(launchctl.calls == [["print", service(fixture)]])
        #expect(plistBytes(fixture) == before)
    }

    @Test func ensureFailsWhenThePrintBeforeInstallingIsUnanswered() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl(onBootstrap: fixture.standardRun())
        launchctl.script(.printService, exits: [113, -1])
        let outcome = fixture.registrar(launchctl: launchctl).ensure()
        #expect(outcome == .failed(reason: unanswered(fixture), lines: [Self.unchanged, unanswered(fixture)]))
        #expect(!launchctl.calls.contains { $0.first == "bootout" || $0.first == "bootstrap" })
        #expect(plistBytes(fixture) == nil)
    }

    @Test func ensureFailsWhenHomeDiffersFromTheAccountHome() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl(onBootstrap: fixture.standardRun())
        let outcome = fixture.registrar(launchctl: launchctl, accountHome: { .value("/Users/someone-else") }).ensure()
        guard case .failed(let reason, let lines) = outcome else {
            Issue.record("\(outcome)")
            return
        }
        #expect(reason == "셸의 HOME 이 계정 홈과 다름")
        #expect(lines.first == Self.unchanged)
        #expect(!launchctl.calls.contains { $0.first == "bootout" || $0.first == "bootstrap" })
    }

    @Test func ensureFailsOnAForeignPlist() throws {
        let fixture = try fixture()
        try StoreIO.ensureDirectory(at: fixture.launchAgents)
        let bytes = try PropertyListSerialization.data(fromPropertyList: ["Label": "com.example.other"],
                                                       format: .xml, options: 0)
        try bytes.write(to: fixture.plistURL)
        let launchctl = FakeLaunchctl()
        let outcome = fixture.registrar(launchctl: launchctl).ensure()
        #expect(outcome == .failed(reason: "기존 plist 의 Label 이 우리 것이 아님: \(fixture.plistURL.path)",
                                   lines: [Self.unchanged, "기존 plist 의 Label 이 우리 것이 아님: \(fixture.plistURL.path)"]))
        #expect(plistBytes(fixture) == bytes)
    }

    @Test func ensureSkipsWhileAnotherRegistrationHoldsTheLock() throws {
        let fixture = try fixture()
        let held = try fixture.holdRegisterLock()
        defer { close(held) }
        let launchctl = FakeLaunchctl(onBootstrap: fixture.standardRun())
        let sleeps = SleepRecorder()
        let outcome = fixture.registrar(launchctl: launchctl, sleeps: sleeps, lockBudget: .seconds(30)).ensure()
        #expect(outcome == .skipped)
        #expect(sleeps.total == .zero)
        #expect(launchctl.calls.isEmpty)
        #expect(plistBytes(fixture) == nil)
    }

    @Test func ensureWithoutAFirstRunnerLineIsUnconfirmed() throws {
        let fixture = try fixture()
        let outcome = fixture.registrar(launchctl: FakeLaunchctl()).ensure()
        guard case .registeredUnconfirmed(let reason, let lines) = outcome else {
            Issue.record("\(outcome)")
            return
        }
        #expect(lines.first == Self.retained)
        #expect(reason.hasPrefix("20초 안에 이 등록의 토큰을 단 실행 줄이 없음"))
        #expect(writtenSpec(fixture) != nil)
    }

    @Test func ensureRegistersWithAnEmptyInventory() throws {
        let fixture = try fixture()
        try fixture.usage.writeInventory([])
        let launchctl = FakeLaunchctl(onBootstrap: fixture.standardRun())
        let outcome = fixture.registrar(launchctl: launchctl).ensure()
        #expect(launchctl.calls.contains(["bootstrap", gui(fixture), fixture.plistURL.path]), "\(outcome)")
        #expect(writtenSpec(fixture) != nil)
        switch outcome {
        case .registered, .registeredUnconfirmed: break
        default: Issue.record("\(outcome)")
        }
    }

    @Test func failureReasonSkipsStatusWordsAndFoldsNewlines() {
        #expect(PublishAgentRegistrar.failureReason([Self.unchanged, "첫\n사유", "둘째"]) == "첫 사유")
        #expect(PublishAgentRegistrar.failureReason([PublishAgentRegistrar.notRegistered, Self.retained, "a\r\nb"])
                == "a b")
        #expect(PublishAgentRegistrar.failureReason([Self.unchanged]) == PublishAgentRegistrar.noReason)
        #expect(PublishAgentRegistrar.failureReason([]) == "사유 없음")
    }
}
