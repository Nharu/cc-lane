import Testing
import Foundation
import os
@testable import CCLaneKit

/// 앱 등록 흐름 — 임시 홈의 실제 인벤토리와, 종료 시점과 결과를 시험이 정하는 가짜 실행기로 잰다.
///
/// 흐름의 결과는 메인 큐 콜백으로 돌아오므로 본문은 메인 액터에서 돌고, 단계 관찰은 `OffPool.pause` 간격의
/// 유계 폴링이다. 흐름의 단계는 메인 액터 값이라 `OutcomeSink` 가 받는 변형 결과가 아니다.
@MainActor
@Suite(.offPool) struct AccountRegistrationFlowTests {
    private let trash = FixtureTrash()

    /// 단계가 바뀌기를 기다리는 상한. 잠금 기한(5초)을 지나는 시험도 이 안에 끝난다.
    private static let stageLimit: Duration = .seconds(20)

    // MARK: - 가짜 실행기

    private final class FakeRunner: ClaudeAuthRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var loginCommands: [ClaudeAuthCommand] = []
        private var statusCommands: [ClaudeAuthCommand] = []
        private var terminateCount = 0
        private var pendingLogin: (@Sendable (ClaudeAuthOutcome) -> Void)?
        private var pendingURL: (@Sendable (URL) -> Void)?
        private let statusOutcome: ClaudeAuthOutcome

        init(statusOutcome: ClaudeAuthOutcome = FakeRunner.loggedIn(true)) {
            self.statusOutcome = statusOutcome
        }

        static func loggedIn(_ value: Bool) -> ClaudeAuthOutcome {
            ClaudeAuthOutcome(exitStatus: 0, standardOutput: "{\"loggedIn\": \(value), \"authMethod\": \"claude.ai\"}\n")
        }

        private struct Handle: ClaudeAuthCancelling {
            let runner: FakeRunner
            func terminate() { runner.lock.withLock { runner.terminateCount += 1 } }
        }

        func login(_ command: ClaudeAuthCommand, onURL: @escaping @Sendable (URL) -> Void,
                   completion: @escaping @Sendable (ClaudeAuthOutcome) -> Void) -> any ClaudeAuthCancelling {
            lock.withLock {
                loginCommands.append(command)
                pendingLogin = completion
                pendingURL = onURL
            }
            return Handle(runner: self)
        }

        func status(_ command: ClaudeAuthCommand, completion: @escaping @Sendable (ClaudeAuthOutcome) -> Void) {
            lock.withLock { statusCommands.append(command) }
            completion(statusOutcome)
        }

        func finishLogin(_ outcome: ClaudeAuthOutcome) {
            let completion = lock.withLock {
                let completion = pendingLogin
                pendingLogin = nil
                return completion
            }
            completion?(outcome)
        }

        func showURL(_ url: URL) {
            let report = lock.withLock { pendingURL }
            report?(url)
        }

        var logins: [ClaudeAuthCommand] { lock.withLock { loginCommands } }
        var statuses: [ClaudeAuthCommand] { lock.withLock { statusCommands } }
        var terminations: Int { lock.withLock { terminateCount } }
    }

    // MARK: - 조립

    private nonisolated static let claudePath = "/Users/fixture/.local/bin/claude"

    private static let appEnvironment = ["PATH": "/usr/bin:/bin", "CLAUDECODE": "1",
                                         "CLAUDE_CODE_ENTRYPOINT": "cli", "LANG": "ko_KR.UTF-8"]

    private func flow(_ fixture: InventoryFixture, runner: FakeRunner, cliFound: Bool = true,
                      requests: PublishRequests = PublishRequests(),
                      terminal: @escaping @MainActor (String) -> Void = { _ in }) -> AccountRegistrationFlow {
        // 고정 후보는 모두 없고, 셸 질의가 찾았는지를 정한다.
        let locator = ClaudeCLILocator(home: fixture.home, isExecutableFile: { cliFound && $0 == Self.claudePath },
                                       loginShellQuery: { cliFound ? Self.claudePath : nil })
        return AccountRegistrationFlow(
            lifecycle: fixture.lifecycle(), queue: DispatchQueue(label: "cc-lane.test.account-registration"),
            locator: locator, runner: runner, baseEnvironment: Self.appEnvironment, openTerminal: terminal,
            requestPublish: { requests.record() })
    }

    /// 즉시 발행 요청을 센다. 흐름 전용 큐에서 불린다.
    private final class PublishRequests: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: 0)
        func record() { state.withLock { $0 += 1 } }
        var count: Int { state.withLock { $0 } }
    }

    /// 완료 통지를 받은 계정.
    @MainActor private final class Completions {
        var accounts: [RegistrationAccount] = []
    }

    /// 터미널 대체 훅이 받은 명령.
    @MainActor private final class Pasted {
        var commands: [String] = []
    }

    /// 조건이 참이 되기를 상한까지 기다린다.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + Self.stageLimit
        while !condition() {
            if ContinuousClock.now >= deadline { return false }
            await OffPool.pause(.milliseconds(10))
        }
        return true
    }

    private func isWaiting(_ flow: AccountRegistrationFlow) -> Bool {
        if case .waitingForLogin = flow.stage { return true }
        return false
    }

    private func failure(_ flow: AccountRegistrationFlow) -> RegistrationFailure? {
        if case .failed(_, let failure) = flow.stage { return failure }
        return nil
    }

    private func row(_ fixture: InventoryFixture, _ id: String) throws -> InventoryAccount? {
        try fixture.lifecycle().list().accounts.first { $0.id == id }
    }

    /// 이름으로 시작해 로그인 대기에 닿을 때까지.
    private func startLogin(_ flow: AccountRegistrationFlow, _ name: String) async throws {
        flow.register(name: name, ownAccountConfirmed: true)
        try #require(await eventually { isWaiting(flow) }, "로그인 대기에 닿지 않았다: \(flow.stage)")
    }

    // MARK: - 시험

    @Test func registersLogsInAndEnablesUnattendedUse() async throws {
        let fixture = try InventoryFixture(trash: trash)
        let runner = FakeRunner()
        let requests = PublishRequests()
        let completions = Completions()
        let flow = flow(fixture, runner: runner, requests: requests)
        flow.onCompleted = { completions.accounts.append($0) }
        try await startLogin(flow, "work2")

        let added = try #require(try row(fixture, "work2"))
        #expect(added.unattended == .disabled)
        #expect(added.configDir == fixture.accountDirectory("work2"))
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: added.configDir, isDirectory: &isDirectory)
                    && isDirectory.boolValue)

        let url = try #require(URL(string: "https://claude.ai/oauth/authorize?code=true"))
        runner.showURL(url)
        #expect(await eventually { flow.stage == .waitingForLogin(
            RegistrationAccount(id: "work2", configDir: added.configDir), loginURL: url) })

        runner.finishLogin(ClaudeAuthOutcome(exitStatus: 0, standardOutput: "Login successful.\n"))
        #expect(await eventually {
            flow.stage == .completed(RegistrationAccount(id: "work2", configDir: added.configDir))
        }, "\(flow.stage)")
        #expect(try row(fixture, "work2")?.unattended == .enabled)
        // 무인 사용을 켠 뒤 즉시 발행을 한 번 요청하고, 완료를 한 번 알린다.
        #expect(requests.count == 1)
        #expect(completions.accounts == [RegistrationAccount(id: "work2", configDir: added.configDir)])
        #expect(runner.statuses.map(\.arguments) == [["auth", "status", "--json"]])
        #expect(runner.statuses.first?.environment["CLAUDE_CONFIG_DIR"] == added.configDir)
    }

    @Test func loggedOutStatusLeavesTheRowDisabled() async throws {
        let fixture = try InventoryFixture(trash: trash)
        let runner = FakeRunner(statusOutcome: FakeRunner.loggedIn(false))
        let flow = flow(fixture, runner: runner)
        try await startLogin(flow, "work2")

        runner.finishLogin(ClaudeAuthOutcome(exitStatus: 0))
        let failed = await eventually { failure(flow) != nil }
        #expect(failed, "\(flow.stage)")
        #expect(failure(flow) == RegistrationFailure(title: "로그인하지 못했습니다", detail: nil, retry: .none))
        #expect(runner.statuses.count == 1)
        #expect(try row(fixture, "work2")?.unattended == .disabled)
    }

    @Test func failedLoginOffersTheTerminalFallback() async throws {
        let fixture = try InventoryFixture(trash: trash)
        let runner = FakeRunner()
        let pasted = Pasted()
        let flow = flow(fixture, runner: runner) { pasted.commands.append($0) }
        try await startLogin(flow, "work2")

        runner.finishLogin(ClaudeAuthOutcome(exitStatus: 1, standardOutput: "Opening browser\n",
                                             standardError: "\nError: OAuth authorization timed out\nmore\n"))
        #expect(await eventually { failure(flow) != nil }, "\(flow.stage)")
        #expect(failure(flow) == RegistrationFailure(title: "로그인하지 못했습니다",
                                                     detail: "Error: OAuth authorization timed out",
                                                     retry: .terminalLogin))
        #expect(runner.statuses.isEmpty)
        #expect(try row(fixture, "work2")?.unattended == .disabled)

        flow.retry()
        let configDir = fixture.accountDirectory("work2")
        #expect(pasted.commands == ["CLAUDE_CONFIG_DIR='\(configDir)' '\(Self.claudePath)' auth login --claudeai"])
    }

    @Test func cancelEndsTheLoginAndKeepsTheRow() async throws {
        let fixture = try InventoryFixture(trash: trash)
        let runner = FakeRunner()
        let flow = flow(fixture, runner: runner)
        try await startLogin(flow, "work2")

        flow.cancel()
        #expect(runner.terminations == 1)
        #expect(flow.stage == .input(message: nil))
        // 끝난 프로세스의 늦은 종료 통지는 단계를 움직이지 않는다.
        runner.finishLogin(ClaudeAuthOutcome(exitStatus: 0))
        await OffPool.pause(.milliseconds(100))
        #expect(flow.stage == .input(message: nil))
        #expect(runner.statuses.isEmpty)
        #expect(try row(fixture, "work2")?.unattended == .disabled)
    }

    @Test func rejectedNamesStayOnInputAndLeaveTheInventoryUntouched() async throws {
        let fixture = try InventoryFixture(trash: trash)
        try fixture.write(InventoryFixture.document([InventoryFixture.account("work", fixture.accountDirectory("work"))]))
        let before = try fixture.bytes()
        let runner = FakeRunner()
        let flow = flow(fixture, runner: runner)
        // 거부는 인벤토리가 정한다 — 예약 이름은 디렉터리 예약 위반, 빗금은 문자 위반, 빈 이름은 id 위반이다.
        // 앱은 그 거부를 문구표로 옮길 뿐이다.
        for (name, message) in [
            ("cc", "계정을 등록하지 못했습니다(\(InventoryReason.configDirReserved.rawValue))"),
            ("shared", "계정을 등록하지 못했습니다(\(InventoryReason.configDirReserved.rawValue))"),
            ("a/b", "영문·숫자·- 만 쓸 수 있습니다"),
            ("", "계정을 등록하지 못했습니다(id)"),
        ] {
            flow.register(name: name, ownAccountConfirmed: true)
            #expect(await eventually {
                if case .input(let message?) = flow.stage { return !message.isEmpty }
                return false
            }, "\(name): \(flow.stage)")
            #expect(flow.stage == .input(message: message), "\(name)")
            #expect(try fixture.bytes() == before, "\(name)")
            flow.clearMessage()
        }
        #expect(runner.logins.isEmpty)
    }

    @Test func rejectionTextFollowsTheTable() {
        let text = AccountRegistrationFlow.rejectionText
        #expect(text(.invalidAccountID("cc")) == "영문·숫자·- 만 쓸 수 있고 shared·cc 는 쓸 수 없습니다")
        #expect(text(.wouldViolate([InventoryViolation(reason: .idDuplicate, account: "work")]))
                    == "같은 이름이나 같은 디렉터리의 계정이 이미 있습니다")
        #expect(text(.wouldViolate([InventoryViolation(reason: .configDirDuplicate, account: "work")]))
                    == "같은 이름이나 같은 디렉터리의 계정이 이미 있습니다")
        #expect(text(.wouldViolate([InventoryViolation(reason: .idCharset, account: "a b")]))
                    == "영문·숫자·- 만 쓸 수 있습니다")
        #expect(text(.lockTimedOut(path: "/x"))
                    == "다른 cc-lane 작업이 계정 목록을 쓰고 있습니다 — 잠시 뒤 다시 시도하세요")
        #expect(text(.provisionFailed(path: "/x", reason: "eacces"))
                    == "계정 디렉터리를 만들지 못했습니다 — 계정 목록은 바뀌지 않았습니다")
        #expect(text(.unknownAccount("x")) == "계정을 등록하지 못했습니다(unknown-account)")
        #expect(text(.wouldViolate([InventoryViolation(reason: .configDirReserved, account: "x")]))
                    == "계정을 등록하지 못했습니다(\(InventoryReason.configDirReserved.rawValue))")
    }

    @Test func existingRowsAreReusedOrRefused() async throws {
        let fixture = try InventoryFixture(trash: trash)
        let disabledDir = fixture.accountDirectory("spare")
        let enabledDir = fixture.accountDirectory("work")
        try FileManager.default.createDirectory(atPath: disabledDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: enabledDir, withIntermediateDirectories: true)
        try fixture.write(InventoryFixture.document([
            InventoryFixture.account("spare", disabledDir),
            InventoryFixture.account("work", enabledDir, unattended: "enabled"),
        ]))
        let runner = FakeRunner()
        let flow = flow(fixture, runner: runner)

        try await startLogin(flow, "spare")
        #expect(try fixture.lifecycle().list().accounts.count == 2)
        #expect(runner.logins.count == 1)
        #expect(runner.logins.first?.environment["CLAUDE_CONFIG_DIR"] == disabledDir)
        flow.cancel()

        flow.register(name: "work", ownAccountConfirmed: true)
        #expect(await eventually { flow.stage == .input(message: "이미 등록된 계정입니다") }, "\(flow.stage)")
        #expect(runner.logins.count == 1)
        #expect(try fixture.lifecycle().list().accounts.count == 2)
    }

    @Test func loginProcessGetsTheVerbatimConfigDirAndACleanEnvironment() async throws {
        let fixture = try InventoryFixture(trash: trash)
        let runner = FakeRunner()
        let flow = flow(fixture, runner: runner)
        try await startLogin(flow, "work2")

        let command = try #require(runner.logins.first)
        let configDir = try #require(try row(fixture, "work2")).configDir
        #expect(Array((command.environment["CLAUDE_CONFIG_DIR"] ?? "").utf8) == Array(configDir.utf8))
        #expect(command.environment["CLAUDECODE"] == nil)
        #expect(command.environment["CLAUDE_CODE_ENTRYPOINT"] == nil)
        #expect(command.environment["PATH"] == "/usr/bin:/bin")
        #expect(command.arguments == ["auth", "login", "--claudeai"])
        #expect(command.executable == Self.claudePath)
        flow.cancel()
    }

    @Test func enableFailureUnderAHeldLockCanBeRetried() async throws {
        let fixture = try InventoryFixture(trash: trash)
        let runner = FakeRunner()
        let requests = PublishRequests()
        let completions = Completions()
        let flow = flow(fixture, runner: runner, requests: requests)
        flow.onCompleted = { completions.accounts.append($0) }
        try await startLogin(flow, "work2")

        let lockPath = InventoryStore(file: fixture.inventory, prefix: fixture.prefix).lockFile.path
        let holder = try await OffPool.run { @Sendable () -> Int32 in
            let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { return -1 }
            return fd
        }
        try #require(holder >= 0)
        var released = false
        defer { if !released { close(holder) } }

        runner.finishLogin(ClaudeAuthOutcome(exitStatus: 0))
        #expect(await eventually { failure(flow) != nil }, "\(flow.stage)")
        #expect(failure(flow) == RegistrationFailure(
            title: "무인 사용을 켜지 못했습니다",
            detail: "다른 cc-lane 작업이 계정 목록을 쓰고 있습니다 — 잠시 뒤 다시 시도하세요",
            retry: .enableUnattended))
        #expect(try row(fixture, "work2")?.unattended == .disabled)
        // 켜지 못한 시도는 요청도 통지도 하지 않는다.
        #expect(requests.count == 0)
        #expect(completions.accounts.isEmpty)

        close(holder)
        released = true
        flow.retry()
        let configDir = fixture.accountDirectory("work2")
        #expect(await eventually {
            flow.stage == .completed(RegistrationAccount(id: "work2", configDir: configDir))
        }, "\(flow.stage)")
        #expect(try row(fixture, "work2")?.unattended == .enabled)
        #expect(requests.count == 1)
        #expect(completions.accounts.map(\.id) == ["work2"])
    }

    @Test func missingCLILeavesTheRowDisabledWithInstallGuidance() async throws {
        let fixture = try InventoryFixture(trash: trash)
        let runner = FakeRunner()
        let flow = flow(fixture, runner: runner, cliFound: false)
        flow.register(name: "work2", ownAccountConfirmed: true)

        #expect(await eventually { failure(flow) != nil }, "\(flow.stage)")
        #expect(failure(flow) == RegistrationFailure(
            title: nil, detail: "Claude Code CLI 를 찾지 못했습니다 — 설치한 뒤 다시 시도하세요", retry: .none))
        #expect(try row(fixture, "work2")?.unattended == .disabled)
        #expect(runner.logins.isEmpty)
    }

    // MARK: - 본인 계정 확인

    /// 확인 없이 등록에 들어가면 인벤토리를 건드리지 않고 입력 단계에 머문다.
    @Test func registeringWithoutOwnAccountConfirmationAddsNothing() async throws {
        let fixture = try InventoryFixture(trash: trash)
        try fixture.write(InventoryFixture.document([InventoryFixture.account("work", fixture.accountDirectory("work"))]))
        let before = try fixture.bytes()
        let runner = FakeRunner()
        let flow = flow(fixture, runner: runner)

        flow.register(name: "work2", ownAccountConfirmed: false)
        #expect(flow.stage == .input(message: nil))
        await OffPool.pause(.milliseconds(100))
        #expect(flow.stage == .input(message: nil))
        #expect(try fixture.bytes() == before)
        #expect(try row(fixture, "work2") == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.accountDirectory("work2")))
        #expect(runner.logins.isEmpty)

        // 확인이 매번 새로 필요하다 — 같은 흐름에서 확인과 함께 들어가면 그때 등록한다.
        try await startLogin(flow, "work2")
        #expect(try row(fixture, "work2") != nil)
        flow.cancel()
    }

    /// 앱은 따로 문자열을 두지 않고 CLI 와 같은 고지 문면을 낸다.
    @Test func ownAccountNoticeIsTheSharedText() {
        #expect(AccountRegistrationFlow.ownAccountNotice == OwnAccountConfirmation.noticeLines)
        #expect(!AccountRegistrationFlow.ownAccountNotice.isEmpty)
    }
}
