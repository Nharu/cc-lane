import Darwin
import Foundation

/// `cc-lane lease acquire|release|list` 와 `cc-lane run` 의 판정 핵심.
///
/// 동사마다 stdout 줄·stderr 줄·종료 코드를 동기로 돌려준다. CLI 는 인자를 읽고, 이 결과를 찍고, `run` 이면
/// exec 만 한다. 환경 값은 CLI 가 읽어 넘긴다 — Kit 은 프로세스 환경을 읽지 않는다.
///
/// 모든 동사는 인자 해석 바로 뒤, holder 검사와 모든 파일 읽기·쓰기 앞에 차용 CLI 와 같은 환경 대조를 거친다.
/// 셸의 `XDG_STATE_HOME`·`XDG_CONFIG_HOME` 이 launchd 사용자 문맥의 값이나 메뉴바 앱이 시작할 때 남긴 값과
/// 다르면, 이 명령이 쓰는 실행 임대 표를 앱의 차용·퇴역·스케줄러가 보지 않으므로 아무것도 읽거나 쓰지 않는다.
///
/// 쓰는 동사는 실행 임대 표의 잠금 구간 하나에서 고르기 → 쓰기 → 다시 읽기를 한다. 쓰고 나서 차용 기록과
/// 인벤토리를 다시 읽어, 그 계정이 그사이 거부 목록에 들었으면 자기 임대를 지운다. 차용 입장도 의도를 쓴 뒤
/// 임대 표를 읽으므로 적어도 한쪽은 다른 쪽을 본다.
package struct RunnerCommandCore: Sendable {
    /// 한 동사의 결과.
    package struct Report: Equatable, Sendable {
        package var out: [String] = []
        package var err: [String] = []
        package var exit: Int32 = RunnerExit.success
    }

    /// exec 직전의 실행. CLI 는 ``notices`` 를 stderr 에 낸 뒤 ``variables`` 를 환경에 넣고 exec 한다.
    package struct RunLaunch: Equatable, Sendable {
        package let lease: String
        package let account: String
        package let configDir: String
        /// 공유 안내 같은 stderr 줄.
        package let notices: [String]

        /// 넣을 환경 변수. `CLAUDE_CONFIG_DIR` 는 물려받은 값을 덮어쓴다.
        package var variables: [(name: String, value: String)] {
            [("CLAUDE_CONFIG_DIR", configDir), ("CC_LANE_LEASE", lease), ("CC_LANE_ACCOUNT", account)]
        }
    }

    static let grantSchema = "cc-lane-lease-grant v1"
    static let recordFileName = "borrow.json"

    let environment: UsageEnvironment
    let xdgStateHome: String?
    let xdgConfigHome: String?
    let launchd: @Sendable (String) -> BorrowCommandCore.LaunchdValue
    let app: @Sendable () -> BorrowAppEnvironmentRead
    let probe: any ProcessProbing
    let selfPID: pid_t
    let bootEpoch: @Sendable () -> Int64?
    let now: @Sendable () -> Int64
    let lockBudget: Duration
    /// 임대를 쓴 뒤 다시 읽기 직전에 불린다. 시험이 그 틈에 차용 기록이나 인벤토리를 바꾼다.
    let afterWrite: @Sendable (RunnerLease) -> Void

    /// 운영 초기화. 커널에 직접 묻고, 잠금 예산은 같은 모듈의 다른 저장소와 같은 5초다.
    package init(environment: UsageEnvironment, xdgStateHome: String?, xdgConfigHome: String?,
                 launchd: @escaping @Sendable (String) -> BorrowCommandCore.LaunchdValue,
                 app: @escaping @Sendable () -> BorrowAppEnvironmentRead, selfPID: Int32) {
        self.init(environment: environment, xdgStateHome: xdgStateHome, xdgConfigHome: xdgConfigHome,
                  launchd: launchd, app: app, probe: SystemProcessProbe(), selfPID: selfPID,
                  bootEpoch: { BootClock.epochSecond() }, now: { Int64(Date().timeIntervalSince1970) })
    }

    init(environment: UsageEnvironment, xdgStateHome: String?, xdgConfigHome: String?,
         launchd: @escaping @Sendable (String) -> BorrowCommandCore.LaunchdValue,
         app: @escaping @Sendable () -> BorrowAppEnvironmentRead, probe: any ProcessProbing, selfPID: pid_t,
         bootEpoch: @escaping @Sendable () -> Int64?, now: @escaping @Sendable () -> Int64,
         lockBudget: Duration = .seconds(5), afterWrite: @escaping @Sendable (RunnerLease) -> Void = { _ in }) {
        self.environment = environment
        self.xdgStateHome = xdgStateHome
        self.xdgConfigHome = xdgConfigHome
        self.launchd = launchd
        self.app = app
        self.probe = probe
        self.selfPID = selfPID
        self.bootEpoch = bootEpoch
        self.now = now
        self.lockBudget = lockBudget
        self.afterWrite = afterWrite
    }

    private var inventory: InventoryEnvironment { environment.inventory }
    private var recordFile: URL { environment.usageDirectory.appendingPathComponent(Self.recordFileName) }

    private var runnerTable: RunnerLeaseTable {
        RunnerLeaseTable(directory: inventory.runnerLeasesDirectory, probe: probe, bootEpoch: bootEpoch,
                         lockBudget: lockBudget)
    }

    // MARK: acquire

    /// `lease acquire`. `holder` 는 `--holder` 의 원문이다. 없거나 정수가 아니면 사용법 오류(2)다.
    package func acquire(holder: String?, account: String?, label: String?, json: Bool) -> Report {
        guard let holder else { return Self.usage("lease acquire 에는 --holder <pid> 가 필요하다") }
        guard let pid = pid_t(holder) else { return Self.usage("--holder 는 정수 pid 여야 한다: \(holder)") }
        if let lines = preflight() { return Self.refuse(.environmentMismatch, code: RunnerExit.refused, extra: lines) }
        if let label, Self.hasControl(label) { return Self.refuse(.controlCharacter, code: RunnerExit.refused) }
        guard pid > 1, pid != selfPID, probe.isAlive(pid), let start = probe.startEpochSecond(of: pid) else {
            return Self.refuse(.badHolder, code: RunnerExit.refused)
        }
        switch grant(holders: [RunnerLease.Holder(pid: pid, startEpoch: start)], via: .acquire, named: account,
                     label: label) {
        case .failure(let refusal):
            return Self.refuse(refusal, code: refusal.leaseCode)
        case .success(let granted):
            var report = Report(err: granted.notices)
            if json {
                var object = JSONObject()
                object.set("schema", .mint(Self.grantSchema))
                object.set("lease", .mint(granted.lease.id))
                object.set("account", .mint(granted.lease.account))
                object.set("config_dir", .mint(granted.lease.configDir))
                report.out = [Self.compact(.object(object))]
            } else {
                report.out = ["CC_LANE_LEASE=\(granted.lease.id)", "CC_LANE_ACCOUNT=\(granted.lease.account)",
                              "CLAUDE_CONFIG_DIR=\(granted.lease.configDir)"]
            }
            return report
        }
    }

    // MARK: release

    /// `lease release`. 그 id 의 기록을 지우고 아무것도 내지 않는다. 없는 id 도 성공이다.
    package func release(id: String) -> Report {
        guard RunnerLease.isWellFormedID(id) else { return Self.usage("임대 id 는 소문자 16진 32자다: \(id)") }
        if let lines = preflight() { return Self.refuse(.environmentMismatch, code: RunnerExit.refused, extra: lines) }
        do throws(RunnerLeaseTableError) {
            try runnerTable.withLock { writer throws(RunnerLeaseTableError) in try writer.remove(id: id) }
            return Report()
        } catch {
            let refusal = Self.refusal(error)
            return Self.refuse(refusal, code: refusal.leaseCode)
        }
    }

    // MARK: list

    /// 산 임대 한 줄.
    struct ListRow: Equatable {
        let account: String
        /// `run` | `acquire` | `router-grant` | `router-wait`.
        let kind: String
        /// 실행 임대 id 또는 라우터 `run_id`.
        let id: String
        let holders: [String]
        let label: String?
    }

    /// `lease list`. 잠금을 잡지 않고 지우지도 않는다. 한 표라도 판정할 수 없으면 읽을 수 있는 행을 낸 뒤 1 이다.
    package func list(json: Bool) -> Report {
        if let lines = preflight() { return Self.refuse(.environmentMismatch, code: RunnerExit.refused, extra: lines) }
        var rows: [ListRow] = []
        var faults: [RunnerRefusal] = []
        switch runnerTable.read() {
        case .table(let leases):
            for lease in leases where RunnerLiveness.isLive(lease, probe: probe) {
                rows.append(ListRow(account: lease.account, kind: lease.via.rawValue, id: lease.id,
                                    holders: lease.holders.map { String($0.pid) }, label: lease.label))
            }
        case .undecidable(let fault):
            faults.append(.tableUndecidable(path: fault.path, detail: fault.describe))
        }
        switch RouterLeaseTable.production(inventory, probe: probe, bootEpoch: bootEpoch).read() {
        case .table(let leases):
            for lease in leases where RouterLeaseTable.isLive(lease, probe: probe) {
                rows.append(ListRow(account: lease.account, kind: "router-" + lease.kind, id: lease.runID,
                                    holders: lease.holders.map { $0.pid.map { String($0) } ?? "?" }, label: nil))
            }
        case .undecidable(let fault):
            faults.append(.tableUndecidable(path: Self.path(of: fault), detail: nil))
        }
        rows.sort { ($0.account, $0.kind, $0.id) < ($1.account, $1.kind, $1.id) }
        var report = Report()
        if json {
            report.out = [Self.compact(.array(rows.map(Self.json)))]
        } else {
            report.out = rows.map { row in
                [row.account, row.kind, row.id, row.holders.joined(separator: ","), row.label ?? ""]
                    .joined(separator: "\t")
            }
        }
        if !faults.isEmpty {
            report.err = faults.flatMap(\.lines)
            report.exit = RunnerExit.refused
        }
        return report
    }

    private static func json(_ row: ListRow) -> JSONValue {
        var object = JSONObject()
        object.set("account", .mint(row.account))
        object.set("kind", .mint(row.kind))
        object.set("id", .mint(row.id))
        object.set("holders", .array(row.holders.map { Int64($0).map(JSONValue.mint) ?? .null }))
        object.set("label", row.label.map(JSONValue.mint) ?? .null)
        return .object(object)
    }

    // MARK: run

    /// `run`. 자기 pid 를 holder 로 임대를 쓰고 `exec` 를 부른다.
    ///
    /// `exec` 는 성공하면 돌아오지 않는다. 돌아오면 그 값은 `errno` 이고, 임대를 지운 뒤 `ENOENT` 면 127, 그 밖은
    /// 126 이다. exec 전의 거부는 사람이 필요하면 125, 기다리면 풀릴 수 있으면 75 다.
    package func run(account: String?, label: String?, exec: (RunLaunch) -> Int32) -> Report {
        if let lines = preflight() {
            return Self.refuse(.environmentMismatch, code: RunnerExit.runRefused, extra: lines)
        }
        if let label, Self.hasControl(label) { return Self.refuse(.controlCharacter, code: RunnerExit.runRefused) }
        guard let start = probe.startEpochSecond(of: selfPID) else {
            return Self.refuse(.badHolder, code: RunnerExit.runRefused)
        }
        switch grant(holders: [RunnerLease.Holder(pid: selfPID, startEpoch: start)], via: .run, named: account,
                     label: label) {
        case .failure(let refusal):
            return Self.refuse(refusal, code: refusal.runCode)
        case .success(let granted):
            let code = exec(RunLaunch(lease: granted.lease.id, account: granted.lease.account,
                                      configDir: granted.lease.configDir, notices: granted.notices))
            let refusal: RunnerRefusal = code == ENOENT ? .notFound : .notExecutable
            var report = Self.refuse(refusal, code: refusal.runCode)
            do throws(RunnerLeaseTableError) {
                try runnerTable.withLock { writer throws(RunnerLeaseTableError) in
                    try writer.remove(id: granted.lease.id)
                }
            } catch {
                report.err += Self.refusal(error).lines
            }
            return report
        }
    }

    // MARK: 잠금 구간

    private struct Granted {
        let lease: RunnerLease
        let notices: [String]
    }

    /// 잠금 구간 하나에서 고르고, 쓰고, 다시 읽는다.
    private func grant(holders: [RunnerLease.Holder], via: RunnerLease.Via, named: String?,
                       label: String?) -> Result<Granted, RunnerRefusal> {
        do throws(RunnerLeaseTableError) {
            return try runnerTable.withLock { writer throws(RunnerLeaseTableError) in
                try grantLocked(writer, holders: holders, via: via, named: named, label: label)
            }
        } catch {
            return .failure(Self.refusal(error))
        }
    }

    private func grantLocked(_ writer: RunnerLeaseWriter, holders: [RunnerLease.Holder], via: RunnerLease.Via,
                             named: String?, label: String?) throws(RunnerLeaseTableError) -> Result<Granted, RunnerRefusal> {
        let occupancy: [String: Int]
        switch counts(writer.read()) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let value): occupancy = value
        }
        var excluded: Set<String> = []
        var last: RunnerRefusal = .noCandidate
        // 고른 계정이 다시 읽기에서 거부되면 그 그룹을 빼고 한 번만 다시 고른다.
        for _ in 0..<2 {
            let state: (accounts: [InventoryAccount], donors: Set<String>)
            switch readState() {
            case .failure(let refusal): return .failure(refusal)
            case .success(let value): state = value
            }
            let outcome: AccountPicker.Outcome
            if let named {
                outcome = AccountPicker.judge(named, accounts: state.accounts, donors: state.donors)
            } else {
                outcome = AccountPicker.choose(accounts: state.accounts,
                                               usage: BorrowUsageFile(url: environment.usageFile).read(),
                                               donors: state.donors, occupancy: occupancy, excluded: excluded,
                                               now: now())
            }
            let chosen: InventoryAccount
            switch outcome {
            case .refused(let refusal): return .failure(refusal)
            case .account(let account): chosen = account
            }
            guard !Self.hasControl(chosen.id), !Self.hasControl(chosen.configDir) else {
                return .failure(.controlCharacter)
            }
            let lease = RunnerLease(id: RunnerLease.newID(), account: chosen.id, configDir: chosen.configDir,
                                    holders: holders, acquiredAtEpoch: now(), via: via, label: label)
            try writer.write(lease)
            afterWrite(lease)

            let verdict: AccountPicker.Outcome
            switch readState() {
            case .failure(let refusal):
                try writer.remove(id: lease.id)
                return .failure(refusal)
            case .success(let again):
                verdict = AccountPicker.judge(chosen.id, accounts: again.accounts, donors: again.donors)
            }
            if case .account(let current) = verdict, current.configDir == chosen.configDir {
                let shared = named == nil ? 0 : occupancy[chosen.id] ?? 0
                let notices = shared > 0 ? [Self.sharedNotice(account: chosen.id, count: shared)] : []
                return .success(Granted(lease: lease, notices: notices))
            }
            try writer.remove(id: lease.id)
            if case .refused(let refusal) = verdict {
                if named != nil { return .failure(refusal) }
                last = refusal
                excluded.insert(chosen.id)
            }
        }
        return .failure(last)
    }

    /// 인벤토리와 차용 기록을 읽어 계정 목록과 기증자 그룹을 낸다.
    private func readState() -> Result<(accounts: [InventoryAccount], donors: Set<String>), RunnerRefusal> {
        guard let accounts = BorrowInventoryFile(environment: inventory).accounts() else {
            return .failure(.inventoryUnreadable(path: inventory.inventoryFile.path))
        }
        let record: BorrowRecord?
        switch BorrowRecordFile(url: recordFile).read() {
        case .absent: record = nil
        case .valid(let value): record = value
        case .corrupt: return .failure(.recordUnreadable(path: recordFile.path))
        }
        return .success((accounts, AccountPicker.donorGroup(record, accounts: accounts)))
    }

    /// 계정마다 산 라우터 `grant` 와 산 실행 임대의 합. 셈은 ``LeaseOccupancy`` 와 같다.
    private func counts(_ runner: RunnerLeaseTableRead) -> Result<[String: Int], RunnerRefusal> {
        let runnerLeases: [RunnerLease]
        switch runner {
        case .undecidable(let fault): return .failure(.tableUndecidable(path: fault.path, detail: fault.describe))
        case .table(let leases): runnerLeases = leases
        }
        let routerLeases: [RouterLease]
        switch RouterLeaseTable.production(inventory, probe: probe, bootEpoch: bootEpoch).read() {
        case .undecidable(let fault): return .failure(.tableUndecidable(path: Self.path(of: fault), detail: nil))
        case .table(let leases): routerLeases = leases
        }
        var counts: [String: Int] = [:]
        for lease in routerLeases where lease.kind == "grant" && RouterLeaseTable.isLive(lease, probe: probe) {
            counts[lease.account, default: 0] += 1
        }
        for lease in runnerLeases where RunnerLiveness.isLive(lease, probe: probe) {
            counts[lease.account, default: 0] += 1
        }
        return .success(counts)
    }

    // MARK: 환경 대조

    private func preflight() -> [String]? {
        BorrowCommandCore.environmentPreflight(stateHome: xdgStateHome, configHome: xdgConfigHome, launchd: launchd,
                                               app: app())
    }

    // MARK: 문구

    /// 지정한 계정을 이미 다른 실행이나 라우터 부여가 쓸 때의 안내.
    static func sharedNotice(account: String, count: Int) -> String {
        "cc-lane: \(account) 는 이미 실행 \(count)건이 쓰고 있다 — 함께 쓴다"
    }

    private static func usage(_ message: String) -> Report {
        Report(err: ["cc-lane: \(message)"], exit: RunnerExit.usage)
    }

    private static func refuse(_ refusal: RunnerRefusal, code: Int32, extra: [String] = []) -> Report {
        Report(err: refusal.lines + extra, exit: code)
    }

    private static func refusal(_ error: RunnerLeaseTableError) -> RunnerRefusal {
        switch error {
        case .lockTimeout(let path):
            return .lockTimeout(path: path)
        case .lockFailed(let path, _), .directoryCreateFailed(let path, _), .notADirectory(let path),
             .writeFailed(let path, _), .removeFailed(let path, _):
            return .tableUndecidable(path: path, detail: nil)
        case .invalidRecord, .malformedID:
            return .tableUndecidable(path: nil, detail: nil)
        }
    }

    private static func path(of fault: RouterLeaseFault) -> String {
        switch fault {
        case .notADirectory(let path), .directoryUnreadable(let path, _), .entryUnreadable(let path),
             .invalidRecord(let path, _), .runnerTable(let path, _):
            return path
        }
    }

    static func hasControl(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    private static func compact(_ value: JSONValue) -> String {
        String(decoding: CanonJSON.encodeToData(value, .compact), as: UTF8.self)
    }
}
