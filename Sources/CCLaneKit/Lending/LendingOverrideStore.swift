import Darwin
import Foundation

/// 대여 덮어쓰기 파일(`lending.json`)을 읽은 결과.
package enum LendingOverride: Equatable, Sendable {
    /// 파일이 없다. 자동 정책이다.
    case auto
    /// 강제 열기. 기한이 지나면 ``effective(now:)`` 가 자동으로 읽는다.
    case open(untilEpoch: Int64, setAtEpoch: Int64)
    /// 강제 닫기. 사람이 `auto` 로 지울 때까지 남는다.
    case close(setAtEpoch: Int64)
    /// 읽지 못했거나 깨졌거나 모르는 스키마다. 강제 닫기와 같게 닫힌다.
    case unreadable(reason: String)

    /// 지금 효력이 있는 덮어쓰기. 기한이 지금 이하인 강제 열기는 자동이다.
    package func effective(now: Int64) -> LendingOverride {
        if case .open(let until, _) = self, until <= now { return .auto }
        return self
    }

    /// 결정 객체의 `mode` 토큰. 읽지 못한 파일은 강제 닫기와 같게 `close` 다.
    var modeToken: String {
        switch self {
        case .auto: return "auto"
        case .open: return "open"
        case .close, .unreadable: return "close"
        }
    }
}

/// 덮어쓰기 기록의 실패. 경로와 사유 토큰만 싣는다.
package enum LendingOverrideError: Error, Equatable, Sendable {
    case directoryUnavailable(path: String, reason: String)
    case store(path: String, StoreError)
    case removeFailed(path: String, errno: Int32)
}

/// 강제 열기의 기한 계산 결과.
package enum LendingDeadline: Equatable, Sendable {
    case until(Int64)
    /// cc 7일 창의 리셋 시각을 모른다. 상한을 증명할 수 없으므로 열지 않는다.
    case resetUnknown
    /// 계산한 기한이 지금 이하다.
    case notAfterNow
}

/// 사람이 쓰는 대여 덮어쓰기 파일의 판독과 원자적 기록.
///
/// 판독은 잠금을 잡지 않는다 — 기록은 같은 디렉터리 임시 파일에서 rename 으로만 바꾸므로 옛 파일이나 새
/// 파일만 보인다. 인벤토리를 읽거나 쓰지 않는다.
package struct LendingOverrideStore: Sendable {
    package let file: URL

    package init(file: URL) {
        self.file = file
    }

    static let schema = "cc-lane-lending v1"
    /// 판독 상한. 필드 넷짜리 문서라 이보다 크면 깨진 파일이다.
    static let readLimit = 64 * 1024
    /// 강제 열기의 최대 길이(초).
    package static let maxOpenSeconds: Int64 = 43_200

    // MARK: 판독

    package func read() -> LendingOverride {
        if Self.isAbsent(file) { return .auto }
        switch BoundedFileRead.read(file, limit: Self.readLimit) {
        case .contents(let data):
            return Self.decode(data)
        case .oversize:
            return .unreadable(reason: "판독 상한 초과")
        case .unavailable:
            // 판독 사이에 지워졌으면 자동이다.
            return Self.isAbsent(file) ? .auto : .unreadable(reason: "읽기 실패")
        }
    }

    static func decode(_ data: Data) -> LendingOverride {
        guard case .object(let root)? = try? CanonJSON.parse(data) else {
            return .unreadable(reason: "JSON 객체가 아니다")
        }
        guard case .present(.string(let schema)) = root.get("schema"), schema.value == Self.schema else {
            return .unreadable(reason: "모르는 스키마")
        }
        guard case .present(.string(let mode)) = root.get("mode") else { return .unreadable(reason: "mode 가 없다") }
        guard let setAt = integer(root.get("set_at_epoch")) else { return .unreadable(reason: "set_at_epoch 가 없다") }
        switch mode.value {
        case "open":
            guard let until = integer(root.get("until_epoch")) else {
                return .unreadable(reason: "open 에 기한이 없다")
            }
            return .open(untilEpoch: until, setAtEpoch: setAt)
        case "close":
            return .close(setAtEpoch: setAt)
        default:
            return .unreadable(reason: "모르는 mode")
        }
    }

    // MARK: 기록

    package func writeOpen(untilEpoch: Int64, setAtEpoch: Int64) throws(LendingOverrideError) {
        try write(Self.encode(mode: "open", untilEpoch: untilEpoch, setAtEpoch: setAtEpoch))
    }

    package func writeClose(setAtEpoch: Int64) throws(LendingOverrideError) {
        try write(Self.encode(mode: "close", untilEpoch: nil, setAtEpoch: setAtEpoch))
    }

    /// 파일을 지워 자동으로 돌린다. 파일이 없으면 이미 자동이므로 성공이다.
    package func remove() throws(LendingOverrideError) {
        if unlink(file.path) != 0, errno != ENOENT {
            throw .removeFailed(path: file.path, errno: errno)
        }
    }

    static func encode(mode: String, untilEpoch: Int64?, setAtEpoch: Int64) -> Data {
        var root = JSONObject()
        root.set("schema", .mint(schema))
        root.set("mode", .mint(mode))
        if let untilEpoch { root.set("until_epoch", .mint(untilEpoch)) }
        root.set("set_at_epoch", .mint(setAtEpoch))
        var bytes = CanonJSON.encode(.object(root), .pretty)
        bytes.append(0x0A)
        return Data(bytes)
    }

    private func write(_ data: Data) throws(LendingOverrideError) {
        let directory = file.deletingLastPathComponent()
        do {
            try StoreIO.ensureDirectory(at: directory)
        } catch {
            throw .directoryUnavailable(path: directory.path, reason: error.localizedDescription)
        }
        do {
            try StoreIO.writeAtomic(data, to: file, permissions: .ownerReadWrite)
        } catch let error as StoreError {
            throw .store(path: file.path, error)
        } catch {
            throw .store(path: file.path, .writeFailed(errno: EIO))
        }
    }

    // MARK: 기한과 기간

    /// 강제 열기의 기한 = min(지금 + 기간, 지금 + 12시간, cc 7일 리셋). 기간이 없으면 12시간이다. 리셋은
    /// 내림한다 — 기한이 리셋을 넘지 않게.
    package static func openDeadline(now: Int64, requestedSeconds: Int64?,
                                     sevenDayResetEpoch: Double?) -> LendingDeadline {
        guard let reset = sevenDayResetEpoch, reset.isFinite else { return .resetUnknown }
        let requested = min(requestedSeconds ?? maxOpenSeconds, maxOpenSeconds)
        let deadline = min(now + requested, Int64(reset.rounded(.down)))
        return deadline > now ? .until(deadline) : .notAfterNow
    }

    /// `--for` 의 기간. `<n>h`·`<n>m`·`<n>s` 와 그 조합(`1h30m`)이고, 단위마다 한 번, 합이 양수여야 한다.
    /// 받지 않으면 `nil`.
    package static func parseDuration(_ text: String) -> Int64? {
        let units: [Character: Int64] = ["h": 3600, "m": 60, "s": 1]
        var seen: Set<Character> = []
        var digits = ""
        var total: Int64 = 0
        for character in text {
            if character.isASCII, character.isNumber {
                digits.append(character)
                guard digits.count <= 9 else { return nil }
            } else if let scale = units[character], !digits.isEmpty, !seen.contains(character),
                      let value = Int64(digits) {
                seen.insert(character)
                total += value * scale
                digits = ""
            } else {
                return nil
            }
        }
        guard digits.isEmpty, total > 0 else { return nil }
        return total
    }

    private static func isAbsent(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }

    private static func integer(_ slot: Slot) -> Int64? {
        guard case .present(.number(let value)) = slot else { return nil }
        return value.int64Value
    }
}

// MARK: - CLI 코어

/// `cc-lane lending …` 한 번의 출력과 종료 코드.
package struct LendingCommandReport: Equatable, Sendable {
    package var out: [String] = []
    package var err: [String] = []
    package var exitCode: Int32 = 0
}

/// `cc-lane lending` 의 코어. 실행 타깃은 인자 해석·환경 해석·발행 호출만 하고 나머지는 여기서 한다.
///
/// 세 쓰기 명령은 덮어쓰기 파일만 쓰고 인벤토리는 읽기만 한다. 쓴 뒤에는 호출자가 넘긴 발행을 한 번 돌려
/// 결정을 바로 갱신하고, 새 `usage.json` 의 등록 행 결정을 출력한다. 결정이 닫힘이어도 종료는 0 이다.
package struct LendingCommandCore: Sendable {
    package let environment: UsageEnvironment

    package init(environment: UsageEnvironment) {
        self.environment = environment
    }

    static let exitSuccess: Int32 = 0
    static let exitRefused: Int32 = 1
    static let exitTrackerDefect: Int32 = 4
    /// `status` 의 p 면제 경고.
    static let pWaivedWarning = "경고: 남은 주간 사람 사용분이 예약되어 있지 않다(p_waived)"

    var overrideStore: LendingOverrideStore { LendingOverrideStore(file: environment.lendingOverrideFile) }

    /// 강제 열기. 기한은 지금 `usage.json` 의 등록 행 7일 리셋으로 자른다.
    package func open(requestedSeconds: Int64?, now: Int64, publish: () -> Int32) -> LendingCommandReport {
        var report = LendingCommandReport()
        guard let accounts = inventoryAccounts(&report) else { return report }
        guard let enrolled = accounts.first(where: \.isLendingEnrolled) else {
            return refused(report, "lending-not-enrolled — 대여에 등록된 계정이 없다")
        }
        let reset = LendingPublishedRow.read(usageFile: environment.usageFile, id: enrolled.id)?.sevenDayResetsAt
        switch LendingOverrideStore.openDeadline(now: now, requestedSeconds: requestedSeconds,
                                                 sevenDayResetEpoch: reset) {
        case .resetUnknown:
            return refused(report, "lending-reset-unknown — cc 7일 창의 리셋 시각을 모른다 \(environment.usageFile.path)")
        case .notAfterNow:
            return refused(report, "lending-deadline-past — 기한이 지금 이하다")
        case .until(let until):
            do throws(LendingOverrideError) {
                try overrideStore.writeOpen(untilEpoch: until, setAtEpoch: now)
            } catch {
                return refused(report, Self.render(error))
            }
            report.out.append("lending 덮어쓰기: open until_epoch=\(until)")
        }
        return publishThenReport(report, enrolledID: enrolled.id, publish: publish)
    }

    /// 강제 닫기. `auto` 까지 남는다.
    package func close(now: Int64, publish: () -> Int32) -> LendingCommandReport {
        var report = LendingCommandReport()
        guard let accounts = inventoryAccounts(&report) else { return report }
        do throws(LendingOverrideError) {
            try overrideStore.writeClose(setAtEpoch: now)
        } catch {
            return refused(report, Self.render(error))
        }
        report.out.append("lending 덮어쓰기: close")
        return publishThenReport(report, enrolledID: accounts.first(where: \.isLendingEnrolled)?.id, publish: publish)
    }

    /// 덮어쓰기를 지워 자동으로 돌린다.
    package func auto(publish: () -> Int32) -> LendingCommandReport {
        var report = LendingCommandReport()
        guard let accounts = inventoryAccounts(&report) else { return report }
        do throws(LendingOverrideError) {
            try overrideStore.remove()
        } catch {
            return refused(report, Self.render(error))
        }
        report.out.append("lending 덮어쓰기: auto")
        return publishThenReport(report, enrolledID: accounts.first(where: \.isLendingEnrolled)?.id, publish: publish)
    }

    /// 등록 행의 결정과 덮어쓰기를 낸다. 읽기만 한다.
    package func status(now: Int64) -> LendingCommandReport {
        var report = LendingCommandReport()
        guard let accounts = inventoryAccounts(&report) else { return report }
        report.out.append(Self.overrideLine(overrideStore.read(), now: now))
        guard let enrolled = accounts.first(where: \.isLendingEnrolled) else {
            report.out.append("lending: 대여에 등록된 계정이 없다")
            return report
        }
        guard let row = LendingPublishedRow.read(usageFile: environment.usageFile, id: enrolled.id),
              let lending = row.lending
        else {
            report.out.append("lending: 닫힘(결정 없음) account=\(enrolled.id)")
            return report
        }
        report.out += Self.statusLines(lending, fiveHourUtilization: row.fiveHourUtilization, account: enrolled.id,
                                       fiveHourUnlimited: row.fiveHourUnlimited)
        return report
    }

    // MARK: 부품

    private func inventoryAccounts(_ report: inout LendingCommandReport) -> [InventoryAccount]? {
        guard let accounts = BorrowInventoryFile(environment: environment.inventory).accounts() else {
            report.err.append("cc-lane: 거부: inventory-unreadable \(environment.inventory.inventoryFile.path)")
            report.exitCode = Self.exitRefused
            return nil
        }
        return accounts
    }

    private func refused(_ report: LendingCommandReport, _ reason: String) -> LendingCommandReport {
        var report = report
        report.err.append("cc-lane: 거부: \(reason)")
        report.exitCode = Self.exitRefused
        return report
    }

    /// 덮어쓰기를 쓴 뒤의 즉시 발행. 발행이 거부되면 덮어쓰기는 되돌리지 않는다 — 상주 발행이 다음 주기에
    /// 읽는다. 트래커 결함은 문서를 쓴 뒤의 종료이므로 결정을 출력하고 그 종료 코드를 낸다.
    private func publishThenReport(_ report: LendingCommandReport, enrolledID: String?,
                                   publish: () -> Int32) -> LendingCommandReport {
        var report = report
        let code = publish()
        report.exitCode = code
        guard code == Self.exitSuccess || code == Self.exitTrackerDefect else {
            report.err.append("cc-lane: 덮어쓰기는 남았고 결정은 갱신되지 않았다 — 상주 발행이 다음 주기에 읽는다")
            return report
        }
        guard let enrolledID else {
            report.out.append("lending: 대여에 등록된 계정이 없다")
            return report
        }
        let lending = LendingPublishedRow.read(usageFile: environment.usageFile, id: enrolledID)?.lending
        report.out.append(Self.decisionLine(lending, account: enrolledID))
        return report
    }

    static func decisionLine(_ lending: JSONObject?, account: String) -> String {
        guard let lending else { return "lending: 닫힘(결정 없음) account=\(account)" }
        return "lending: state=\(token(lending.get("state"))) reason=\(token(lending.get("reason"))) account=\(account)"
    }

    static func overrideLine(_ override: LendingOverride, now: Int64) -> String {
        switch override {
        case .auto:
            return "덮어쓰기: auto"
        case .open(let until, _):
            return until <= now ? "덮어쓰기: auto (open 기한 \(until) 지남)" : "덮어쓰기: open until_epoch=\(until)"
        case .close:
            return "덮어쓰기: close"
        case .unreadable:
            return "덮어쓰기: 읽을 수 없음 — 닫힘(override-unreadable)"
        }
    }

    /// 대여 상태 줄. `fiveHourUnlimited` 가 참이면 5시간 줄은 상한을 적용하지 않는다고 낸다.
    static func statusLines(_ lending: JSONObject, fiveHourUtilization: Double?, account: String,
                            fiveHourUnlimited: Bool = false) -> [String] {
        let u5 = fiveHourUtilization.map { String(LendingPolicy.basisPoints($0)) } ?? "-"
        let fiveHourLine = fiveHourUnlimited
            ? "5시간: 한도 없음 (상한 적용 안 함)"
            : "5시간: u5=\(u5) bp / 상한 \(LendingPolicyConfig.fiveHourCapBp)"
        var lines = [
            decisionLine(lending, account: account) + " mode=\(token(lending.get("mode")))",
            "keep: \(token(lending.get("keep_bp"))) bp = P \(token(lending.get("p_bp"))) + M \(token(lending.get("m_bp")))"
                + " (r=\(token(lending.get("rate_bp_per_h"))) bp/h source=\(token(lending.get("rate_source"))))"
                + " ceiling=\(token(lending.get("ceiling_bp"))) lendable=\(token(lending.get("lendable_bp")))",
            fiveHourLine,
            "대여 임대: lent_live=\(token(lending.get("lent_live")))",
            "net_armed=\(token(lending.get("net_armed"))) donor_ready=\(token(lending.get("donor_ready")))",
            "트립와이어: trip_until_epoch=\(token(lending.get("trip_until_epoch")))",
        ]
        if case .present(.bool(true)) = lending.get("p_waived") { lines.append(pWaivedWarning) }
        return lines
    }

    /// 결정 칸 하나의 출력 토큰. 없거나 `null` 이면 `-`.
    static func token(_ slot: Slot) -> String {
        guard case .present(let value) = slot else { return "-" }
        switch value {
        case .string(let string): return string.value
        case .bool(let bool): return bool ? "true" : "false"
        case .number(let number):
            if let integer = number.int64Value { return String(integer) }
            return number.doubleValue.map { String($0) } ?? "-"
        case .null, .object, .array: return "-"
        }
    }

    static func render(_ error: LendingOverrideError) -> String {
        switch error {
        case .directoryUnavailable(let path, _): return "directory-unavailable \(path)"
        case .store(let path, _): return "write-failed \(path)"
        case .removeFailed(let path, let code): return "remove-failed errno=\(code) \(path)"
        }
    }
}

/// 발행된 `usage.json` 에서 등록 행 하나를 읽은 것. 표시 전용이다.
struct LendingPublishedRow: Equatable, Sendable {
    let lending: JSONObject?
    let fiveHourUtilization: Double?
    let sevenDayResetsAt: Double?
    /// 그 행의 `five_hour_limit.state` 가 `unlimited` 인가.
    var fiveHourUnlimited = false

    /// 파일을 읽지 못했거나 그 행이 없으면 `nil`.
    static func read(usageFile: URL, id: String) -> LendingPublishedRow? {
        guard let data = BorrowUsageFile(url: usageFile).read(),
              case .object(let root)? = try? CanonJSON.parse(data),
              case .present(.array(let accounts)) = root.get("accounts")
        else { return nil }
        for case .object(let account) in accounts {
            guard case .present(.string(let rowID)) = account.get("id"), rowID.value == id else { continue }
            var lending: JSONObject?
            if case .present(.object(let object)) = account.get("lending") { lending = object }
            let row = BorrowUsageSnapshot.decode(data)?.row(id: id)
            return LendingPublishedRow(lending: lending, fiveHourUtilization: row?.fiveHour?.utilization,
                                       sevenDayResetsAt: row?.sevenDay?.resetsAtEpoch,
                                       fiveHourUnlimited: row?.fiveHourUnlimited ?? false)
        }
        return nil
    }
}
