import Darwin
import Foundation

/// 사용량 발행의 실패. 어떤 케이스도 조직 식별자·이메일·자격 정보를 싣지 않는다 — 경로와 사유 토큰뿐이다.
package enum UsagePublishError: Error, Equatable, Sendable {
    /// 인벤토리를 읽지 못했거나 JSON 이 아니다.
    case inventoryUnreadable(path: String, reason: String)
    /// 인벤토리가 불변식을 어긴다. 깨진 인벤토리로 발행하면 라우터가 거부할 계정 목록을 관측으로 싣게 된다.
    case inventoryInvalid(path: String, violations: [InventoryViolation])
    /// 발행 주기는 양의 정수 초여야 한다. 판독기의 파일 신선도 규칙이 이 값의 배수로 잰다.
    case invalidInterval(Int64)
    case lockTimedOut(path: String)
    case lockFailed(path: String, errno: Int32)
    case directoryUnavailable(path: String, reason: String)
    case store(path: String, StoreError)
}

/// 한 번 발행한 결과.
package struct UsagePublishReport: Equatable, Sendable {
    /// 수집 상태가 `ok` 인 계정 수.
    package let collectionOkCount: Int
    package let accountCount: Int
    /// 창이 하나 이상 채워진 계정 수.
    package let observedAccountCount: Int
    /// 리셋권 기록 판독 상태.
    package let resetPassStatus: ResetPassRecordStatus
    /// 사용량 이력·주간 리셋 대조 행의 실패. 경로와 사유 토큰만 싣고, 발행의 성공을 바꾸지 않는다.
    package var sideWarnings: [String] = []
}

/// 발행 때 리셋권 기록을 읽은 결과.
package enum ResetPassRecordStatus: String, Equatable, Sendable {
    /// 기록 파일이 없다. 모든 계정이 보유 없음·예비 0 으로 실린다.
    case absent
    case read
    /// 기록을 읽지 못했거나 검사를 통과하지 못했다. 모든 계정의 `reset_passes` 가 `null` 이다.
    case unreadable
}

/// 사용량 파일(`usage.json`)의 유일한 기록자.
///
/// 인벤토리의 계정마다 디렉터리의 신원(로그인 상태·조직 해시)을 읽고 — 레인에 걸린 계정이 파킹됐으면 조직은
/// 금고 스냅숏에서 읽고 로그인 상태는 비운다 — 수집 상태 파일
/// (`usage-collection.json`)의 그 계정 마지막 성공 관측으로 두 창을 채운다(출처 `oauth-usage`). 수집이
/// 실패한 계정도 마지막 성공을 원래 관측 시각 그대로 싣고, 성공한 적이 없거나 그 창을 보고하지 않았으면
/// 창은 `null` 이며 판독기는 그것을 `unknown` 으로 읽는다 — 결코 여유로 읽히지 않는다. 계정마다 수집
/// 상태(`collection`)도 싣는다. 발행은 수집 상태 파일을 잠금 밖에서 읽기만 하고 네트워크를 부르지 않는다.
/// 리셋권은 사람이 쓴 기록에서 온다.
///
/// 리셋권 기록은 잠금 없이 읽는다 — 기록자는 원자적 rename 으로만 바꾸므로 옛 문서나 새 문서만 보인다.
/// 기록을 읽지 못해도 발행은 성공하고 모든 계정의 `reset_passes` 만 `null` 이 된다.
///
/// 기록은 같은 디렉터리 락 파일의 `flock` 아래에서 원자적으로 한다(임시 파일 → rename, 모드 600).
/// 동시에 뜬 두 발행기가 서로의 파일을 반쯤 덮지 않게, 그리고 판독기가 옛 파일이나 새 파일만 보게.
///
/// 같은 잠금 안에서 쓰기가 끝난 뒤 사용량 이력(``UsageHistory``)과 주간 리셋 대조 행(``WeeklyResetRecorder``)을
/// 덧붙인다. 대조 행이 쓰는 직전 문서는 바꿔 쓰기 전에 읽는다. 대조 행 기록자는 관측 없이 지난 리셋을 세면 그
/// 사건을 놓친 리셋 기록(`weekly-reset-misses.jsonl`)에도 남긴다. 부수 기록의 실패는 보고의 경고 줄로만 남고
/// 발행의 성공과 usage.json 바이트를 바꾸지 않는다. 대조 행 보충(``WeeklyResetBackfill``)도 같은 잠금 파일을
/// 같은 함수(``lock(_:budget:)``)로 잡고 행 파일을 읽고 덧붙인다.
///
/// 인벤토리에 대여 등록 행이 있으면 같은 잠금 구간 안에서 대여 상태 판독, 덮어쓰기 판독, 살아 있는 대여 임대
/// 수, 결정, 상태 쓰기를 usage.json 쓰기보다 먼저 한다 — 겹친 두 발행이 같은 옛 상태를 읽고 서로의 변경을
/// 지우지 않게. 등록 행이 없으면 상태 파일을 읽지도 쓰지도 않는다. 차용 잠금과 앱 프로세스 상태는 읽지 않는다.
package struct UsagePublisher: Sendable {
    let environment: UsageEnvironment
    /// 발행 주기(초). 봉투의 `publish_interval_s` 로 실린다.
    let publishIntervalSeconds: Int64
    var lockBudget: Duration = .seconds(5)
    /// 대여 결정의 바깥 입력.
    let lendingSources: LendingSources

    package init(environment: UsageEnvironment, publishIntervalSeconds: Int64) {
        self.init(environment: environment, publishIntervalSeconds: publishIntervalSeconds,
                  lendingSources: .production(environment))
    }

    init(environment: UsageEnvironment, publishIntervalSeconds: Int64, lendingSources: LendingSources) {
        self.environment = environment
        self.publishIntervalSeconds = publishIntervalSeconds
        self.lendingSources = lendingSources
    }

    var lockFile: URL { Self.lockFile(environment) }

    /// 사용량 파일 곁의 잠금 파일. 발행기와 대조 행 보충이 같은 파일을 잠근다.
    static func lockFile(_ environment: UsageEnvironment) -> URL {
        environment.usageDirectory.appendingPathComponent(".\(environment.usageFile.lastPathComponent).lock")
    }

    /// 사용량 파일을 한 번 쓴다.
    ///
    /// 인벤토리가 없으면 라우팅이 꺼진 정상 상태이므로 `accounts: []` 인 봉투를 쓴다. 인벤토리를 읽을 수
    /// 없거나 불변식을 어기면 쓰지 않고 던지며, 기존 파일은 그대로다. 판정기를 부르지 않는다 — `login` 은
    /// 호출자가 넘긴 스냅숏에서 읽는다. `login` 에는 기본값이 없다 — 한 파일은 한 모드로만 쓰여야 하므로
    /// 모든 기록자가 출처를 스스로 고른다.
    @discardableResult
    package func publishOnce(now: Date, login: UsageLoginSource)
        throws(UsagePublishError) -> UsagePublishReport {
        guard publishIntervalSeconds > 0 else { throw .invalidInterval(publishIntervalSeconds) }
        // 시각은 한 번만 초로 내린다. 생존 판정·mtime 나이·`written_at_epoch` 가 같은 정수 시계를 쓴다.
        let nowSeconds = Int64(now.timeIntervalSince1970.rounded(.down))
        let accounts = try inventoryAccounts()
        let collection = UsageCollectionStore.load(from: environment.usageCollectionFile)
        let resetPasses: ResetPassRecord?
        let resetPassStatus: ResetPassRecordStatus
        switch ResetPassStore(file: environment.resetPassFile).read() {
        case .absent:
            (resetPasses, resetPassStatus) = (ResetPassRecord(passes: []), .absent)
        case .present(let record):
            (resetPasses, resetPassStatus) = (record, .read)
        case .unreadable:
            (resetPasses, resetPassStatus) = (nil, .unreadable)
        }
        // 위치 기록은 한 번만 읽는다 — 행의 조직, 5시간 상태, 대여 게이트가 같은 판독을 봐야 서로 어긋나지 않는다.
        let positions = lendingSources.positions()
        let document = Self.document(accounts: accounts, collection: collection, resetPasses: resetPasses,
                                     nowSeconds: nowSeconds, publishIntervalSeconds: publishIntervalSeconds,
                                     login: login, positions: positions)
        let warnings = try write(document, enrolled: accounts.first(where: \.isLendingEnrolled), inventory: accounts,
                                 positions: positions)
        return UsagePublishReport(
            collectionOkCount: document.accounts.filter { $0.collection.state == .ok }.count,
            accountCount: document.accounts.count,
            observedAccountCount: document.accounts.filter(\.isObserved).count,
            resetPassStatus: resetPassStatus,
            sideWarnings: warnings)
    }

    /// 인벤토리 계정과 수집 상태에서 문서로. 신원과 금고 스냅숏의 판독 외에는 I/O 가 없다. 행의 조직과 `login` 은
    /// `positions` 가 답하는 그 계정의 위치로 정한다.
    ///
    /// 계정은 id 와 축자 `config_dir` 가 모두 같은 수집 항목과만 잇는다 — `config_dir` 가 어긋난 항목은
    /// 없는 것으로 읽어 `pending` 이다. 리셋 시각으로 거르지 않는다 — 리셋이 지난 창도 판독기가
    /// `reset_elapsed` 로 읽을 수 있게 싣는다. `resetPasses` 가 `nil` 이면 기록 판독 실패이고 모든 계정의
    /// 요약이 `nil` 이다.
    static func document(accounts: [InventoryAccount], collection: UsageCollectionState,
                         resetPasses: ResetPassRecord?, nowSeconds: Int64, publishIntervalSeconds: Int64,
                         login: UsageLoginSource, positions: UsageAccountPositions) -> UsageDocument {
        let entries = collection.reconciled(with: accounts).accounts
        let usage = accounts.map { account -> UsageAccount in
            let identity = AccountIdentity.read(configDir: account.configDir)
            let entry = entries[account.id]
            let success = entry?.lastSuccess
            let fiveHour = success.flatMap { observed in
                observed.fiveHour.flatMap { UsageWindow($0, observedAtEpoch: observed.observedAtEpoch) }
            }
            let sevenDay = success.flatMap { observed in
                observed.sevenDay.flatMap { UsageWindow($0, observedAtEpoch: observed.observedAtEpoch) }
            }
            var row = UsageAccount(
                id: account.id,
                configDir: account.configDir,
                orgHash: positions.orgHash(of: account, directoryOrg: identity.orgHash),
                login: login.token(id: account.id, configDir: account.configDir, identity: identity,
                                   owner: positions.owner(of: account)),
                status: nil,
                fiveHour: fiveHour,
                sevenDay: sevenDay,
                resetPasses: resetPasses.map {
                    ResetPassSummary.make(record: $0, account: account.id,
                                          fiveHourUtilization: fiveHour?.utilization,
                                          sevenDayUtilization: sevenDay?.utilization, now: nowSeconds)
                })
            row.collection = UsageCollectionStatus(entry)
            return row
        }
        return UsageDocument(
            writtenAtEpoch: nowSeconds,
            publishIntervalSeconds: publishIntervalSeconds,
            accounts: usage)
    }

    func inventoryAccounts() throws(UsagePublishError) -> [InventoryAccount] {
        let inventory = environment.inventory
        let store = InventoryStore(file: inventory.inventoryFile, prefix: inventory.configDirPrefix)
        let path = inventory.inventoryFile.path
        switch store.read() {
        case .absent:
            return []
        case .unreadable(let reason):
            throw .inventoryUnreadable(path: path, reason: reason)
        case .present(let root):
            // 연성 위반(`interactive_lending` 결함)은 발행을 막지 않는다 — 결함 행도 등록 아님으로 읽어 발행한다.
            let violations = InventoryValidator.fatalViolations(of: root, prefix: inventory.configDirPrefix)
            guard violations.isEmpty, let draft = InventoryDraft(root) else {
                throw .inventoryInvalid(path: path, violations: violations)
            }
            let accounts = draft.accounts.compactMap(InventoryAccount.init)
            // 치명 위반이 없는 문서의 계정 객체는 전부 타입으로 읽힌다. 하나라도 빠지면 검사와 판독이
            // 갈린 것이므로 빠진 채 발행하지 않는다.
            guard accounts.count == draft.accounts.count else {
                throw .inventoryInvalid(path: path, violations: [])
            }
            return accounts
        }
    }

    /// 잠금 아래에서 5시간 한도를 판정해 계정마다 유효 상태를 달고, 대여 갈래를 돌리고, 직전 문서를 읽고,
    /// usage.json 을 바꿔 쓴 뒤, 이력과 대조 행을 덧붙인다. 차용 기록과 금고의 cc 바인딩(슬러그와 홈 조직
    /// 해시)은 여기서 한 번씩 읽고, 대여 갈래는 그 바인딩의 홈 조직 해시를 받는다. 대조 행은 직전 문서의
    /// 관측을 그룹별 리셋 기억에 합친 뒤 그 기억에서 정하고, 기억 파일도 같은 잠금 아래에서 읽고 쓴다. 돌려주는 것은 판정기·유효 상태·대여 갈래와
    /// 부수 기록의 경고 줄이다. usage.json 쓰기가 실패하면 던지고 부수 기록은 하지 않는다.
    private func write(_ base: UsageDocument, enrolled: InventoryAccount?, inventory: [InventoryAccount],
                       positions: UsageAccountPositions) throws(UsagePublishError) -> [String] {
        let directory = environment.usageDirectory
        do {
            try StoreIO.ensureDirectory(at: directory)
        } catch {
            throw .directoryUnavailable(path: directory.path, reason: error.localizedDescription)
        }
        let fd = try Self.lock(lockFile, budget: lockBudget)
        defer { close(fd) }
        defer { _ = flock(fd, LOCK_UN) }
        let verdicts = FiveHourLimitRecorder(stateFile: environment.fiveHourLimitStateFile)
            .record(base.accounts, now: base.writtenAtEpoch)
        let binding = lendingSources.binding()
        let home = FiveHourLimitComposer.home(record: lendingSources.borrowRecord(), binding: binding,
                                              homeOrgForSlug: lendingSources.homeOrgForSlug)
        var (document, limitWarnings) = FiveHourLimitComposer.compose(
            base, inventory: inventory, verdicts: verdicts, home: home, laneConfigDir: enrolled?.configDir,
            positions: positions)
        var lendingWarnings: [String] = []
        if let enrolled {
            (document, lendingWarnings) = lendingPass(document, enrolled: enrolled, inventory: inventory,
                                                      binding: binding,
                                                      ccHoldsOwn: positions.owner(of: enrolled) == .own)
        }
        let file = environment.usageFile
        let previous = WeeklyResetRecorder.previousDocument(at: file)
        do {
            try StoreIO.writeAtomic(document.bytes, to: file, permissions: .ownerReadWrite)
        } catch let error as StoreError {
            throw .store(path: file.path, error)
        } catch {
            throw .store(path: file.path, .writeFailed(errno: EIO))
        }
        let history = UsageHistory(directory: environment.usageHistoryDirectory)
        let recorder = WeeklyResetRecorder(rowsFile: environment.weeklyResetsFile,
                                           observeLog: RouteObserveLog(file: environment.routeObserveFile),
                                           stateFile: environment.weeklyResetStateFile,
                                           missesFile: environment.weeklyResetMissesFile)
        return verdicts.warnings + limitWarnings + lendingWarnings + history.append(document: document)
            + recorder.record(previous: previous, now: document.writtenAtEpoch)
    }

    /// 대여 갈래. 잠금 구간 안에서만 부른다.
    ///
    /// 상태를 읽고 이번 관측을 보탠 뒤 결정하고, 상태를 쓴 다음 등록 행에 결정을 단 문서를 돌려준다. 상태가
    /// 깨졌으면 새 상태에서 시작해 쓰고 이번 결정은 싣지 않는다. 임대 표를 판정할 수 없거나 상태 쓰기가 실패해도
    /// 결정을 싣지 않는다. 어느 경우에도 나머지 행과 다른 계정은 그대로 발행된다. `binding` 은 같은 잠금
    /// 구간에서 이미 읽은 바인딩이고 다시 읽지 않는다. `ccHoldsOwn` 은 레인에 등록 계정 자신의 자격이 들었는가다.
    private func lendingPass(_ document: UsageDocument, enrolled: InventoryAccount, inventory: [InventoryAccount],
                             binding: LendingSources.Binding, ccHoldsOwn: Bool) -> (UsageDocument, [String]) {
        guard let index = document.accounts.firstIndex(where: { $0.id == enrolled.id }) else { return (document, []) }
        let row = document.accounts[index]
        let now = document.writtenAtEpoch
        let store = LendingStateStore(file: environment.lendingStateFile)
        let path = store.file.path
        var warnings: [String] = []
        var state: LendingState
        var publishable = true
        switch store.read() {
        case .absent:
            state = .empty
        case .present(let read):
            state = read
        case .unreadable(let reason):
            state = .empty
            publishable = false
            warnings.append("lending-state-unreadable \(path) (\(reason)) — 새 상태로 바꿔 쓰고 이번 결정은 싣지 않았다")
        }
        let override = LendingOverrideStore(file: environment.lendingOverrideFile).read().effective(now: now)
        let lentLive = lendingSources.lentLive(enrolled.id)
        if lentLive == nil {
            publishable = false
            warnings.append("lending-lease-table-undecidable \(environment.inventory.leasesDirectory.path) — "
                            + "이번 결정은 싣지 않았다")
        }
        let fiveHour = row.fiveHour.map(LendingWindow.init)
        let sevenDay = row.sevenDay.map(LendingWindow.init)
        // 같은 잠금 구간에서 이미 단 유효 상태다 — 수동 지정이 판정보다 앞선다.
        let unlimited = row.fiveHourLimit.state == .unlimited
        state = state.advanced(LendingObservation(now: now, publishIntervalSeconds: publishIntervalSeconds,
                                                  fiveHour: fiveHour, sevenDay: sevenDay, lentLive: lentLive,
                                                  fiveHourUnlimited: unlimited))
        var decision: LendingDecision?
        if publishable, let lentLive {
            let snapshot = BorrowUsageSnapshot.decode(document.bytes)
            let loggedIn = Set(document.accounts.filter { $0.login == .ok }.map(\.id))
            let input = LendingInput(
                now: now, fiveHour: fiveHour, sevenDay: sevenDay, ccHoldsOwn: ccHoldsOwn, override: override,
                autoLendingEffective: lendingSources.autoLendingEffective(), state: state, lentLive: lentLive,
                netArmed: BorrowInterlock.evaluate(enabled: lendingSources.borrowEnabled(),
                                                   inventory: lendingSources.borrowInventory()),
                donorReady: LendingPolicy.donorReady(
                    inventory: inventory, snapshot: snapshot, loggedIn: loggedIn, laneConfigDir: enrolled.configDir,
                    occupant: binding.occupant, homeOrg: binding.homeOrg, now: now,
                    homeTriggerSeenEpoch: state.homeTriggerSeenEpoch,
                    publishIntervalSeconds: publishIntervalSeconds),
                unattendedHeadroomBp: LendingPolicy.unattendedHeadroomBp(inventory: inventory, snapshot: snapshot,
                                                                         now: now),
                fiveHourUnlimited: unlimited)
            let decided = LendingPolicy.decide(input)
            state.headroomOpen = decided.headroomOpen
            state.lastDecision = decided.value
            decision = decided
        }
        do throws(StoreError) {
            try store.write(state)
        } catch {
            warnings.append("lending-state-write-failed \(path) — 이번 결정은 싣지 않았다")
            decision = nil
        }
        guard let decision else { return (document, warnings) }
        var accounts = document.accounts
        accounts[index].lending = decision
        return (UsageDocument(writtenAtEpoch: document.writtenAtEpoch,
                              publishIntervalSeconds: document.publishIntervalSeconds, accounts: accounts), warnings)
    }

    /// 잠금 파일을 열고(없으면 모드 600 으로 만든다) 예산 안에서 배타 잠금을 잡는다. 돌려준 기술자는 호출자가
    /// 풀고 닫는다. 잡지 못하면 기술자를 닫고 던진다 — 예산이 지나면 `lockTimedOut`, 그 밖의 실패는 `lockFailed`.
    static func lock(_ file: URL, budget: Duration) throws(UsagePublishError) -> Int32 {
        let path = file.path
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if fd < 0 { throw .lockFailed(path: path, errno: errno) }
        do throws(UsagePublishError) {
            try acquire(fd, path: path, budget: budget)
        } catch {
            close(fd)
            throw error
        }
        return fd
    }

    private static func acquire(_ fd: Int32, path: String, budget: Duration) throws(UsagePublishError) {
        let deadline = Date().addingTimeInterval(budget.publisherSeconds)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return }
            let captured = errno
            if captured == EINTR { continue }
            guard captured == EWOULDBLOCK || captured == EAGAIN else {
                throw .lockFailed(path: path, errno: captured)
            }
            if Date() >= deadline { throw .lockTimedOut(path: path) }
            usleep(20_000)
        }
    }
}

/// 대여 결정이 발행 문서 밖에서 읽는 입력. 시험이 가짜를 넣는다.
struct LendingSources: Sendable {
    /// 차용 스위치.
    var borrowEnabled: @Sendable () -> Bool
    /// 자동 대여 효력 — 자동 대여 스위치와 현재 판 동의가 함께 있는가. 결정을 실을 때마다 새로 읽는다.
    var autoLendingEffective: @Sendable () -> Bool
    /// 차용 인터록이 읽는 인벤토리. 읽지 못했거나 치명 위반이면 `nil`.
    var borrowInventory: @Sendable () -> [InventoryAccount]?
    /// 금고의 cc 바인딩. 슬러그와 그 신원의 조직 해시를 같은 풀 판독에서 함께 읽는다.
    var binding: @Sendable () -> Binding
    /// 차용 기록(사용량 디렉터리의 `borrow.json`) 판독.
    var borrowRecord: @Sendable () -> BorrowRecordRead
    /// 금고 슬러그 하나가 가리키는 신원의 조직 해시. 모르면 `nil`.
    var homeOrgForSlug: @Sendable (_ slug: String) -> String?
    /// 그 계정에 부여된 살아 있는 임대 수. 임대 표를 판정할 수 없으면 `nil`.
    var lentLive: @Sendable (_ accountID: String) -> Int64?
    /// 계정마다 자격의 위치를 답하는 값. 부를 때마다 기록을 새로 읽으므로 발행 한 번에 한 번만 부른다.
    var positions: @Sendable () -> UsageAccountPositions

    /// 금고 풀의 레인 cc 바인딩 한 번의 판독. 차용 중에는 기증자를, 대화형 교체 뒤에는 들어온 예약 계정을
    /// 가리킨다.
    struct Binding: Equatable, Sendable {
        /// 레인에 묶인 계정. 묶임 없음과 판독 실패를 가른다.
        let occupant: LaneOccupant
        /// 바인딩 슬러그가 가리키는 신원의 조직 해시. 모르면 `nil`.
        let homeOrg: String?

        /// 바인딩 슬러그. 풀을 읽지 못했거나 cc 바인딩이 없으면 `nil`.
        var slug: String? {
            if case .bound(let slug) = occupant { return slug }
            return nil
        }
    }

    /// 운영 원천. 차용 명령과 같은 자리(홈의 `.claude-cc` 아래 볼트와 정책 설정, 라우터 임대 표)를 읽기만 한다.
    /// 정책 설정 파일은 설정 파일 위치 함수가 계정 홈에서 낸 URL 하나이고, 차용 스위치와 자동 대여 효력이 그
    /// 파일을 함께 읽는다.
    static func production(_ environment: UsageEnvironment) -> LendingSources {
        let home = URL(fileURLWithPath: environment.inventory.home, isDirectory: true)
        let ccLane = home.appendingPathComponent(".claude-cc", isDirectory: true)
        let laneConfigRoots = EngineEnv.laneConfigRoots(accountHome: home)
        let vault = EngineEnv(vaultRoot: ccLane.appendingPathComponent("vault", isDirectory: true),
                              runStateRoot: environment.usageDirectory,
                              laneConfigRoots: laneConfigRoots).vault
        let policyConfig = FeatureSwitch.policyConfigFile(accountHome: home)
        let borrowSwitch = BorrowSwitch(file: policyConfig)
        let autoLending = FeatureSwitch(feature: .autoLending, file: policyConfig)
        let inventory = BorrowInventoryFile(environment: environment.inventory)
        let table = BorrowAssembly.leaseTable(environment)
        let records = BorrowRecordFile(url: environment.usageDirectory.appendingPathComponent("borrow.json"))
        let owners = UsageSlotOwnerReader(borrowRecord: records, layout: vault, laneConfigRoots: laneConfigRoots)
        return LendingSources(
            borrowEnabled: { borrowSwitch.isEnabled() },
            autoLendingEffective: { autoLending.isEffective() },
            borrowInventory: { inventory.accounts() },
            binding: {
                let occupant = LaneOccupant(pool: BorrowVaultPool(layout: vault).read(), lane: .cc)
                guard case .bound(let slug) = occupant else { return Binding(occupant: occupant, homeOrg: nil) }
                return Binding(occupant: occupant, homeOrg: BorrowVaultHomeOrg(layout: vault).orgHash(homeSlug: slug))
            },
            borrowRecord: { records.read() },
            homeOrgForSlug: { slug in BorrowVaultHomeOrg(layout: vault).orgHash(homeSlug: slug) },
            lentLive: { accountID in
                switch table.read() {
                case .undecidable:
                    return nil
                case .table(let leases):
                    return Int64(leases.filter {
                        $0.kind == "grant" && $0.account == accountID && RouterLeaseTable.isLive($0, probe: table.probe)
                    }.count)
                }
            },
            positions: { owners.positions() })
    }
}

/// 계정마다 5시간 한도의 유효 상태를 정한다. I/O 가 없다 — 판정 결과와 판독 값은 발행기가 잠금 안에서 읽어 넘긴다.
///
/// 인벤토리 `five_hour_limit` 가 `unlimited`·`limited` 면 그 값(`manual`), 아니면 그 계정 조직의 판정
/// (`auto`)이다. cc 행의 계정이 파킹됐으면 행의 사용률과 조직이 그 계정 것이므로 다른 행처럼 자신의 상태를
/// 싣는다. 파킹이 아닌 cc 행은 조직이 홈 조직과 같으면 홈 슬러그와 id 가 같은 cc 행 아닌 행의 유효 상태를 싣고,
/// 그런 행이 없을 때만 자신의 수동 지정을 쓴다. 조직이 홈 조직과 다르면 기증자 행의 유효 상태를 싣는다. 홈
/// 조직이나 cc 행의 조직을 모르면 차용 여부를 가를 수 없으므로 cc 행의 수동 지정을 쓰지 않는다. 경고 줄은 계정
/// id 와 값 토큰만 싣고 조직 해시는 싣지 않는다.
enum FiveHourLimitComposer {
    /// 차용 여부를 가르는 홈 조직, 그 조직을 읽은 홈 슬러그, 차용 기록의 기증자.
    struct Home: Equatable, Sendable {
        /// 홈 조직 해시. 모르면 `nil`.
        let orgHash: String?
        /// 홈 조직 해시를 읽은 슬러그. 모르면 `nil`.
        let slug: String?
        /// 유효한 차용 기록의 기증자 id. 기록이 없거나 기증자가 없으면 `nil`.
        let donorID: String?
    }

    /// 홈 조직 해시와 홈 슬러그를 정한다. 유효한 차용 기록(`home` 이 있는 기록)이면 그 `home` 슬러그에서,
    /// 기록이 없거나 `home` 이 없는 기록이면 바인딩에서 읽는다. 기록이 손상이면 둘 다 모른다.
    static func home(record: BorrowRecordRead, binding: LendingSources.Binding,
                     homeOrgForSlug: (String) -> String?) -> Home {
        switch record {
        case .valid(let borrow):
            guard let slug = borrow.home else {
                return Home(orgHash: binding.homeOrg, slug: binding.slug, donorID: nil)
            }
            return Home(orgHash: homeOrgForSlug(slug), slug: slug, donorID: borrow.donor?.id)
        case .absent:
            return Home(orgHash: binding.homeOrg, slug: binding.slug, donorID: nil)
        case .corrupt:
            return Home(orgHash: nil, slug: nil, donorID: nil)
        }
    }

    /// 문서의 계정마다 유효 상태를 단다. `laneConfigDir` 는 대여 등록 행의 `config_dir` 이고, 없으면 cc 행은
    /// id `cc` 인 행이다.
    static func compose(_ document: UsageDocument, inventory: [InventoryAccount],
                        verdicts: FiveHourLimitRecorder.Outcome, home: Home,
                        laneConfigDir: String?, positions: UsageAccountPositions) -> (UsageDocument, [String]) {
        var warnings: [String] = []
        let settings = Dictionary(inventory.map { ($0.id, $0.fiveHourLimit) }, uniquingKeysWith: { first, _ in first })
        let ccIndex = laneConfigDir.flatMap { dir in document.accounts.firstIndex { $0.configDir == dir } }
            ?? document.accounts.firstIndex { $0.id == LaneID.cc.rawValue }

        func auto(_ account: UsageAccount) -> FiveHourLimit {
            FiveHourLimit(state: verdicts.state(of: account.orgHash?.value), source: .auto)
        }
        func effective(_ account: UsageAccount) -> FiveHourLimit {
            let setting = settings[account.id] ?? .auto
            guard let manual = state(of: setting) else { return auto(account) }
            if manual == .unlimited, verdicts.state(of: account.orgHash?.value) == .limited {
                warnings.append("five-hour-limit-manual-disagrees \(account.id) manual=unlimited auto=limited — "
                                + "수동 지정을 쓴다")
            }
            return FiveHourLimit(state: manual, source: .manual)
        }

        var accounts = document.accounts
        for index in accounts.indices where index != ccIndex {
            accounts[index].fiveHourLimit = effective(accounts[index])
        }
        if let ccIndex {
            let cc = accounts[ccIndex]
            if let account = inventory.first(where: { $0.id == cc.id }), positions.owner(of: account) == .parked {
                accounts[ccIndex].fiveHourLimit = effective(cc)
            } else if let ccOrg = cc.orgHash?.value, let homeOrg = home.orgHash {
                if ccOrg == homeOrg {
                    let homeRow = home.slug.flatMap { slug in
                        accounts.indices.first { $0 != ccIndex && accounts[$0].id == slug }
                    }
                    if let homeRow {
                        let setting = settings[cc.id] ?? .auto
                        if setting != .auto {
                            warnings.append("five-hour-limit-manual-superseded \(cc.id) manual=\(setting.rawValue) "
                                            + "carried=\(accounts[homeRow].id) — "
                                            + "홈 슬러그가 가리키는 행의 상태를 실어 cc 행의 수동 지정을 쓰지 않았다")
                        }
                        accounts[ccIndex].fiveHourLimit = accounts[homeRow].fiveHourLimit
                    } else {
                        accounts[ccIndex].fiveHourLimit = effective(cc)
                    }
                } else {
                    let donor = home.donorID.flatMap { id in
                        accounts.indices.first { $0 != ccIndex && accounts[$0].id == id }
                    } ?? accounts.indices.first { $0 != ccIndex && accounts[$0].orgHash?.value == ccOrg }
                    accounts[ccIndex].fiveHourLimit = donor.map { accounts[$0].fiveHourLimit } ?? auto(cc)
                }
            } else {
                let setting = settings[cc.id] ?? .auto
                if setting != .auto {
                    warnings.append("five-hour-limit-manual-unused \(cc.id) manual=\(setting.rawValue) — "
                                    + "홈 조직이나 cc 행의 조직을 몰라 차용 여부를 가를 수 없어 수동 지정을 쓰지 않았다")
                }
                accounts[ccIndex].fiveHourLimit = auto(cc)
            }
        }
        return (UsageDocument(writtenAtEpoch: document.writtenAtEpoch,
                              publishIntervalSeconds: document.publishIntervalSeconds, accounts: accounts), warnings)
    }

    /// 수동 지정의 상태. `auto` 는 지정이 아니다.
    private static func state(of setting: FiveHourLimitSetting) -> FiveHourLimitState? {
        switch setting {
        case .auto: return nil
        case .unlimited: return .unlimited
        case .limited: return .limited
        }
    }
}

private extension Duration {
    var publisherSeconds: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
