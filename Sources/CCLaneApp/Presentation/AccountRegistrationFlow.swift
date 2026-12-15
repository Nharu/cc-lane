import CCLaneKit
import Foundation
import Observation

/// `claude` 하위 명령 하나의 실행 요청.
struct ClaudeAuthCommand: Equatable, Sendable {
    let executable: String
    let arguments: [String]
    let environment: [String: String]
}

/// 끝난 `claude` 하위 명령의 결과. 띄우지 못했으면 종료 코드는 -1 이고 오류 줄이 그 사유다.
struct ClaudeAuthOutcome: Equatable, Sendable {
    let exitStatus: Int32
    let standardOutput: String
    let standardError: String

    init(exitStatus: Int32, standardOutput: String = "", standardError: String = "") {
        self.exitStatus = exitStatus
        self.standardOutput = standardOutput
        self.standardError = standardError
    }

    /// 오류 단계에 보일 한 줄 — 표준 오류의 첫 줄, 없으면 표준 출력의 첫 줄.
    var firstLine: String? {
        Self.firstLine(of: standardError) ?? Self.firstLine(of: standardOutput)
    }

    static func firstLine(of text: String) -> String? {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }

    /// 출력에 처음 나온 `https://` 주소.
    static func firstURL(in text: String) -> URL? {
        guard let start = text.range(of: "https://") else { return nil }
        let tail = text[start.lowerBound...]
        let end = tail.firstIndex { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "<" || $0 == ">" }
            ?? tail.endIndex
        return URL(string: String(tail[..<end]))
    }

    /// `auth status --json` 의 `loggedIn` 이 참인지. 0 이 아닌 종료나 읽을 수 없는 출력은 거짓이다.
    var reportsLoggedIn: Bool {
        guard exitStatus == 0,
              let object = try? JSONSerialization.jsonObject(with: Data(standardOutput.utf8)) as? [String: Any]
        else { return false }
        return object["loggedIn"] as? Bool == true
    }
}

/// 띄운 로그인 명령을 끝내는 손잡이.
protocol ClaudeAuthCancelling: Sendable {
    func terminate()
}

/// `claude auth` 하위 명령을 띄우는 쪽. 결과와 주소 관찰은 실행기의 아무 큐에서나 부른다.
protocol ClaudeAuthRunning: Sendable {
    /// 로그인 명령을 띄운다. 출력에 `https://` 주소가 보이면 `onURL` 을 한 번 부르고, 끝나면 `completion` 을
    /// 한 번 부른다.
    func login(_ command: ClaudeAuthCommand, onURL: @escaping @Sendable (URL) -> Void,
               completion: @escaping @Sendable (ClaudeAuthOutcome) -> Void) -> any ClaudeAuthCancelling
    /// 상태 조회를 띄운다. 끝나면 `completion` 을 한 번 부른다.
    func status(_ command: ClaudeAuthCommand, completion: @escaping @Sendable (ClaudeAuthOutcome) -> Void)
}

/// 등록 창이 보이는 계정 하나.
struct RegistrationAccount: Equatable, Sendable {
    let id: String
    /// 인벤토리 행의 `config_dir` 축자 문자열.
    let configDir: String
}

/// 오류 단계의 다시 시도 동작.
enum RegistrationRetry: Equatable, Sendable {
    /// 같은 로그인 명령을 클립보드에 넣고 터미널 앱을 연다.
    case terminalLogin
    /// 무인 사용 켜기를 다시 쓴다.
    case enableUnattended
    case none
}

/// 오류 단계의 내용.
struct RegistrationFailure: Equatable, Sendable {
    let title: String?
    let detail: String?
    let retry: RegistrationRetry
}

/// 등록 창의 단계.
enum RegistrationStage: Equatable, Sendable {
    /// 이름을 받는다. 거부 문구가 있으면 칸 아래에 보인다.
    case input(message: String?)
    /// 인벤토리에 더하고 CLI 를 찾는 중.
    case registering(id: String)
    /// 로그인 명령이 끝나기를 기다린다. 주소를 보았으면 다시 열 수 있다.
    case waitingForLogin(RegistrationAccount, loginURL: URL?)
    case enabling(RegistrationAccount)
    case completed(RegistrationAccount)
    case failed(RegistrationAccount, RegistrationFailure)
}

/// 앱 안의 계정 등록 — 인벤토리에 더하고, 그 디렉터리로 로그인을 띄우고, 로그인을 확인하면 무인 사용을 켠다.
///
/// 인벤토리 쓰기는 CLI 와 같은 ``AccountLifecycle`` 함수를 부를 뿐이다. 그 호출은 잠금을 기다리는 동기
/// 호출이라 주입받은 전용 직렬 큐에서 돌리고, 결과는 메인 큐의 콜백으로 돌려받는다. 실행기의 종료 통지도
/// 메인 큐로 옮겨 받는다 — 어느 재개도 협력 풀을 거치지 않는다.
///
/// 자식 프로세스를 쥐므로 앱 델리게이트가 하나만 만들어 쥐고, 창 뷰는 관찰만 한다.
@MainActor
@Observable
final class AccountRegistrationFlow {
    nonisolated static let alreadyRegisteredText = "이미 등록된 계정입니다"
    nonisolated static let loginFailedTitle = "로그인하지 못했습니다"
    nonisolated static let enableFailedTitle = "무인 사용을 켜지 못했습니다"
    nonisolated static let cliMissingText = "Claude Code CLI 를 찾지 못했습니다 — 설치한 뒤 다시 시도하세요"
    /// 입력 단계에 보일 본인 계정 고지. CLI `account add` 와 같은 문면을 그대로 쓴다.
    nonisolated static let ownAccountNotice = OwnAccountConfirmation.noticeLines
    /// 본인 계정 확인 체크 상자의 문구.
    nonisolated static let ownAccountConfirmationText = "본인이 소유한 계정입니다"
    nonisolated static let loginArguments = ["auth", "login", "--claudeai"]
    nonisolated static let statusArguments = ["auth", "status", "--json"]
    /// 로그인 프로세스에 물려주지 않는 변수. 델리게이트가 기동 때 지우는 두 값과 같다.
    nonisolated static let strippedEnvironmentKeys = ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT"]

    private(set) var stage: RegistrationStage = .input(message: nil)

    @ObservationIgnored private let lifecycle: AccountLifecycle
    @ObservationIgnored private let queue: DispatchQueue
    @ObservationIgnored private let locator: ClaudeCLILocator
    @ObservationIgnored private let runner: any ClaudeAuthRunning
    @ObservationIgnored private let baseEnvironment: [String: String]
    @ObservationIgnored private let openTerminal: @MainActor (String) -> Void
    /// 무인 사용을 켠 직후 흐름 전용 큐에서 한 번 부른다 — 상주 발행기에 즉시 발행을 요청한다.
    @ObservationIgnored private let requestPublish: @Sendable () -> Void
    /// 등록이 끝난 직후 메인에서 한 번 부른다. 델리게이트가 카드의 후속 확인을 건다.
    @ObservationIgnored var onCompleted: (@MainActor (RegistrationAccount) -> Void)?
    /// 시도마다 오른다. 취소된 시도의 늦은 콜백을 버리는 데 쓴다.
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var loginHandle: (any ClaudeAuthCancelling)?
    @ObservationIgnored private var claudePath: String?

    init(lifecycle: AccountLifecycle, queue: DispatchQueue, locator: ClaudeCLILocator,
         runner: any ClaudeAuthRunning, baseEnvironment: [String: String],
         openTerminal: @escaping @MainActor (String) -> Void,
         requestPublish: @escaping @Sendable () -> Void) {
        self.lifecycle = lifecycle
        self.queue = queue
        self.locator = locator
        self.runner = runner
        self.baseEnvironment = baseEnvironment
        self.openTerminal = openTerminal
        self.requestPublish = requestPublish
    }

    /// 입력 단계 칸 아래에 보일 디렉터리 — 홈은 `~` 로 줄인다.
    func previewPath(for name: String) -> String {
        displayPath(lifecycle.environment.configDirPrefix + name)
    }

    func displayPath(_ configDir: String) -> String {
        let home = lifecycle.environment.home
        guard configDir.hasPrefix(home + "/") else { return configDir }
        return "~" + configDir.dropFirst(home.count)
    }

    // MARK: - 동작

    /// 「등록하고 로그인」. 입력 단계에서만 받고, 본인 소유 계정이라는 확인이 없으면 인벤토리에 손대지 않은 채
    /// 입력 단계에 머문다. 확인은 기록하지 않는다 — 창을 새로 열 때마다 다시 받는다.
    func register(name: String, ownAccountConfirmed: Bool) {
        guard case .input = stage, ownAccountConfirmed else { return }
        attempt += 1
        let token = attempt
        stage = .registering(id: name)
        let lifecycle = lifecycle
        let locator = locator
        queue.async { [weak self] in
            let preparation = Self.prepare(id: name, lifecycle: lifecycle, locator: locator)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.prepared(preparation, token: token) }
            }
        }
    }

    /// 진행 중인 로그인 프로세스를 끝내고 입력 단계로 돌아간다. 인벤토리 행은 그대로 남는다.
    func cancel() {
        attempt += 1
        loginHandle?.terminate()
        loginHandle = nil
        claudePath = nil
        stage = .input(message: nil)
    }

    /// 입력 단계의 거부 문구를 지운다. 이름을 고치면 부른다.
    func clearMessage() {
        if case .input(let message) = stage, message != nil { stage = .input(message: nil) }
    }

    /// 오류 단계의 다시 시도.
    func retry() {
        guard case .failed(let account, let failure) = stage else { return }
        switch failure.retry {
        case .enableUnattended:
            enable(account, token: attempt)
        case .terminalLogin:
            guard let claudePath else { return }
            openTerminal(Self.terminalCommand(configDir: account.configDir, claude: claudePath))
        case .none:
            return
        }
    }

    // MARK: - 단계

    enum Preparation: Sendable {
        case rejected(String)
        case alreadyRegistered
        case ready(RegistrationAccount, claude: String?)
    }

    /// 같은 id 의 행을 찾고, 없으면 더한 뒤 CLI 를 찾는다. 전용 큐에서 부른다.
    nonisolated static func prepare(id: String, lifecycle: AccountLifecycle,
                                    locator: ClaudeCLILocator) -> Preparation {
        let existing: InventoryAccount?
        do throws(InventoryError) {
            existing = try lifecycle.list().accounts.first {
                Array($0.id.unicodeScalars) == Array(id.unicodeScalars)
            }
        } catch {
            return .rejected(rejectionText(for: error))
        }
        let account: InventoryAccount
        if let existing {
            guard existing.unattended == .disabled else { return .alreadyRegistered }
            account = existing
        } else {
            do throws(InventoryError) {
                account = try lifecycle.add(AccountAddRequest(id: id)).account
            } catch {
                return .rejected(rejectionText(for: error))
            }
        }
        return .ready(RegistrationAccount(id: account.id, configDir: account.configDir), claude: locator.locate())
    }

    private func prepared(_ preparation: Preparation, token: Int) {
        guard token == attempt else { return }
        switch preparation {
        case .rejected(let message):
            stage = .input(message: message)
        case .alreadyRegistered:
            stage = .input(message: Self.alreadyRegisteredText)
        case .ready(let account, nil):
            stage = .failed(account, RegistrationFailure(title: nil, detail: Self.cliMissingText, retry: .none))
        case .ready(let account, let claude?):
            startLogin(account, claude: claude, token: token)
        }
    }

    private func startLogin(_ account: RegistrationAccount, claude: String, token: Int) {
        claudePath = claude
        stage = .waitingForLogin(account, loginURL: nil)
        let command = self.command(claude: claude, arguments: Self.loginArguments, configDir: account.configDir)
        loginHandle = runner.login(command, onURL: { [weak self] url in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.sawLoginURL(url, token: token) }
            }
        }, completion: { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.loginFinished(outcome, account: account, token: token) }
            }
        })
    }

    private func sawLoginURL(_ url: URL, token: Int) {
        guard token == attempt, case .waitingForLogin(let account, nil) = stage else { return }
        stage = .waitingForLogin(account, loginURL: url)
    }

    private func loginFinished(_ outcome: ClaudeAuthOutcome, account: RegistrationAccount, token: Int) {
        guard token == attempt else { return }
        loginHandle = nil
        guard outcome.exitStatus == 0 else {
            stage = .failed(account, RegistrationFailure(title: Self.loginFailedTitle, detail: outcome.firstLine,
                                                         retry: .terminalLogin))
            return
        }
        guard let claudePath else { return }
        let command = self.command(claude: claudePath, arguments: Self.statusArguments, configDir: account.configDir)
        runner.status(command) { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.statusFinished(outcome, account: account, token: token) }
            }
        }
    }

    private func statusFinished(_ outcome: ClaudeAuthOutcome, account: RegistrationAccount, token: Int) {
        guard token == attempt else { return }
        guard outcome.reportsLoggedIn else {
            stage = .failed(account, RegistrationFailure(title: Self.loginFailedTitle, detail: nil, retry: .none))
            return
        }
        enable(account, token: token)
    }

    private func enable(_ account: RegistrationAccount, token: Int) {
        stage = .enabling(account)
        let lifecycle = lifecycle
        let requestPublish = requestPublish
        queue.async { [weak self] in
            let result: Result<InventoryAccount, InventoryError>
            do throws(InventoryError) {
                result = .success(try lifecycle.set(id: account.id, unattended: .enabled))
                requestPublish()
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.enabled(result, account: account, token: token) }
            }
        }
    }

    private func enabled(_ result: Result<InventoryAccount, InventoryError>, account: RegistrationAccount,
                         token: Int) {
        guard token == attempt else { return }
        switch result {
        case .success:
            stage = .completed(account)
            onCompleted?(account)
        case .failure(let error):
            stage = .failed(account, RegistrationFailure(title: Self.enableFailedTitle,
                                                         detail: Self.rejectionText(for: error),
                                                         retry: .enableUnattended))
        }
    }

    // MARK: - 명령과 문구

    private func command(claude: String, arguments: [String], configDir: String) -> ClaudeAuthCommand {
        var environment = baseEnvironment
        for key in Self.strippedEnvironmentKeys { environment[key] = nil }
        // 축자로 넣는다 — 끝 슬래시 하나가 키체인 슬롯 이름을 바꾼다.
        environment["CLAUDE_CONFIG_DIR"] = configDir
        return ClaudeAuthCommand(executable: claude, arguments: arguments, environment: environment)
    }

    /// 터미널에 붙여 넣을 로그인 명령.
    nonisolated static func terminalCommand(configDir: String, claude: String) -> String {
        "CLAUDE_CONFIG_DIR=" + shellQuoted(configDir) + " " + shellQuoted(claude) + " "
            + loginArguments.joined(separator: " ")
    }

    nonisolated static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 인벤토리 거부를 앱 쪽 한국어 문구로 옮긴다. 계정 id 규칙은 여기서 다시 쓰지 않는다.
    nonisolated static func rejectionText(for error: InventoryError) -> String {
        switch error {
        case .invalidAccountID:
            return "영문·숫자·- 만 쓸 수 있고 shared·cc 는 쓸 수 없습니다"
        case .wouldViolate(let violations):
            let reasons = Set(violations.map(\.reason))
            if reasons.contains(.idDuplicate) || reasons.contains(.configDirDuplicate) {
                return "같은 이름이나 같은 디렉터리의 계정이 이미 있습니다"
            }
            if reasons.contains(.idCharset) {
                return "영문·숫자·- 만 쓸 수 있습니다"
            }
            return otherText(violations.first?.reason.rawValue ?? "would-violate")
        case .lockTimedOut:
            return "다른 cc-lane 작업이 계정 목록을 쓰고 있습니다 — 잠시 뒤 다시 시도하세요"
        case .provisionFailed:
            return "계정 디렉터리를 만들지 못했습니다 — 계정 목록은 바뀌지 않았습니다"
        default:
            return otherText(reasonToken(error))
        }
    }

    private nonisolated static func otherText(_ token: String) -> String {
        "계정을 등록하지 못했습니다(\(token))"
    }

    private nonisolated static func reasonToken(_ error: InventoryError) -> String {
        switch error {
        case .unreadable: return "unreadable"
        case .invalid(_, let violations): return violations.first?.reason.rawValue ?? "invalid"
        case .wouldViolate: return "would-violate"
        case .lockTimedOut: return "lock-timed-out"
        case .lockFailed: return "lock-failed"
        case .store: return "store"
        case .directoryUnavailable: return "directory-unavailable"
        case .unknownAccount: return "unknown-account"
        case .invalidAccountID: return "invalid-account-id"
        case .configDirNotADirectory: return "config-dir-not-a-directory"
        case .provisionFailed: return "provision-failed"
        case .nothingToSet: return "nothing-to-set"
        case .retireReserved: return "retire-reserved"
        case .retireNotDraining: return "retire-not-draining"
        case .retireLiveLease: return "retire-live-lease"
        case .retireLiveRunnerLease: return "retire-live-runner-lease"
        case .retireUndecidable: return "retire-undecidable"
        }
    }
}
