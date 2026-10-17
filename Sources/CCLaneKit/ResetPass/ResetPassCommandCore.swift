import Foundation

/// `cc-lane reset-pass …` 동사 하나의 결과. 종료 코드와 표준 출력·표준 오류에 낼 줄이다.
///
/// 줄에는 계정 id·리셋권 id·종류·시각·기록 경로만 싣는다. 설정 디렉터리·조직 식별자는 싣지 않는다.
package struct ResetPassCommandReport: Equatable, Sendable {
    package let exit: Int32
    package let out: [String]
    package let err: [String]
}

/// `cc-lane reset-pass` 의 인자 해석과 판단. 실행 타깃은 환경을 풀어 이 코어를 부르고 돌려받은 줄을 쓰기만 한다.
///
/// 계정이 있는지는 인벤토리를 읽어서만 확인한다. 지금 시각과 시간대는 주입받는다 — 날짜만 준 만료는 그
/// 시간대의 그날 00:00 이다.
package struct ResetPassCommandCore: Sendable {
    /// 종료 코드. 0 성공, 1 거부(잠금 시간 초과·검사 실패·없는 리셋권 등), 2 사용법 오류.
    package enum Code {
        package static let success: Int32 = 0
        package static let refused: Int32 = 1
        package static let usage: Int32 = 2
    }

    package static let usage = """
        사용법:
          cc-lane reset-pass add <계정 id> --expires <YYYY-MM-DD|ISO8601> --kind both|five_hour [--note <메모>]
          cc-lane reset-pass use <계정 id> [--pass <리셋권 id>] [--kind both|five_hour]
          cc-lane reset-pass set-kind <리셋권 id> both|five_hour
          cc-lane reset-pass remove <리셋권 id>
          cc-lane reset-pass list [<계정 id>]

        리셋권은 설정 > 사용량 > Resets 에 보이는 무료 리셋 한 장이다. add 는 받은 리셋권을 적고, use 는 누른 뒤
        사용 표시를 한다 — 리셋권을 고르지 않으면 그 계정의 보유 리셋권 가운데 만료가 가장 이른 것이다. 종류는
        Resets 화면의 칸 이름대로 고른다: both 는 「전체 초기화」, five_hour 는 「5시간 초기화」다. 옛 seven_day·
        unknown 리셋권은 use --pass 나 use 로 사용 표시하고, set-kind 로 두 종류 가운데 하나로 고칠 수 있다.
        날짜만 준 만료는 이 기기 시간대의 그날 00:00 이다. 쓰는 동사와 list 는 기록 파일 경로를 보인다.

        종료 코드: 0 성공 · 1 거부 · 2 사용법·환경 오류
        """

    let environment: UsageEnvironment
    let store: ResetPassStore
    let timeZone: TimeZone
    /// 지금(epoch 초).
    let now: Int64

    package init(environment: UsageEnvironment, timeZone: TimeZone, now: Int64) {
        self.init(environment: environment, store: ResetPassStore(file: environment.resetPassFile),
                  timeZone: timeZone, now: now)
    }

    init(environment: UsageEnvironment, store: ResetPassStore, timeZone: TimeZone, now: Int64) {
        self.environment = environment
        self.store = store
        self.timeZone = timeZone
        self.now = now
    }

    // MARK: 진입

    package func run(_ arguments: [String]) -> ResetPassCommandReport {
        guard let verb = arguments.first else { return Self.usageError(nil) }
        let rest = Array(arguments.dropFirst())
        do throws(ResetPassCommandError) {
            switch verb {
            case "help", "-h", "--help":
                _ = try Arguments.parse(rest, valued: [], positional: 0...0)
                return ResetPassCommandReport(exit: Code.success, out: [Self.usage], err: [])
            case "add":
                let parsed = try Arguments.parse(rest, valued: ["--expires", "--kind", "--note"], positional: 1...1)
                guard let expires = parsed.values["--expires"] else { throw .usage("add 는 --expires 가 필요하다") }
                guard let kind = parsed.values["--kind"] else {
                    throw .usage("add 는 --kind 가 필요하다 (both 또는 five_hour)")
                }
                return try add(account: parsed.positional[0], expires: expires, kind: kind,
                               note: parsed.values["--note"])
            case "use":
                let parsed = try Arguments.parse(rest, valued: ["--pass", "--kind"], positional: 1...1)
                return try use(account: parsed.positional[0], passID: parsed.values["--pass"],
                               kind: parsed.values["--kind"])
            case "set-kind":
                let parsed = try Arguments.parse(rest, valued: [], positional: 2...2)
                return try setKind(passID: parsed.positional[0], kind: parsed.positional[1])
            case "remove":
                let parsed = try Arguments.parse(rest, valued: [], positional: 1...1)
                return try remove(passID: parsed.positional[0])
            case "list":
                let parsed = try Arguments.parse(rest, valued: [], positional: 0...1)
                return try list(account: parsed.positional.first)
            default:
                throw .usage("모르는 하위 명령: reset-pass \(verb)")
            }
        } catch {
            switch error {
            case .usage(let message): return Self.usageError(message)
            case .refused(let lines): return ResetPassCommandReport(exit: Code.refused, out: [], err: lines)
            }
        }
    }

    // MARK: 동사

    private func add(account: String, expires: String, kind: String,
                     note: String?) throws(ResetPassCommandError) -> ResetPassCommandReport {
        let parsedKind = try Self.inputKind(kind)
        guard let expiresAt = Self.parseExpiry(expires, timeZone: timeZone) else {
            throw .usage("--expires 는 YYYY-MM-DD 나 시간대가 있는 ISO8601 시각이어야 한다: \(expires)")
        }
        guard expiresAt > now else { throw .usage("만료가 이미 지났다: \(timestamp(expiresAt))") }
        try requireAccount(account)
        let pass: ResetPass
        do {
            pass = try store.add(account: account, kind: parsedKind, expiresAtEpoch: expiresAt, note: note, now: now)
        } catch {
            throw .refused(render(error))
        }
        return ResetPassCommandReport(exit: Code.success, out: [
            "추가: \(pass.id) \(pass.account) \(pass.kind.rawValue) 만료 \(timestamp(pass.expiresAtEpoch))",
            recordLine,
        ], err: [])
    }

    private func use(account: String, passID: String?,
                     kind: String?) throws(ResetPassCommandError) -> ResetPassCommandReport {
        let parsedKind = try kind.map(Self.inputKind)
        try requireAccount(account)
        let pass: ResetPass
        do {
            pass = try store.use(account: account, passID: passID, kind: parsedKind, now: now)
        } catch {
            throw .refused(render(error))
        }
        return ResetPassCommandReport(exit: Code.success, out: [
            "사용 표시: \(pass.id) \(pass.account) \(pass.kind.rawValue) 만료 \(timestamp(pass.expiresAtEpoch))",
            recordLine,
        ], err: [])
    }

    private func setKind(passID: String, kind: String) throws(ResetPassCommandError) -> ResetPassCommandReport {
        let parsedKind = try Self.inputKind(kind)
        let pass: ResetPass
        do {
            pass = try store.setKind(passID: passID, kind: parsedKind, now: now)
        } catch {
            throw .refused(render(error))
        }
        return ResetPassCommandReport(exit: Code.success, out: [
            "종류 지정: \(pass.id) \(pass.account) \(pass.kind.rawValue)",
            recordLine,
        ], err: [])
    }

    private func remove(passID: String) throws(ResetPassCommandError) -> ResetPassCommandReport {
        let pass: ResetPass
        do {
            pass = try store.remove(passID: passID, now: now)
        } catch {
            throw .refused(render(error))
        }
        return ResetPassCommandReport(exit: Code.success, out: ["삭제: \(pass.id) \(pass.account)", recordLine],
                                      err: [])
    }

    /// 기록의 리셋권을 만료가 이른 순으로 보인다. 계정을 주면 그 계정 것만이다.
    private func list(account: String?) throws(ResetPassCommandError) -> ResetPassCommandReport {
        if let account { try requireAccount(account) }
        let passes: [ResetPass]
        switch store.read() {
        case .absent:
            passes = []
        case .present(let record):
            passes = record.passes
        case .unreadable:
            throw .refused(["cc-lane: 거부: record-unreadable \(store.file.path)"])
        }
        let shown = passes.filter { pass in account.map { $0 == pass.account } ?? true }
            .sorted(by: ResetPass.byExpiry)
        var out = shown.map { pass in
            "\(pass.id) \(pass.account) \(pass.kind.rawValue) 만료 \(timestamp(pass.expiresAtEpoch)) \(state(pass))"
                + (pass.note.map { " — \($0)" } ?? "")
        }
        if shown.isEmpty { out.append("리셋권 없음") }
        out.append(recordLine)
        return ResetPassCommandReport(exit: Code.success, out: out, err: [])
    }

    // MARK: 보조

    private var recordLine: String { "기록: \(store.file.path)" }

    private func state(_ pass: ResetPass) -> String {
        if let used = pass.usedAtEpoch { return "사용 \(timestamp(used))" }
        return pass.isHeld(now: now) ? "보유" : "만료"
    }

    /// 인벤토리에 그 id 의 계정이 있어야 한다. 인벤토리가 없거나 깨졌으면 확인할 수 없으므로 거부한다.
    /// 연성 위반(`interactive_lending` 결함 따위)은 계정 확인과 무관하므로 치명 위반만 거부한다.
    private func requireAccount(_ account: String) throws(ResetPassCommandError) {
        let inventory = environment.inventory
        let path = inventory.inventoryFile.path
        switch InventoryStore(file: inventory.inventoryFile, prefix: inventory.configDirPrefix).read() {
        case .absent:
            throw .usage("인벤토리가 없어 계정을 확인할 수 없다: \(path)")
        case .unreadable:
            throw .refused(["cc-lane: 거부: inventory-unreadable \(path)"])
        case .present(let root):
            guard InventoryValidator.fatalViolations(of: root, prefix: inventory.configDirPrefix).isEmpty,
                  let draft = InventoryDraft(root)
            else { throw .refused(["cc-lane: 거부: inventory-invalid \(path)"]) }
            guard draft.accounts.compactMap(InventoryAccount.init).contains(where: { $0.id == account }) else {
                throw .usage("인벤토리에 그 id 의 계정이 없다: \(account)")
            }
        }
    }

    private static func inputKind(_ raw: String) throws(ResetPassCommandError) -> ResetPassKind {
        guard let kind = ResetPassKind(input: raw) else {
            throw .usage("종류는 both·five_hour 가운데 하나다: \(raw)")
        }
        return kind
    }

    /// `YYYY-MM-DD` 는 주어진 시간대의 그날 00:00, 그 밖에는 시간대가 있는 ISO8601 시각. 초 아래는 버린다.
    static func parseExpiry(_ text: String, timeZone: TimeZone) -> Int64? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
           parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
           let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else {
                return nil
            }
            let back = calendar.dateComponents([.year, .month, .day], from: date)
            guard back.year == year, back.month == month, back.day == day else { return nil }
            return Int64(date.timeIntervalSince1970.rounded(.down))
        }
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime],
                                                       [.withInternetDateTime, .withFractionalSeconds]] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = options
            if let date = formatter.date(from: text) {
                return Int64(date.timeIntervalSince1970.rounded(.down))
            }
        }
        return nil
    }

    /// 사람이 읽는 시각. 주입된 시간대의 `yyyy-MM-dd HH:mm`.
    func timestamp(_ epoch: Int64) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }

    private static func usageError(_ message: String?) -> ResetPassCommandReport {
        ResetPassCommandReport(exit: Code.usage, out: [],
                               err: (message.map { ["cc-lane: \($0)"] } ?? []) + [usage])
    }

    /// 거부 줄. 사유 원문(파서 오류·시스템 오류 문면)은 싣지 않고 안정 토큰·id·경로만 싣는다.
    private func render(_ error: ResetPassError) -> [String] {
        let prefix = "cc-lane: 거부: "
        switch error {
        case .unreadable(let path, _):
            return [prefix + "record-unreadable \(path)"]
        case .invalid(let path, let violations):
            return [prefix + "record-invalid \(path)"] + violations.map { "  - \($0.reason)" + ($0.pass.map { " \($0)" } ?? "") }
        case .wouldViolate(let violations):
            return [prefix + "would-violate"] + violations.map { "  - \($0.reason)" + ($0.pass.map { " \($0)" } ?? "") }
        case .lockTimedOut(let path):
            return [prefix + "lock-timeout \(path)"]
        case .lockFailed(let path, let code):
            return [prefix + "lock-failed errno=\(code) \(path)"]
        case .store(let path, _):
            return [prefix + "write-failed \(path)"]
        case .directoryUnavailable(let path, _):
            return [prefix + "directory-unavailable \(path)"]
        case .unknownPass(let id):
            return [prefix + "unknown-pass \(id)"]
        case .noHeldPass(let account, let kind):
            return [prefix + "no-held-pass \(account)" + (kind.map { " \($0)" } ?? "")]
        case .passNotHeld(let id):
            return [prefix + "pass-not-held \(id)"]
        case .passAccountMismatch(let pass, let account):
            return [prefix + "pass-account-mismatch \(pass) \(account)"]
        case .idExhausted:
            return [prefix + "id-exhausted"]
        }
    }
}

/// 동사 안의 실패. 사용법 오류는 사용법을 붙여 2, 거부는 줄 그대로 1 로 끝난다.
enum ResetPassCommandError: Error {
    case usage(String)
    case refused([String])
}

/// 위치 인자와 `--이름 값` 꼴의 선택 인자. 같은 선택 인자를 두 번 주거나 모르는 선택 인자를 주면 사용법 오류다.
private struct Arguments {
    var positional: [String] = []
    var values: [String: String] = [:]

    static func parse(_ arguments: [String], valued: Set<String>,
                      positional range: ClosedRange<Int>) throws(ResetPassCommandError) -> Arguments {
        var parsed = Arguments()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument.hasPrefix("--") {
                guard valued.contains(argument) else { throw .usage("모르는 선택 인자: \(argument)") }
                guard index + 1 < arguments.count else { throw .usage("\(argument) 에 값이 없다") }
                guard parsed.values[argument] == nil else { throw .usage("\(argument) 를 두 번 주었다") }
                parsed.values[argument] = arguments[index + 1]
                index += 2
            } else {
                parsed.positional.append(argument)
                index += 1
            }
        }
        guard range.contains(parsed.positional.count) else {
            throw .usage(range.lowerBound == range.upperBound
                         ? "위치 인자는 \(range.lowerBound)개다"
                         : "위치 인자는 \(range.lowerBound)–\(range.upperBound)개다")
        }
        return parsed
    }
}
