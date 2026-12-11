import Foundation

/// `account add` 의 입력.
package struct AccountAddRequest: Equatable, Sendable {
    package var id: String
    /// 생략하면 `$HOME/.claude-<id>` 를 만들어 준비한다. 주면 이미 있는 디렉터리를 축자 그대로 올린다.
    package var configDir: String?
    /// 생략하면 id.
    package var label: String?
    package var interactiveReserved: Bool
    /// 생략하면 `disabled` — 사람이 그 디렉터리 안에서 로그인하기 전의 계정이 임대를 받지 않게.
    package var unattended: UnattendedState?
    /// 참이면 `publish_only: true` 를 일곱째 키로 싣는다. 거짓이면 그 키를 싣지 않는다.
    package var publishOnly: Bool
    /// `auto` 가 아니면 `five_hour_limit` 를 맨 끝 키로 싣는다. `auto` 면 그 키를 싣지 않는다.
    package var fiveHourLimit: FiveHourLimitSetting

    package init(id: String, configDir: String? = nil, label: String? = nil,
                 interactiveReserved: Bool = false, unattended: UnattendedState? = nil,
                 publishOnly: Bool = false, fiveHourLimit: FiveHourLimitSetting = .auto) {
        self.id = id
        self.configDir = configDir
        self.label = label
        self.interactiveReserved = interactiveReserved
        self.unattended = unattended
        self.publishOnly = publishOnly
        self.fiveHourLimit = fiveHourLimit
    }
}

/// 계정 디렉터리 하나의 드리프트 판정.
package enum AccountDriftStatus: Equatable, Sendable {
    case clean
    /// `<이름>=<토큰>` 꼴의 발견 목록. 디렉터리 자체가 먼저, 그다음 공유 항목 순서다.
    case drifted(findings: [String])
    /// 이 도구가 준비하는 모양(`$HOME/.claude-<id>`)이 아닌 디렉터리다. 사람이 쓰는 디렉터리를
    /// 예약으로 올린 경우가 여기 온다 — 그 안의 파일은 이 도구가 고칠 것이 아니다.
    case notInspected(reason: String)
}

package struct AccountDriftSummary: Equatable, Sendable {
    package let id: String
    package let configDir: String
    package let status: AccountDriftStatus
}

package struct AccountAddResult: Equatable, Sendable {
    package let account: InventoryAccount
    /// 디렉터리를 준비했으면 준비 뒤의 판정. `--config-dir` 로 올린 계정은 `nil`.
    package let provisioning: AccountDriftSummary?
    /// `account check` 가 이 디렉터리의 드리프트를 보는지. 이 도구가 준비하는 모양(`$HOME/.claude-<id>`)일
    /// 때만 본다.
    package let driftInspected: Bool
}

package struct InventoryListing: Equatable, Sendable {
    package let path: String
    package let present: Bool
    package let accounts: [InventoryAccount]
    /// 구조는 멀쩡하나 불변식을 어긴 문서면 그 위반. 목록은 내되 라우터가 이 문서를 거부한다는 것을
    /// 함께 알려야 한다.
    package let violations: [InventoryViolation]
}

package enum InventoryCheckState: Equatable, Sendable {
    /// 파일이 없다. 라우팅이 꺼져 있다.
    case absent
    case unreadable(reason: String)
    /// JSON 으로 읽혔다. 위반이 없으면 라우터 판정은 `ok` 다.
    case checked(violations: [InventoryViolation], routerVerdict: String)
}

package struct InventoryCheckReport: Equatable, Sendable {
    package let path: String
    package let state: InventoryCheckState
    /// 문서 순서. 구조가 깨진 문서면 비어 있다.
    package let drift: [AccountDriftSummary]

    /// 인벤토리는 유효한데 드리프트한 계정이 있는지. 인벤토리 깨짐과 달리 밤을 멈추지 않는 부류다 —
    /// 라우터가 그 계정만 빼고 나머지로 간다.
    package var hasDrift: Bool {
        drift.contains { if case .drifted = $0.status { return true } else { return false } }
    }

    /// 치명 위반이 없는지. 연성 위반은 유효성을 바꾸지 않는다 — 읽는 쪽이 그 문서를 거부하지 않는다.
    package var isValid: Bool {
        if case .checked(let violations, _) = state { return !violations.contains { !$0.reason.isSoft } }
        return false
    }
}

package struct AccountRetireResult: Equatable, Sendable {
    /// 인벤토리에서 뺀 항목. 디렉터리와 키체인 슬롯은 그대로 남아 있다.
    package let account: InventoryAccount
}

/// 계정 인벤토리의 수명주기. 이 기기에서 인벤토리를 쓰는 유일한 경로다.
///
/// **디렉터리를 지우지 않고 키체인을 만지지 않는다.** 은퇴는 인벤토리 항목만 뺀다 — 디렉터리를
/// 휴지통으로 옮기고 그 디렉터리의 키체인 슬롯을 지우는 일은 되돌릴 수 없으므로 사람의 몫이다.
/// 상태 설정도 인벤토리만 바꾼다. 라우터는 런 시작 시점에 뜬 인벤토리를 그 런이 끝날 때까지 쓰므로,
/// 여기서 바꾼 상태는 다음 런부터 적용된다 — 진행 중인 런은 `draining` 으로 바꾼 계정에도 새 임대를
/// 줄 수 있다.
package struct AccountLifecycle: Sendable {
    package let environment: InventoryEnvironment
    let probe: any ProcessProbing
    let now: @Sendable () -> Date
    let bootEpoch: @Sendable () -> Int64?

    package init(environment: InventoryEnvironment) {
        self.init(environment: environment, probe: SystemProcessProbe(), now: { Date() },
                  bootEpoch: { BootClock.epochSecond() })
    }

    init(environment: InventoryEnvironment, probe: any ProcessProbing, now: @escaping @Sendable () -> Date,
         bootEpoch: @escaping @Sendable () -> Int64?) {
        self.environment = environment
        self.probe = probe
        self.now = now
        self.bootEpoch = bootEpoch
    }

    var store: InventoryStore {
        InventoryStore(file: environment.inventoryFile, prefix: environment.configDirPrefix)
    }

    var layout: AccountHomeLayout { AccountHomeLayout(home: environment.homeURL) }

    // MARK: add

    package func add(_ request: AccountAddRequest) throws(InventoryError) -> AccountAddResult {
        let prefix = environment.configDirPrefix
        let explicit = request.configDir
        let configDir = explicit ?? prefix + request.id
        var object = JSONObject()
        object.set(AccountField.id, .mint(request.id))
        object.set(AccountField.configDir, .mint(configDir))
        object.set(AccountField.label, .mint(request.label ?? request.id))
        object.set(AccountField.interactiveReserved, .mint(request.interactiveReserved))
        object.set(AccountField.unattended, .mint((request.unattended ?? .disabled).rawValue))
        object.set(AccountField.addedAt, .mint(Self.timestamp(now())))
        if request.publishOnly { object.set(AccountField.publishOnly, .mint(true)) }
        if request.fiveHourLimit != .auto {
            object.set(AccountField.fiveHourLimit, .mint(request.fiveHourLimit.rawValue))
        }

        let provisioning = try store.mutate { (draft: inout InventoryDraft) throws(InventoryError) -> AccountDriftSummary? in
            draft.accounts.append(object)
            // 디렉터리 준비는 되돌리지 않으므로, 쓰지 못할 항목이면 준비하기 전에 거부한다.
            let violations = InventoryValidator.violations(of: draft.root, prefix: prefix)
            guard violations.isEmpty else { throw .wouldViolate(violations) }
            if explicit != nil {
                guard case .directory = FileNode.at(URL(fileURLWithPath: configDir)) else {
                    throw .configDirNotADirectory(configDir)
                }
                return nil
            }
            guard let dirID = AccountDirID(request.id) else { throw .invalidAccountID(request.id) }
            let report: AccountDriftReport
            do throws(ProvisionError) {
                report = try AccountProvisioner(layout: layout).provision(dirID)
            } catch {
                throw .provisionFailed(path: configDir, reason: Self.describe(error))
            }
            return AccountDriftSummary(id: request.id, configDir: configDir, status: Self.status(of: report))
        }
        guard let account = InventoryAccount(object) else { throw .wouldViolate([]) }
        return AccountAddResult(account: account, provisioning: provisioning,
                                driftInspected: provisionedDirectory(id: account.id, configDir: account.configDir) != nil)
    }

    // MARK: list · check

    package func list() throws(InventoryError) -> InventoryListing {
        let path = environment.inventoryFile.path
        switch store.read() {
        case .absent:
            return InventoryListing(path: path, present: false, accounts: [], violations: [])
        case .unreadable(let reason):
            throw .unreadable(path: path, reason: reason)
        case .present(let root):
            let violations = InventoryValidator.violations(of: root, prefix: environment.configDirPrefix)
            guard let draft = InventoryDraft(root) else { throw .invalid(path: path, violations: violations) }
            var accounts: [InventoryAccount] = []
            for object in draft.accounts {
                guard let account = InventoryAccount(object) else { throw .invalid(path: path, violations: violations) }
                accounts.append(account)
            }
            return InventoryListing(path: path, present: true, accounts: accounts, violations: violations)
        }
    }

    /// 인벤토리 상태와 계정별 드리프트. 쓰지 않는다.
    package func check() -> InventoryCheckReport {
        let path = environment.inventoryFile.path
        switch store.read() {
        case .absent:
            return InventoryCheckReport(path: path, state: .absent, drift: [])
        case .unreadable(let reason):
            return InventoryCheckReport(path: path, state: .unreadable(reason: reason), drift: [])
        case .present(let root):
            let violations = InventoryValidator.violations(of: root, prefix: environment.configDirPrefix)
            let state = InventoryCheckState.checked(violations: violations,
                                                    routerVerdict: InventoryValidator.routerVerdict(violations))
            guard let draft = InventoryDraft(root) else {
                return InventoryCheckReport(path: path, state: state, drift: [])
            }
            let drift = draft.accounts.compactMap { object -> AccountDriftSummary? in
                guard let id = InventoryValidator.string(object, AccountField.id),
                      let configDir = InventoryValidator.string(object, AccountField.configDir)
                else { return nil }
                return inspect(id: id, configDir: configDir)
            }
            return InventoryCheckReport(path: path, state: state, drift: drift)
        }
    }

    func inspect(id: String, configDir: String) -> AccountDriftSummary {
        guard let dirID = provisionedDirectory(id: id, configDir: configDir) else {
            return AccountDriftSummary(id: id, configDir: configDir,
                                       status: .notInspected(reason: "이 도구가 준비한 디렉터리가 아니다"))
        }
        let report = AccountDriftInspector(layout: layout).inspect(dirID)
        return AccountDriftSummary(id: id, configDir: configDir, status: Self.status(of: report))
    }

    /// `config_dir` 가 이 도구가 준비하는 모양(`$HOME/.claude-<id>`)이면 그 디렉터리 이름.
    func provisionedDirectory(id: String, configDir: String) -> AccountDirID? {
        guard let dirID = AccountDirID(id),
              InventoryValidator.scalars(layout.accountDirectory(dirID).path) == InventoryValidator.scalars(configDir)
        else { return nil }
        return dirID
    }

    // MARK: set

    /// 쓰기 전 검사는 연성 위반까지 포함한 모든 위반으로 거부한다(``InventoryStore``). 그래서 예약이 아닌
    /// 행에 `auto` 를 쓰는 변경은 거부되고, 손으로 넣은 연성 결함이 남은 인벤토리에서는 그 결함을 지우는
    /// 변경(`interactiveLending: .off` 등)만 통과한다. 발행 전용 키도 같다 — `publish_only` 가 참인 행에
    /// 예약·무인 사용(`enabled`·`draining`)·대여 `auto` 를 거는 변경은 `publish-not-isolated` 로 거부된다.
    /// `publishOnly: false` 는 키를 지우지 않고 `false` 를 쓴다. `fiveHourLimit` 도 받은 값을 `auto` 까지
    /// 그대로 쓰고 키를 지우지 않는다.
    package func set(id: String, unattended: UnattendedState? = nil, interactiveReserved: Bool? = nil,
                     label: String? = nil, interactiveLending: InteractiveLending? = nil,
                     publishOnly: Bool? = nil, fiveHourLimit: FiveHourLimitSetting? = nil)
        throws(InventoryError) -> InventoryAccount {
        guard unattended != nil || interactiveReserved != nil || label != nil || interactiveLending != nil
                || publishOnly != nil || fiveHourLimit != nil
        else { throw .nothingToSet }
        let object = try store.mutate { (draft: inout InventoryDraft) throws(InventoryError) -> JSONObject in
            guard let index = draft.index(of: id) else { throw .unknownAccount(id) }
            if let unattended { draft.accounts[index].set(AccountField.unattended, .mint(unattended.rawValue)) }
            if let interactiveReserved {
                draft.accounts[index].set(AccountField.interactiveReserved, .mint(interactiveReserved))
            }
            if let label { draft.accounts[index].set(AccountField.label, .mint(label)) }
            if let interactiveLending {
                draft.accounts[index].set(AccountField.interactiveLending, .mint(interactiveLending.rawValue))
            }
            if let publishOnly { draft.accounts[index].set(AccountField.publishOnly, .mint(publishOnly)) }
            if let fiveHourLimit {
                draft.accounts[index].set(AccountField.fiveHourLimit, .mint(fiveHourLimit.rawValue))
            }
            return draft.accounts[index]
        }
        guard let account = InventoryAccount(object) else { throw .wouldViolate([]) }
        return account
    }

    // MARK: retire

    /// 인벤토리에서 한 계정을 뺀다. 거부 판정 순서: 없는 id → 대화형 예약 → `draining` 아님 →
    /// 판정할 수 없는 실행 임대 표 또는 cc-lane 의 살아 있는 실행 임대 → 살아 있는 라우터 임대(대기 예약
    /// 포함) 또는 판정할 수 없는 라우터 임대 표.
    ///
    /// **이 검사가 보는 것은 지금 살아 있는 임대뿐이다.** 라우터는 런 시작 시점의 인벤토리를 그 런이 끝날
    /// 때까지 쓰므로, 이 계정이 `draining` 으로 바뀌기 전에 시작한 런은 은퇴 뒤에도 이 디렉터리에 새
    /// 임대를 줄 수 있다. 그래서 은퇴는 인벤토리 항목만 빼고, 디렉터리 폐기와 키체인 슬롯 삭제는 그
    /// 런들이 끝난 뒤의 사람 단계로 남긴다(``AccountGuidance/retired(_:)``).
    ///
    /// 임대 판정은 인벤토리 락 안에서 쓰기 직전에 표를 새로 읽어 한다. 판정과 쓰기 사이의 창은 남는다 —
    /// 라우터는 이 락을 잡지 않는다.
    package func retire(id: String) throws(InventoryError) -> AccountRetireResult {
        let path = environment.inventoryFile.path
        let prefix = environment.configDirPrefix
        let leases = RouterLeaseTable.production(environment, probe: probe, bootEpoch: bootEpoch)
        let account = try store.mutate { (draft: inout InventoryDraft) throws(InventoryError) -> InventoryAccount in
            guard let index = draft.index(of: id) else { throw .unknownAccount(id) }
            guard let account = InventoryAccount(draft.accounts[index]) else {
                let own = InventoryValidator.violations(of: draft.root, prefix: prefix).filter { $0.account == id }
                throw .invalid(path: path, violations: own)
            }
            if account.interactiveReserved { throw .retireReserved(id) }
            guard account.unattended == .draining else {
                throw .retireNotDraining(id: id, state: account.unattended.rawValue)
            }
            switch leases.admit(directory: URL(fileURLWithPath: account.configDir)) {
            case .allow:
                break
            case .refusedLiveLease(let run, let lineage, _):
                throw .retireLiveLease(id: id, configDir: account.configDir, run: run, lineage: lineage)
            case .refusedRunnerLease(let lease, let label):
                throw .retireLiveRunnerLease(id: id, configDir: account.configDir, lease: lease, label: label)
            case .refusedUndecidable(let fault):
                throw .retireUndecidable(id: id, configDir: account.configDir, reason: Self.describe(fault))
            }
            draft.accounts.remove(at: index)
            return account
        }
        return AccountRetireResult(account: account)
    }

    // MARK: 표현

    /// `2026-09-26T10:00:00Z` 꼴의 UTC 초 단위 시각.
    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func status(of report: AccountDriftReport) -> AccountDriftStatus {
        guard report.isDrifted else { return .clean }
        var findings: [String] = []
        switch report.directory {
        case .present: break
        case .missing: findings.append("directory=missing")
        case .notADirectory: findings.append("directory=not-a-directory")
        case .modeMismatch(let found): findings.append("directory=mode-" + String(found, radix: 8))
        case .unreadable(let code): findings.append("directory=unreadable-errno-\(code)")
        }
        for (item, state) in report.items {
            let token: String
            switch state {
            case .linked: continue
            case .missing: token = "missing"
            case .wrongTarget(let actual): token = "wrong-target:" + actual
            case .replaced(.file): token = "replaced-file"
            case .replaced(.directory): token = "replaced-directory"
            case .replaced(.other): token = "replaced-other"
            case .sourceMissing: token = "source-missing"
            case .unreadable(let code): token = "unreadable-errno-\(code)"
            }
            findings.append(item.fileName + "=" + token)
        }
        return .drifted(findings: findings)
    }

    /// 파일 하나가 표를 막는 경우에는 라우터가 안내하는 격리 방법을 같이 싣는다 — 격리한 파일은 두 판독
    /// 모두에서 빠진다.
    static func describe(_ fault: RouterLeaseFault) -> String {
        switch fault {
        case .notADirectory(let path): return "임대 표 자리에 디렉터리가 아닌 것이 있다: \(path)"
        case .directoryUnreadable(let path, let code): return "임대 표를 나열하지 못했다(errno \(code)): \(path)"
        case .entryUnreadable(let path):
            return "부팅 뒤에 쓰인 임대 파일을 읽지 못했거나 JSON 이 아니다: \(path). " + quarantine(path)
        case .invalidRecord(let path, let why):
            return "라우터가 거부하는 임대 기록이다(\(why)): \(path). " + quarantine(path)
        case .runnerTable(_, let why):
            return why
        }
    }

    private static func quarantine(_ path: String) -> String {
        "확인 뒤 `mv '\(path)' '\(path).quarantine'` 로 옮기면 판독에서 빠진다"
    }

    static func describe(_ error: ProvisionError) -> String {
        switch error {
        case .notADirectory(let path): return "디렉터리가 아닌 것이 있다: \(path)"
        case .directoryModeMismatch(let path, let expected, let found):
            return "디렉터리 모드가 \(String(found, radix: 8)) 이다(기대 \(String(expected, radix: 8))): \(path)"
        case .directoryCreateFailed(let path, let code): return "디렉터리를 만들지 못했다(errno \(code)): \(path)"
        case .accountDirectoryMissing(let path): return "계정 디렉터리가 없다: \(path)"
        case .statFailed(let path, let code): return "조회 실패(errno \(code)): \(path)"
        case .linkFailed(let path, let code): return "링크를 만들지 못했다(errno \(code)): \(path)"
        case .moveAsideFailed(let path, let code): return "옆으로 옮기지 못했다(errno \(code)): \(path)"
        }
    }
}
