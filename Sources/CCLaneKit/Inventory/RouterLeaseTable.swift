import Darwin
import Foundation

/// cc-cmds 라우터 임대 기록 하나에서 은퇴 판정이 쓰는 필드.
struct RouterLease: Equatable, Sendable {
    /// 기록의 `run_id`·`lineage` 필드. 파일 이름은 이 둘의 인코딩이라 사람이 읽을 이름은 필드 쪽이다.
    let runID: String
    let lineage: String
    /// 라우터가 쓰는 값은 `grant`(부여)와 `wait`(대기 예약)다. 판독은 비어 있지 않은 문자열이면 받는다.
    let kind: String
    /// 임대가 겨냥한 인벤토리 계정 id. 검증이 비어 있지 않음을 이미 확인한 값이다.
    ///
    /// 차용의 그룹 판정이 디렉터리와 함께 이 값을 본다 — 라우터는 계정 단위로 부여하므로, 디렉터리
    /// 철자만 보면 같은 계정을 다른 철자로 겨냥한 임대를 놓친다.
    let account: String
    /// **축자 문자열이다.** 빈 문자열일 수 있고, 그런 기록은 어느 디렉터리도 겨냥하지 않는다.
    let configDir: String
    let holders: [Holder]
    /// 이 기록을 읽은 바로 그 파일의 수정 시각(epoch 초). 라우터는 임대를 언제나 임시 파일 뒤 이름 바꾸기로
    /// 쓰므로 마지막 쓰기 시각이다. 일반 파일이 아니라 재지 못했으면 `nil` 이고, 그런 `grant` 는 견디지 않는다.
    let modifiedAtEpoch: Int64?

    struct Holder: Equatable, Sendable {
        /// `pid_t` 로 옮길 수 없는 정수면 `nil` — 죽음을 증명할 근거가 없으므로 살아 있는 쪽으로 읽힌다.
        let pid: pid_t?
        /// 라우터가 `TZ=UTC0` 의 `ps -o lstart=` 로 찍은 지문.
        let fingerprint: String
    }
}

/// 라우터 임대 표를 판정할 수 없는 이유.
enum RouterLeaseFault: Equatable, Sendable {
    case notADirectory(path: String)
    case directoryUnreadable(path: String, errno: Int32)
    /// 읽지 못했거나 비었거나 JSON 이 아닌 임대 파일이 부팅 뒤에 있다(부팅 시각을 모르면 언제든).
    case entryUnreadable(path: String)
    /// JSON 이지만 라우터가 거부하는 기록이다. `why` 는 라우터의 사유 토큰 그대로다.
    case invalidRecord(path: String, why: String)
    /// cc-lane 의 실행 임대 표를 판정할 수 없다. `path` 는 막은 디렉터리나 파일이고, `why` 는 사람용 문구
    /// (파일 결함이면 그 파일의 격리 명령을 함께 싣는다)다.
    case runnerTable(path: String, why: String)
}

enum RouterLeaseTableRead: Equatable, Sendable {
    case table([RouterLease])
    /// 표 전체를 믿을 수 없다. **닫힌 실패다** — 라우터도 이런 표를 깨짐으로 보고 새 부여를 멈춘다.
    case undecidable(RouterLeaseFault)
}

enum RouterLeaseVerdict: Equatable, Sendable {
    case allow
    /// 살아 있는 임대나 대기 예약이 그 디렉터리를 겨냥한다.
    case refusedLiveLease(run: String, lineage: String, kind: String)
    /// cc-lane 의 살아 있는 실행 임대가 그 대상을 겨냥한다. `label` 은 임대에 붙은 사람용 이름이다.
    case refusedRunnerLease(id: String, label: String?)
    case refusedUndecidable(RouterLeaseFault)
}

/// 기증 후보 그룹을 겨냥한 살아 있는 임대의 분류.
enum RouterLeaseClassification: Equatable, Sendable {
    /// 그룹을 겨냥한 살아 있는 기록이 없다.
    case free
    /// 살아 있는 기록이 모두 `grant` 이고 모두 경계보다 엄격히 먼저 쓰였다. `members` 는 그 `grant` 를 쥔
    /// (계정 id, 기록의 `config_dir`) 짝이다.
    case agedGrants(members: [BorrowGroupMember])
    /// 경계 이후에 쓰였거나 수정 시각을 모르는 `grant` 가 있다. 경계가 없으면 `grant` 하나로 이것이다.
    case youngGrant
    /// 살아 있는 대기 예약이 있다.
    case liveWait
    /// cc-lane 의 살아 있는 실행 임대가 그룹을 겨냥한다. 실행 임대에는 경계가 걸리지 않는다 — 나이와
    /// 디렉터리의 한가함과 상관없이 쥔 계정이다.
    case runnerHeld
    /// 표(라우터 표나 실행 임대 표)를 판정할 수 없거나, 종류가 `grant` 도 `wait` 도 아닌 살아 있는 기록이 있다.
    case undecidable
}

/// cc-cmds 라우터가 쓰는 기기 전역 임대 표를 **읽기 전용으로** 읽는다.
///
/// 라우터(`plugins/cc-cmds/orchestrator/route.sh`)는 계보 하나를 `<enc(run_id)>+<enc(lineage)>.lease` 파일
/// 하나에 싣고 보유 프로세스를 `holders[{pid, fp}]` 로 적는다. 이 판독은 라우터 자신의 판독
/// (`route__table_read`·`rt_lease_why`·`route__lease_is_live`)과 같은 규칙을 따른다 — 나열 집합, 기록
/// 검증 순서와 사유 토큰, 사라진 파일과 부팅 이전 파일의 처분, 「보유자 하나라도 살아 있으면 산다」.
/// 두 판독이 갈리면 한쪽이 살아 있는 임대를 못 보거나 죽은 임대에 영구히 막힌다.
///
/// 쓰지도 지우지도 않고, 라우터의 락 디렉터리(`.lock`)도 잡지 않는다.
///
/// 선택 멤버 ``runner`` 가 있으면 ``admit(directory:)``·``admit(group:toleratingGrantsWrittenBy:heldBy:)``·
/// ``classify(group:toleratingGrantsWrittenBy:)`` 세 판정이 cc-lane 의 실행 임대 표를 라우터 표보다 먼저 본다 —
/// 판정할 수 없으면 판정 불가이고, 대상을 겨냥한 산 실행 임대가 있으면 걸림이다. 그 밖에는 라우터 판정이
/// 그대로 나온다. ``read()`` 는 라우터 표만 돌려주므로 라우터 표만 세는 대여 판정은 실행 임대 표와 떨어져 있다.
/// 운영 코드는 ``production(_:probe:bootEpoch:)`` 로만 만든다.
struct RouterLeaseTable: Sendable {
    static let schema = "cc-cmds-lease v1"
    static let fileSuffix = ".lease"

    let leasesDirectory: URL
    let probe: any ProcessProbing
    /// 부팅 시각(epoch 초). 모르면 `nil` 이고, 그러면 부팅 이전 파일 건너뛰기가 없다.
    let bootEpoch: @Sendable () -> Int64?
    /// 라우터 판정보다 먼저 보는 실행 임대 표. `nil` 이면 실행 임대를 보지 않는다.
    let runner: RunnerLeaseTable?

    init(leasesDirectory: URL, probe: any ProcessProbing, bootEpoch: @escaping @Sendable () -> Int64?,
         runner: RunnerLeaseTable? = nil) {
        self.leasesDirectory = leasesDirectory
        self.probe = probe
        self.bootEpoch = bootEpoch
        self.runner = runner
    }

    /// 운영의 임대 판독. 인벤토리 환경의 라우터 임대 디렉터리와 실행 임대 디렉터리를 함께 본다.
    static func production(_ inventory: InventoryEnvironment, probe: any ProcessProbing,
                           bootEpoch: @escaping @Sendable () -> Int64?) -> RouterLeaseTable {
        RouterLeaseTable(leasesDirectory: inventory.leasesDirectory, probe: probe, bootEpoch: bootEpoch,
                         runner: RunnerLeaseTable(directory: inventory.runnerLeasesDirectory, probe: probe,
                                                  bootEpoch: bootEpoch))
    }

    /// 실행 임대 표의 판정.
    private enum RunnerCheck {
        /// 대상을 겨냥한 산 실행 임대가 없다(표가 없거나 비었거나 ``runner`` 가 `nil` 인 경우 포함).
        case clear
        case held(RunnerLease)
        case undecidable(RouterLeaseFault)
    }

    /// 계정 id 나 디렉터리가 `ids`·`directories` 중 하나와 같은 첫 산 실행 임대. 표의 순서를 지킨다.
    private func runnerCheck(ids: Set<String>, directories: [URL]) -> RunnerCheck {
        guard let runner else { return .clear }
        switch runner.read() {
        case .undecidable(let fault):
            return .undecidable(.runnerTable(path: fault.path, why: fault.describe))
        case .table(let leases):
            for lease in leases where RunnerLiveness.isLive(lease, probe: probe) {
                let accountHit = ids.contains(lease.account)
                let directoryHit = directories.contains { LeaseDirectoryMatch.isSameDirectory(lease.configDir, $0) }
                if accountHit || directoryHit { return .held(lease) }
            }
            return .clear
        }
    }

    private func runnerCheck(group: [BorrowGroupMember]) -> RunnerCheck {
        runnerCheck(ids: Set(group.map(\.id)), directories: group.map { URL(fileURLWithPath: $0.configDir) })
    }

    /// 그 디렉터리를 겨냥한 살아 있는 기록이 있으면 거부한다. 판정할 때마다 표를 새로 읽는다.
    func admit(directory: URL) -> RouterLeaseVerdict {
        switch runnerCheck(ids: [], directories: [directory]) {
        case .undecidable(let fault): return .refusedUndecidable(fault)
        case .held(let lease): return .refusedRunnerLease(id: lease.id, label: lease.label)
        case .clear: break
        }
        switch read() {
        case .undecidable(let fault):
            return .refusedUndecidable(fault)
        case .table(let leases):
            for lease in leases where !lease.configDir.isEmpty
                && LeaseDirectoryMatch.isSameDirectory(lease.configDir, directory)
                && Self.isLive(lease, probe: probe) {
                return .refusedLiveLease(run: lease.runID, lineage: lease.lineage, kind: lease.kind)
            }
            return .allow
        }
    }

    /// 기증자 그룹의 어느 구성원이든 겨냥한 살아 있는 기록(부여와 대기 모두)이 있으면 거부한다.
    ///
    /// 겨냥의 단위는 계정 id 와 디렉터리 둘이다. 라우터는 계정으로 부여하고 디렉터리는 축자로 적으므로,
    /// 한쪽만 보면 다른 철자의 디렉터리나 다른 계정 이름으로 같은 자리를 겨냥한 임대를 놓친다.
    /// 판정할 때마다 표를 새로 읽는다 — 호출자가 기록을 쓴 **뒤에** 읽어야 양쪽이 서로를 본다.
    ///
    /// 경계 `bound` 가 있으면(2단 기증자) 견딜 수 있는 `grant` 만 통과한다 — 종류가 `grant` 이고, 수정 시각을
    /// 알고 그것이 경계보다 엄격히 이르며, 그 기록의 (계정 id, `config_dir`) 가 `holders`(틱의 센서스가 idle 로
    /// 확인한 구성원) 안의 짝과 같다. 입장의 그룹은 컨트롤러가 센서스한 그룹보다 넓을 수 있으므로 그 집합
    /// 밖의 구성원이 쥔 `grant` 는 나이와 상관없이 거부한다. 경계가 없으면 살아 있는 기록 하나로 거부한다.
    func admit(group: [BorrowGroupMember], toleratingGrantsWrittenBy bound: Int64? = nil,
               heldBy holders: [BorrowGroupMember] = []) -> RouterLeaseVerdict {
        // 실행 임대는 경계와 보유자 견딤에 걸리지 않는다.
        switch runnerCheck(group: group) {
        case .undecidable(let fault): return .refusedUndecidable(fault)
        case .held(let lease): return .refusedRunnerLease(id: lease.id, label: lease.label)
        case .clear: break
        }
        switch read() {
        case .undecidable(let fault):
            return .refusedUndecidable(fault)
        case .table(let leases):
            for lease in targeting(group, in: leases)
            where !Self.tolerates(lease, bound: bound, holders: holders) {
                return .refusedLiveLease(run: lease.runID, lineage: lease.lineage, kind: lease.kind)
            }
            return .allow
        }
    }

    /// 그룹을 겨냥한 살아 있는 기록을 분류한다. 겨냥의 규칙은 ``admit(group:toleratingGrantsWrittenBy:heldBy:)``
    /// 와 같고, 판정할 때마다 표를 새로 읽는다. 경계 비교는 엄격하다 — 수정 시각은 초 단위로 내림되므로
    /// 경계와 같은 시각은 경계 이후의 쓰기일 수 있다.
    func classify(group: [BorrowGroupMember], toleratingGrantsWrittenBy bound: Int64?) -> RouterLeaseClassification {
        switch runnerCheck(group: group) {
        case .undecidable: return .undecidable
        case .held: return .runnerHeld
        case .clear: break
        }
        switch read() {
        case .undecidable:
            return .undecidable
        case .table(let leases):
            let targeted = targeting(group, in: leases)
            if targeted.contains(where: { !Self.isGrant($0) && !Self.isWait($0) }) { return .undecidable }
            if targeted.contains(where: Self.isWait) { return .liveWait }
            if targeted.isEmpty { return .free }
            guard let bound, targeted.allSatisfy({ ($0.modifiedAtEpoch ?? bound) < bound }) else { return .youngGrant }
            let members = Set(targeted.map { BorrowGroupMember(id: $0.account, configDir: $0.configDir) })
            return .agedGrants(members: members.sorted { ($0.id, $0.configDir) < ($1.id, $1.configDir) })
        }
    }

    /// 그룹의 어느 구성원이든 계정 id 나 디렉터리로 겨냥한 살아 있는 기록. 표의 순서를 지킨다.
    private func targeting(_ group: [BorrowGroupMember], in leases: [RouterLease]) -> [RouterLease] {
        let ids = Set(group.map(\.id))
        let directories = group.map { URL(fileURLWithPath: $0.configDir) }
        return leases.filter { lease in
            guard Self.isLive(lease, probe: probe) else { return false }
            let accountHit = ids.contains(lease.account)
            let directoryHit = !lease.configDir.isEmpty
                && directories.contains { LeaseDirectoryMatch.isSameDirectory(lease.configDir, $0) }
            return accountHit || directoryHit
        }
    }

    /// 경계 아래 입장이 견디는 기록인가. 경계가 없으면 어느 기록도 견디지 않는다.
    private static func tolerates(_ lease: RouterLease, bound: Int64?, holders: [BorrowGroupMember]) -> Bool {
        guard let bound, isGrant(lease), let modified = lease.modifiedAtEpoch, modified < bound else { return false }
        return holders.contains { holder in
            holder.id == lease.account && !lease.configDir.isEmpty
                && LeaseDirectoryMatch.isSameDirectory(lease.configDir, URL(fileURLWithPath: holder.configDir))
        }
    }

    private static func isGrant(_ lease: RouterLease) -> Bool { lease.kind == "grant" }
    private static func isWait(_ lease: RouterLease) -> Bool { lease.kind == "wait" }

    /// 보유자 하나라도 살아 있으면 산다. 보유자 하나의 판정은 ``LeaseLiveness`` 다.
    static func isLive(_ lease: RouterLease, probe: any ProcessProbing) -> Bool {
        lease.holders.contains { holder in
            LeaseLiveness.isLive(LeaseRecord(lineage: lease.lineage, configDir: lease.configDir,
                                             ownerPid: holder.pid, ownerFingerprint: holder.fingerprint),
                                 probe: probe)
        }
    }

    func read() -> RouterLeaseTableRead {
        let path = leasesDirectory.path
        switch FileNode.at(leasesDirectory) {
        case .absent:
            return .table([])
        case .directory, .symlink:
            break
        case .unreadable(let code):
            return .undecidable(.directoryUnreadable(path: path, errno: code))
        case .regularFile, .other:
            return .undecidable(.notADirectory(path: path))
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: path).sorted()
        } catch {
            let code = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? Int(EIO)
            return .undecidable(.directoryUnreadable(path: path, errno: Int32(code)))
        }
        var leases: [RouterLease] = []
        // 라우터의 셸 글롭 `"$t"/*.lease` 와 같은 집합이다. 점 파일(쓰기 중인 임시 파일 `.<key>.lease.tmp.<pid>`,
        // 락 디렉터리 `.lock`)과 격리된 `.quarantine` 은 오르지 않는다.
        for name in names where !name.hasPrefix(".") && name.hasSuffix(Self.fileSuffix) {
            let entry = leasesDirectory.appendingPathComponent(name)
            let key = String(name.dropLast(Self.fileSuffix.count))
            guard let value = Self.parse(entry) else {
                // 나열과 판독 사이에 사라진 파일은 반납된 임대다.
                if case .absent = FileNode.at(entry) { continue }
                // 부팅 전에 마지막으로 쓰인 파일의 보유자는 부팅과 함께 모두 죽었다.
                if let boot = bootEpoch(), let modified = Self.modificationEpoch(entry), modified < boot { continue }
                return .undecidable(.entryUnreadable(path: entry.path))
            }
            // 수정 시각은 파싱이 끝난 **뒤에** 잰다. 그 사이의 교체는 파일을 더 젊게 보이게 할 뿐이고, 읽기 전에
            // 재면 오래된 시각이 새 내용과 짝지어질 수 있다.
            switch Self.validate(value, key: key, modifiedAtEpoch: Self.modificationEpoch(entry)) {
            case .valid(let lease):
                leases.append(lease)
            case .invalid(let why):
                return .undecidable(.invalidRecord(path: entry.path, why: why))
            }
        }
        return .table(leases)
    }

    /// 읽을 수 있고 공백이 아닌 JSON 이면 그 값. 라우터가 `unparsed` 로 모으는 경우가 `nil` 이다.
    static func parse(_ entry: URL) -> JSONValue? {
        guard let data = try? Data(contentsOf: entry),
              data.contains(where: { !Self.isJSONWhitespace($0) })
        else { return nil }
        return try? CanonJSON.parse(data)
    }

    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// 일반 파일의 mtime(epoch 초). 라우터의 mtime 판독이 파일 전용이라 다른 종류는 모른다고 본다.
    static func modificationEpoch(_ url: URL) -> Int64? {
        var info = stat()
        let rc: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return lstat(path, &info)
        }
        guard rc == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Int64(info.st_mtimespec.tv_sec)
    }

    // MARK: 기록 검증

    enum RecordCheck: Equatable {
        case valid(RouterLease)
        /// 라우터 `rt_lease_why` 의 사유 토큰.
        case invalid(String)
    }

    /// 라우터 `rt_lease_why` 와 같은 순서로 같은 사유 토큰을 낸다. `key` 는 파일 이름에서 `.lease` 를 뗀 것이고,
    /// `modifiedAtEpoch` 는 그 값을 읽은 파일의 수정 시각이다.
    static func validate(_ value: JSONValue, key: String, modifiedAtEpoch: Int64?) -> RecordCheck {
        guard case .object(let object) = value else { return .invalid("not-object") }
        guard let schema = InventoryValidator.string(object, "schema"),
              InventoryValidator.scalars(schema) == InventoryValidator.scalars(Self.schema)
        else { return .invalid("schema") }
        guard let kind = nonEmpty(object, "kind") else { return .invalid("kind") }
        guard let run = nonEmpty(object, "run_id"), let lineage = nonEmpty(object, "lineage") else {
            return .invalid("key-fields")
        }
        guard InventoryValidator.scalars(Self.key(run: run, lineage: lineage)) == InventoryValidator.scalars(key) else {
            return .invalid("key-mismatch")
        }
        guard nonEmpty(object, "nonce") != nil else { return .invalid("nonce") }
        guard isInteger(object.get("seq")) else { return .invalid("seq") }
        guard let account = nonEmpty(object, "account"), let configDir = InventoryValidator.string(object, "config_dir") else {
            return .invalid("account")
        }
        guard case .present(.array(let items)) = object.get("holders"), !items.isEmpty else { return .invalid("holders") }
        var holders: [RouterLease.Holder] = []
        for item in items {
            guard case .object(let holder) = item,
                  case .present(.number(let pid)) = holder.get("pid"), isInteger(pid),
                  let fingerprint = nonEmpty(holder, "fp")
            else { return .invalid("holders") }
            holders.append(RouterLease.Holder(pid: pid.doubleValue.flatMap { pid_t(exactly: $0) },
                                              fingerprint: fingerprint))
        }
        // jq 에서 없는 키와 JSON null 은 둘 다 null 이다.
        let reservation = object.get("reservation_bp")
        let hasReservation: Bool
        switch reservation {
        case .absent, .present(.null): hasReservation = false
        case .present: hasReservation = true
        }
        if hasReservation {
            guard case .present(.object(let bp)) = reservation,
                  isInteger(bp.get("five_hour")), isInteger(bp.get("seven_day"))
            else { return .invalid("reservation") }
        }
        if InventoryValidator.scalars(kind) == InventoryValidator.scalars("grant") {
            let admitted = InventoryValidator.string(object, "admitted_as").map(InventoryValidator.scalars)
            guard hasReservation,
                  InventoryValidator.string(object, "basis") != nil,
                  admitted == InventoryValidator.scalars("known") || admitted == InventoryValidator.scalars("unknown"),
                  InventoryValidator.string(object, "observed") != nil
            else { return .invalid("grant-fields") }
        }
        return .valid(RouterLease(runID: run, lineage: lineage, kind: kind, account: account, configDir: configDir,
                                  holders: holders, modifiedAtEpoch: modifiedAtEpoch))
    }

    private static func nonEmpty(_ object: JSONObject, _ key: String) -> String? {
        guard let value = InventoryValidator.string(object, key), !value.isEmpty else { return nil }
        return value
    }

    /// jq 의 `type == "number" and . == floor`. 유한하지 않은 값은 정수로 보지 않는다(거부 쪽).
    private static func isInteger(_ slot: Slot) -> Bool {
        guard case .present(.number(let number)) = slot else { return false }
        return isInteger(number)
    }

    private static func isInteger(_ number: JSONNumber) -> Bool {
        guard let value = number.doubleValue, value.isFinite else { return false }
        return value == value.rounded(.down)
    }

    // MARK: 키 인코딩

    /// 라우터 `rt_key` — `enc(run_id) + "+" + enc(lineage)`.
    static func key(run: String, lineage: String) -> String {
        encode(run) + "+" + encode(lineage)
    }

    /// 라우터 `rt_enc`. 대문자 `A`–`Z` 는 `%XX` 로 바꾸고(대소문자를 구분하지 않는 파일 시스템에서 두 키가
    /// 한 파일에 착지하지 않게), 나머지는 jq `@uri` 와 같이 비예약 문자 `A-Za-z0-9-_.~` 만 두고 UTF-8 바이트마다
    /// 대문자 `%XX` 로 바꾼다. 이 인코딩이 라우터와 갈리는 문자가 있으면 그 기록은 `key-mismatch` 로 닫힌다.
    static func encode(_ value: String) -> String {
        var out = ""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x41...0x5A:
                out += percent(UInt8(scalar.value))
            case 0x30...0x39, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E:
                out.unicodeScalars.append(scalar)
            default:
                for byte in String(scalar).utf8 { out += percent(byte) }
            }
        }
        return out
    }

    private static func percent(_ byte: UInt8) -> String {
        let digits = Array("0123456789ABCDEF")
        return "%" + String(digits[Int(byte >> 4)]) + String(digits[Int(byte & 0x0F)])
    }
}

/// 이 기기의 부팅 시각. 환경이 아니라 커널에 묻는다.
enum BootClock {
    /// `kern.boottime` 의 초. 묻지 못하면 `nil`.
    static func epochSecond() -> Int64? {
        var value = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0, size > 0, value.tv_sec > 0 else { return nil }
        return Int64(value.tv_sec)
    }
}
