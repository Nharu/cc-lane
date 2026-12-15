import CCLaneKit
import Foundation

/// 종료 코드.
enum ExitCode: Int32 {
    /// 성공, 또는 `check` 가 깨끗함.
    case success = 0
    /// 거부·인벤토리 깨짐·불변식 위반.
    case refused = 1
    case usage = 2
    /// `check` 에서 인벤토리는 유효하나 드리프트한 계정이 있다. 라우터가 그 계정만 빼고 가므로 밤을
    /// 멈추지 않는 부류라 1 과 가른다.
    case drifted = 3
    /// `usage publish` 에서 트래커 판독이 `parse-error` 다. 모든 창을 `null` 로 한 파일은 썼다 — 트래커는
    /// 도는데 우리가 읽지 못하는 결함이라 사람이 들여다봐야 한다. 라우터 엔진이 쓰는 종료 코드 4 와는
    /// 다른 뜻이다.
    case trackerDefect = 4
    /// `lease acquire`·`run` 에서 지금은 줄 계정이 없다. 다시 해 볼 수 있다(`sysexits.h` 의 `EX_TEMPFAIL`).
    case tempFail = 75
    /// `run` 이 exec 전에 거부했거나 사용법이 틀렸다.
    case runRefused = 125
    /// `run` 의 명령을 실행할 수 없다.
    case cannotExecute = 126
    /// `run` 의 명령을 찾을 수 없다.
    case commandNotFound = 127
}

enum Console {
    static func out(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    static func err(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}

/// `cc-lane account …` 의 분해와 실행.
enum AccountCommands {
    static let usage = """
        사용법:
          cc-lane account add <id> [--config-dir <경로>] [--label <이름>] [--interactive-reserved]
                                   [--unattended enabled|draining|disabled] [--publish-only]
                                   [--five-hour-limit auto|unlimited|limited] [--own-account]
          cc-lane account list
          cc-lane account check
          cc-lane account set <id> [--unattended enabled|draining|disabled]
                                   [--interactive-reserved true|false] [--label <이름>]
                                   [--interactive-lending auto|off] [--publish-only true|false]
                                   [--five-hour-limit auto|unlimited|limited]
          cc-lane account retire <id>
          cc-lane usage publish [--tracker-plist <절대 경로>]
          cc-lane usage w7-report
          cc-lane usage pass-trace [<리셋권 id>]
          cc-lane usage backfill-resets [--dry-run]
          cc-lane usage help
          cc-lane --version

        add 는 등록할 때마다 본인 소유 계정만 등록할 수 있다는 고지를 보이고 확인을 받는다 — 표준 입력이 터미널이면
        yes 입력을, 터미널이 아니면 --own-account 를 받는다. 둘 다 없으면 cc-lane: 거부: own_account_unconfirmed
        로 끝나고 등록하지 않는다. 이 확인은 기록하지 않으므로 다음 등록에서도 다시 묻는다.
        add 는 --config-dir 가 없으면 $HOME/.claude-<id> 를 만들고 공유 링크를 준비한다. 새 계정의
        unattended 기본값은 disabled 다 — 사람이 그 디렉터리 안에서 로그인한 뒤 set 으로 enabled 로 올린다.
        사람의 대화형 디렉터리 $HOME/.claude-cc 는 --config-dir 와 --interactive-reserved 로만 올린다.
        set --interactive-lending auto 는 대화형 예약 계정의 남는 한도를 cc-cmds 런에 빌려주는 것을 허용하고,
        예약이 아닌 계정에는 거부된다. 대여는 cc-cmds 런에만 가고 cc-lane run·lease 로 받은 실행에는 가지 않는다.
        손으로 고친 잘못된 값은 --interactive-lending off 로 지운다.
        --publish-only 는 같은 계정(cc)으로 로그인한 두 번째 디렉터리를 발행 전용 행으로 올린다. 발행 전용
        행은 예약이 아니고 무인 사용이 꺼져 있어야 하며, 그 행에 예약·무인 사용·대여 auto 를 거는 변경은
        거부된다. 퇴역하려면 set --publish-only false 로 먼저 끈다.
        --five-hour-limit 는 계정의 5시간 한도를 사람이 정한다. unlimited 는 한도 없음, limited 는 한도 있음,
        auto 는 usage publish 의 자동 판정을 따른다(키가 없을 때와 같다). 손으로 고친 잘못된 값은
        set --five-hour-limit auto 로 고친다.
        retire 는 draining 계정만 받고, 인벤토리 항목만 뺀다. 디렉터리와 키체인 슬롯은 draining 전에
        시작한 자동 운행 런이 모두 끝난 뒤에 사람이 치운다.
        usage publish 는 트래커 plist 를 한 번 읽어 인벤토리 계정마다 사용량 창을 usage.json 에 쓴다.
        usage w7-report 는 주간 리셋마다 남긴 대조 행을 보이고 몇 번 중 몇 번이 W7 이상이었는지 요약한다.
        리셋 주간의 6시간 이상 구간 소진이 시작 줄의 ρ7 을 넘었는지도 요약한다. 구간 수·초과 수는 서로
        겹치는 시작 줄의 수이고, 초과 구간이 판정 가능한 구간의 10% 를 넘으면 그 행은 「아니오」다.
        usage pass-trace 는 리셋권의 사용 표시 시각, 사용률이 처음 낮아진 발행, 그 그룹의 첫 GRANT 를 짝지어
        보인다. 두 명령은 읽기만 하고, 리셋권 기록이 깨졌으면 종료 코드 1 이다.
        cc-cmds 상태 디렉터리가 없으면 라우터 관측에서 오는 W7·ρ7·첫 GRANT 와 라우터 관측 로그 원자료 줄은
        보이지 않는다.
        usage backfill-resets 는 사용량 이력에서 대조 행이 없는 지나간 주간 리셋을 찾아 덧붙이고, --dry-run 은
        쓸 행만 보인다.

        종료 코드: 0 성공 · 1 거부/인벤토리 깨짐/불변식 위반 · 2 사용법 오류 · 3 check 에서 드리프트
                   · 4 usage publish 에서 트래커 판독 결함
        """

    static func run(_ arguments: [String], lifecycle: () throws(InventoryEnvironmentError) -> AccountLifecycle) -> ExitCode {
        guard let subcommand = arguments.first else {
            Console.err(usage)
            return .usage
        }
        let rest = Array(arguments.dropFirst())
        do throws(UsageError) {
            let command = try Command.parse(subcommand, rest)
            if case .help = command {
                Console.out(usage)
                return .success
            }
            let engine: AccountLifecycle
            do throws(InventoryEnvironmentError) {
                engine = try lifecycle()
            } catch {
                Console.err("cc-lane: 환경 오류: \(render(error))")
                return .refused
            }
            return execute(command, engine)
        } catch {
            Console.err("cc-lane: \(error.message)")
            Console.err(usage)
            return .usage
        }
    }

    enum Command {
        case help
        /// `ownAccount` 는 `--own-account` 를 받았는지다.
        case add(AccountAddRequest, ownAccount: Bool)
        case list
        case check
        case set(id: String, unattended: UnattendedState?, interactiveReserved: Bool?, label: String?,
                 interactiveLending: InteractiveLending?, publishOnly: Bool?, fiveHourLimit: FiveHourLimitSetting?)
        case retire(id: String)

        static func parse(_ subcommand: String, _ rest: [String]) throws(UsageError) -> Command {
            switch subcommand {
            case "help", "-h", "--help":
                return .help
            case "add":
                let parsed = try CommandLineParsing.parse(rest, valued: ["--config-dir", "--label", "--unattended",
                                                                         "--five-hour-limit"],
                                                          flags: ["--interactive-reserved", "--publish-only",
                                                                  "--own-account"])
                return .add(AccountAddRequest(
                    id: try parsed.single("<id>"),
                    configDir: parsed.values["--config-dir"],
                    label: parsed.values["--label"],
                    interactiveReserved: parsed.flags.contains("--interactive-reserved"),
                    unattended: try parsed.values["--unattended"].map(state),
                    publishOnly: parsed.flags.contains("--publish-only"),
                    fiveHourLimit: try parsed.values["--five-hour-limit"].map(fiveHourLimit) ?? .auto),
                            ownAccount: parsed.flags.contains("--own-account"))
            case "list":
                try CommandLineParsing.parse(rest, valued: [], flags: []).none()
                return .list
            case "check":
                try CommandLineParsing.parse(rest, valued: [], flags: []).none()
                return .check
            case "set":
                let parsed = try CommandLineParsing.parse(
                    rest, valued: ["--unattended", "--interactive-reserved", "--label", "--interactive-lending",
                                   "--publish-only", "--five-hour-limit"],
                    flags: [])
                let id = try parsed.single("<id>")
                let unattended = try parsed.values["--unattended"].map(state)
                let reserved = try parsed.values["--interactive-reserved"].map(boolean("--interactive-reserved"))
                let label = parsed.values["--label"]
                let lending = try parsed.values["--interactive-lending"].map(lendingMode)
                let publishOnly = try parsed.values["--publish-only"].map(boolean("--publish-only"))
                let limit = try parsed.values["--five-hour-limit"].map(fiveHourLimit)
                guard unattended != nil || reserved != nil || label != nil || lending != nil || publishOnly != nil
                        || limit != nil
                else {
                    throw UsageError(message: "set 에는 --unattended·--interactive-reserved·--label·"
                                     + "--interactive-lending·--publish-only·--five-hour-limit 중 하나 이상이 필요하다")
                }
                return .set(id: id, unattended: unattended, interactiveReserved: reserved, label: label,
                            interactiveLending: lending, publishOnly: publishOnly, fiveHourLimit: limit)
            case "retire":
                let parsed = try CommandLineParsing.parse(rest, valued: [], flags: [])
                return .retire(id: try parsed.single("<id>"))
            default:
                throw UsageError(message: "모르는 하위 명령: account \(subcommand)")
            }
        }

        static func state(_ raw: String) throws(UsageError) -> UnattendedState {
            guard let value = UnattendedState(rawValue: raw) else {
                throw UsageError(message: "--unattended 는 enabled·draining·disabled 중 하나다: \(raw)")
            }
            return value
        }

        /// `true|false` 값을 받는 플래그의 해석기. 오류 문구에 그 플래그 이름을 싣는다.
        static func boolean(_ flag: String) -> (String) throws(UsageError) -> Bool {
            { (raw: String) throws(UsageError) -> Bool in
                switch raw {
                case "true": return true
                case "false": return false
                default: throw UsageError(message: "\(flag) 는 true·false 중 하나다: \(raw)")
                }
            }
        }

        static func lendingMode(_ raw: String) throws(UsageError) -> InteractiveLending {
            guard let value = InteractiveLending(rawValue: raw) else {
                throw UsageError(message: "--interactive-lending 는 auto·off 중 하나다: \(raw)")
            }
            return value
        }

        static func fiveHourLimit(_ raw: String) throws(UsageError) -> FiveHourLimitSetting {
            guard let value = FiveHourLimitSetting(rawValue: raw) else {
                throw UsageError(message: "--five-hour-limit 는 auto·unlimited·limited 중 하나다: \(raw)")
            }
            return value
        }
    }

    /// 상주 로그인 피드에 즉시 발행을 요청한다. 사용량 경로를 풀지 못했거나 쓰지 못하면 조용히 넘어간다 — 요청이
    /// 없어도 다음 정규 틱이 같은 발행을 한다.
    static func requestPublish() {
        let environment = ProcessInfo.processInfo.environment
        guard let usage = try? UsageEnvironment.resolve(home: environment["HOME"],
                                                        xdgConfigHome: environment["XDG_CONFIG_HOME"],
                                                        xdgStateHome: environment["XDG_STATE_HOME"]) else { return }
        try? PublishRequest.request(directory: usage.usageDirectory)
    }

    /// `requestPublish` 는 계정을 더한 뒤와 무인 사용을 켠 뒤에 한 번 불린다. 종료 코드와 출력은 바꾸지 않는다.
    static func execute(_ command: Command, _ engine: AccountLifecycle,
                        requestPublish: () -> Void = AccountCommands.requestPublish) -> ExitCode {
        do throws(InventoryError) {
            switch command {
            case .help:
                Console.out(usage)
                return .success
            case .add(let request, let ownAccount):
                if let refusal = OwnAccountConfirmation.confirm(ConsentPrompt.input(flagGiven: ownAccount)) {
                    Console.err(refusal)
                    return .refused
                }
                let result = try engine.add(request)
                requestPublish()
                Console.out("추가함: \(row(result.account))")
                if let provisioning = result.provisioning {
                    Console.out("디렉터리: \(render(provisioning.status))")
                }
                Console.out("인벤토리: \(engine.environment.inventoryFile.path)")
                for line in AccountGuidance.added(result) { Console.out(line) }
                return .success
            case .list:
                return list(try engine.list())
            case .check:
                return check(engine.check())
            case .set(let id, let unattended, let reserved, let label, let lending, let publishOnly, let limit):
                let account = try engine.set(id: id, unattended: unattended, interactiveReserved: reserved, label: label,
                                             interactiveLending: lending, publishOnly: publishOnly,
                                             fiveHourLimit: limit)
                if unattended == .enabled { requestPublish() }
                Console.out("바꿈: \(row(account))")
                if lending != nil {
                    Console.out("interactive_lending=\(account.interactiveLending.rawValue) "
                                + "등록=\(account.isLendingEnrolled ? "yes" : "no")")
                }
                if lending == .auto {
                    let present = CCCmdsPresence.probe(stateDirectory: engine.environment.ccCmdsStateDirectory)
                    if let note = AccountGuidance.lendingEnrollmentNote(lending: lending,
                                                                        ccCmdsStatePresent: present == .present) {
                        Console.out(note)
                    }
                }
                if publishOnly != nil {
                    Console.out("publish_only=\(account.publishOnly) 발행전용=\(account.isPublishOnly)")
                }
                if limit != nil {
                    Console.out("five_hour_limit=\(account.fiveHourLimit.rawValue) "
                                + "5시간한도=\(fiveHourLimitLabel(account.fiveHourLimit))")
                }
                Console.out("진행 중인 런은 시작 시점의 인벤토리를 그대로 쓴다 — 이 변경은 다음 런부터 적용된다.")
                return .success
            case .retire(let id):
                let result = try engine.retire(id: id)
                for line in AccountGuidance.retired(result) { Console.out(line) }
                return .success
            }
        } catch {
            for line in render(error) { Console.err(line) }
            if case .nothingToSet = error { return .usage }
            return .refused
        }
    }

    static func list(_ listing: InventoryListing) -> ExitCode {
        guard listing.present else {
            Console.out("인벤토리 없음: \(listing.path) (계정 라우팅 꺼짐)")
            return .success
        }
        let header = ["ID", "UNATTENDED", "RESERVED", "CONFIG_DIR", "LABEL", "PUBLISH_ONLY"]
        let rows = listing.accounts.map { account in
            [account.id, account.unattended.rawValue, account.interactiveReserved ? "yes" : "no",
             account.configDir, account.label, account.isPublishOnly ? "yes" : "no"]
        }
        for line in table([header] + rows) { Console.out(line) }
        let fatal = listing.violations.filter { !$0.reason.isSoft }
        let soft = listing.violations.filter(\.reason.isSoft)
        guard fatal.isEmpty else {
            Console.err("cc-lane: 인벤토리가 불변식을 어긴다 — 라우터가 이 문서를 거부한다: \(listing.path)")
            for violation in listing.violations { Console.err("  " + render(violation)) }
            return .refused
        }
        if !soft.isEmpty {
            Console.err("cc-lane: 경고: 연성 결함이 있는 계정은 대여 등록·발행 전용이 아닌 것으로, "
                        + "five_hour_limit 결함은 auto 로 읽힌다: " + listing.path)
            for violation in soft { Console.err("  " + render(violation)) }
        }
        return .success
    }

    static func check(_ report: InventoryCheckReport) -> ExitCode {
        Console.out("인벤토리: \(report.path)")
        switch report.state {
        case .absent:
            Console.out("상태: absent (계정 라우팅 꺼짐)")
            return .success
        case .unreadable(let reason):
            Console.out("상태: unreadable — \(reason)")
            return .refused
        case .checked(let violations, let verdict):
            let fatal = violations.filter { !$0.reason.isSoft }
            Console.out(fatal.isEmpty ? "상태: ok" : "상태: invalid (라우터 판정: \(verdict))")
            for violation in fatal { Console.out("위반: " + render(violation)) }
            for violation in violations where violation.reason.isSoft { Console.out("연성: " + render(violation)) }
            for summary in report.drift {
                Console.out("계정: \(summary.id) \(render(summary.status))")
            }
            if !fatal.isEmpty { return .refused }
            return report.hasDrift ? .drifted : .success
        }
    }

    // MARK: 표현

    static func row(_ account: InventoryAccount) -> String {
        "\(account.id) unattended=\(account.unattended.rawValue) interactive_reserved=\(account.interactiveReserved) "
            + "config_dir=\(account.configDir) label=\(account.label)"
    }

    static func render(_ violation: InventoryViolation) -> String {
        let line = "\(violation.account ?? "-") \(violation.reason.rawValue)"
        switch violation.reason {
        case .configDirName:
            return line + " — config_dir 는 $HOME/.claude-<이름> 꼴의 홈 바로 아래 디렉터리여야 한다(이름에 / · . · .. 불가)"
        case .configDirReserved:
            return line + " — 공유 원본 .claude-shared 는 계정이 될 수 없고, 사람의 디렉터리 .claude-cc 는 "
                + "--interactive-reserved 로만 올린다"
        case .interactiveLending:
            return line + " — interactive_lending 은 \"auto\"·\"off\" 중 하나다. "
                + "`cc-lane account set <id> --interactive-lending off` 로 지운다"
        case .lendingNotReserved:
            return line + " — interactive_lending auto 는 대화형 예약 계정에만 쓴다. "
                + "`cc-lane account set <id> --interactive-lending off` 로 지운다"
        case .publishOnly:
            return line + " — publish_only 는 불리언이다. "
                + "`cc-lane account set <id> --publish-only false` 로 고친다"
        case .publishNotIsolated:
            return line + " — 발행 전용 행은 예약이 아니고 unattended 가 disabled 이며 interactive_lending 이 auto 가 "
                + "아니어야 한다. `cc-lane account set <id> --publish-only false` 로 표시를 끈다"
        case .fiveHourLimit:
            return line + " — five_hour_limit 은 \"auto\"·\"unlimited\"·\"limited\" 중 하나다. "
                + "`cc-lane account set <id> --five-hour-limit auto` 로 고친다"
        default:
            return line
        }
    }

    /// `five_hour_limit` 값의 사람용 표기.
    static func fiveHourLimitLabel(_ setting: FiveHourLimitSetting) -> String {
        switch setting {
        case .auto: return "자동"
        case .unlimited: return "없음"
        case .limited: return "있음"
        }
    }

    static func render(_ status: AccountDriftStatus) -> String {
        switch status {
        case .clean: return "clean"
        case .drifted(let findings): return "drifted " + findings.joined(separator: " ")
        case .notInspected(let reason): return "not-inspected (\(reason))"
        }
    }

    static func render(_ error: InventoryEnvironmentError) -> String {
        switch error {
        case .homeMissing: return "HOME 이 비었다"
        case .homeNotAbsolute(let home): return "HOME 이 절대 경로가 아니다: \(home)"
        case .homeTrailingSlash(let home): return "HOME 이 / 로 끝난다: \(home)"
        case .xdgNotAbsolute(let name, let value): return "\(name) 가 절대 경로가 아니다: \(value)"
        }
    }

    static func render(_ error: InventoryError) -> [String] {
        let prefix = "cc-lane: 거부: "
        switch error {
        case .unreadable(let path, let reason):
            return [prefix + "inventory-unreadable \(path) — \(reason)"]
        case .invalid(let path, let violations):
            return [prefix + "inventory-invalid \(path) — `cc-lane account check` 로 위반을 보고 고친다"]
                + violations.map { "  " + render($0) }
        case .wouldViolate(let violations):
            return [prefix + "would-violate — 이 변경을 쓰면 인벤토리가 불변식을 어긴다. 파일은 그대로다"]
                + violations.map { "  " + render($0) }
        case .lockTimedOut(let path):
            return [prefix + "lock-timeout \(path) — 다른 cc-lane 이 인벤토리를 쥐고 있다"]
        case .lockFailed(let path, let code):
            return [prefix + "lock-failed errno=\(code) \(path)"]
        case .store(let path, let fault):
            return [prefix + "write-failed \(path) — \(fault)"]
        case .directoryUnavailable(let path, let reason):
            return [prefix + "directory-unavailable \(path) — \(reason)"]
        case .unknownAccount(let id):
            return [prefix + "unknown-account \(id)"]
        case .invalidAccountID(let id):
            return [prefix + "invalid-account-id \(id) — 계정 디렉터리 이름으로 쓸 수 없는 id 다(예약어 shared·cc). "
                    + "이미 있는 디렉터리를 올리려면 --config-dir 를 준다"]
        case .configDirNotADirectory(let path):
            return [prefix + "config-dir-not-a-directory \(path) — 링크가 아닌 실제 디렉터리여야 한다"]
        case .provisionFailed(let path, let reason):
            return [prefix + "provision-failed \(path) — \(reason). 인벤토리는 쓰지 않았다"]
        case .nothingToSet:
            return ["cc-lane: set 에는 바꿀 필드가 하나 이상 필요하다"]
        case .retireReserved(let id):
            return [prefix + "retire-reserved \(id) — 대화형 예약 계정은 은퇴시키지 않는다"]
        case .retireNotDraining(let id, let state):
            return [prefix + "retire-not-draining \(id) (unattended=\(state)) — "
                    + "먼저 `cc-lane account set \(id) --unattended draining` 으로 새 임대를 끊는다"]
        case .retireLiveLease(let id, let configDir, let run, let lineage):
            return [prefix + "retire-live-lease \(id) — 런 \(run) 의 계보 \(lineage) 가 쥔 살아 있는 임대(또는 대기 예약)가 "
                    + "\(configDir) 를 쥐고 있다 — 그 보유 프로세스가 끝난 뒤 다시 한다"]
        case .retireLiveRunnerLease(let id, let configDir, let lease, let label):
            let named = label.map { "(라벨 \($0))" } ?? ""
            return [prefix + "retire-live-runner-lease \(id) — 실행 임대 \(lease)\(named)가 \(configDir) 를 쥐고 있다 — "
                    + "`cc-lane lease list` 로 보유 프로세스를 보고 그것이 끝난 뒤 다시 한다"]
        case .retireUndecidable(let id, let configDir, let reason):
            return [prefix + "retire-undecidable \(id) \(configDir) — 임대 표를 판정할 수 없다: \(reason)"]
        }
    }

    /// 열을 맞춘 표. 마지막 열은 채우지 않는다.
    static func table(_ rows: [[String]]) -> [String] {
        guard let columns = rows.first?.count else { return [] }
        var widths = [Int](repeating: 0, count: columns)
        for row in rows {
            for (index, cell) in row.enumerated() { widths[index] = max(widths[index], cell.count) }
        }
        return rows.map { row in
            row.enumerated().map { index, cell in
                index == columns - 1 ? cell : cell.padding(toLength: widths[index], withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
        }
    }
}
