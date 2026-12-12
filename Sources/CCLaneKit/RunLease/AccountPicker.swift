import Foundation

/// 실행기 통로(`cc-lane lease …`·`cc-lane run`)의 닫힌 거부. 토큰 문자열과 종료 코드는 여기에만 있다.
///
/// 거부 줄은 `cc-lane: 거부: <토큰>` 이고, 파일이 걸리면 토큰 뒤에 공백과 그 경로를 붙인다. 사람이 고쳐야 풀리는
/// 거부는 `lease` 에서 1, `run` 에서 125 이고, 기다리면 풀릴 수 있는 거부는 둘 다 75 다.
enum RunnerRefusal: Error, Equatable, Sendable {
    case unknownAccount
    case reserved
    case publishOnly
    case draining
    case badHolder
    /// 두 임대 표 중 하나를 판정할 수 없다. `detail` 은 막은 파일을 판독에서 빼는 방법 같은 사람용 문구다.
    case tableUndecidable(path: String?, detail: String?)
    case inventoryUnreadable(path: String)
    case recordUnreadable(path: String)
    case controlCharacter
    case environmentMismatch
    case noCandidate
    case usageUnknown
    case donorBorrowed
    case lockTimeout(path: String)
    case notExecutable
    case notFound

    var token: String {
        switch self {
        case .unknownAccount: return "unknown-account"
        case .reserved: return "reserved"
        case .publishOnly: return "publish-only"
        case .draining: return "draining"
        case .badHolder: return "bad-holder"
        case .tableUndecidable: return "table-undecidable"
        case .inventoryUnreadable: return "inventory-unreadable"
        case .recordUnreadable: return "record-unreadable"
        case .controlCharacter: return "control-character"
        case .environmentMismatch: return "environment-mismatch"
        case .noCandidate: return "no-candidate"
        case .usageUnknown: return "usage-unknown"
        case .donorBorrowed: return "donor-borrowed"
        case .lockTimeout: return "lock-timeout"
        case .notExecutable: return "not-executable"
        case .notFound: return "not-found"
        }
    }

    /// 거부 줄 뒤에 붙는 경로.
    var path: String? {
        switch self {
        case .tableUndecidable(let path, _): return path
        case .inventoryUnreadable(let path), .recordUnreadable(let path), .lockTimeout(let path): return path
        default: return nil
        }
    }

    /// 다시 해 볼 수 있는 거부인가 — 지금 줄 계정이 없을 뿐이다.
    var isRetryable: Bool {
        switch self {
        case .noCandidate, .usageUnknown, .donorBorrowed, .lockTimeout: return true
        default: return false
        }
    }

    /// `lease acquire`·`release`·`list` 의 종료 코드.
    var leaseCode: Int32 { isRetryable ? RunnerExit.tempFail : RunnerExit.refused }

    /// `run` 이 exec 전에 끝날 때의 종료 코드.
    var runCode: Int32 {
        switch self {
        case .notExecutable: return RunnerExit.cannotExecute
        case .notFound: return RunnerExit.commandNotFound
        default: return isRetryable ? RunnerExit.tempFail : RunnerExit.runRefused
        }
    }

    /// stderr 에 내는 줄. 첫 줄이 거부 줄이고, 사람용 문구가 있으면 그 뒤에 붙는다.
    var lines: [String] {
        var first = BorrowCommandCore.refusalLine(token)
        if let path { first += " " + path }
        if case .tableUndecidable(_, let detail?) = self { return [first, "cc-lane: \(detail)"] }
        return [first]
    }
}

/// 실행기 통로의 종료 코드. CLI 의 `ExitCode` 와 같은 정수다.
enum RunnerExit {
    static let success: Int32 = 0
    static let refused: Int32 = 1
    static let usage: Int32 = 2
    static let tempFail: Int32 = 75
    static let runRefused: Int32 = 125
    static let cannotExecute: Int32 = 126
    static let commandNotFound: Int32 = 127
}

/// 실행기에게 줄 계정의 판정. 판독은 호출자가 넘기고, 여기는 I/O 가 없다.
///
/// 지정한 계정은 임대가 다른 판정을 깨는 계정만 거부한다. 인벤토리에 없는 id, 대화형 예약, 발행 전용, 퇴역 중,
/// 그리고 차용 기록이 지금 잡고 있는 기증자 그룹이다. 그 밖은 사용량과 로그인 상태와 상관없이 따른다.
///
/// cc-lane 이 고를 때는 차용의 후보 선별을 그대로 거친 계정(무인 켜짐, 예약 아님, 신선한 사용량, 두 하한
/// 미만) 가운데 발행된 로그인 상태가 `ok` 이고 기증자 그룹이 아닌 계정을, 산 점유가 적은 것 → 여유가 큰 것 →
/// id 순으로 고른다.
enum AccountPicker {
    /// 고른 계정이나 거부.
    enum Outcome: Equatable, Sendable {
        case account(InventoryAccount)
        case refused(RunnerRefusal)
    }

    /// 차용 기록이 지금 기증자 그룹으로 잡고 있는 인벤토리 계정의 id.
    ///
    /// 단계가 `intent`·`borrowed`·`returning` 이면, 기록된 기증자와 `donor.group` 구성원 가운데 하나와 id 가
    /// 같거나 설정 디렉터리가 같은 계정이다. 지금의 사용량으로 그룹을 다시 계산하지 않는다 — 조직 해시가 없는
    /// 행이나 디렉터리로만 같은 구성원을 놓치지 않기 위해서다. 차용 입장이 방금 쓴 목록으로 판정하는 것과 같다.
    static func donorGroup(_ record: BorrowRecord?, accounts: [InventoryAccount]) -> Set<String> {
        guard let record, let donor = record.donor else { return [] }
        switch record.phase {
        case .none: return []
        case .intent, .borrowed, .returning: break
        }
        let members = donor.group + [BorrowGroupMember(id: donor.id, configDir: donor.configDir)]
        var ids: Set<String> = []
        for account in accounts {
            let target = URL(fileURLWithPath: account.configDir)
            if members.contains(where: { $0.id == account.id || LeaseDirectoryMatch.isSameDirectory($0.configDir, target) }) {
                ids.insert(account.id)
            }
        }
        return ids
    }

    /// 지정한 계정의 판정. 순서는 인벤토리에 없음 → 예약 → 발행 전용 → 퇴역 중 → 기증자 그룹이다.
    static func judge(_ id: String, accounts: [InventoryAccount], donors: Set<String>) -> Outcome {
        guard let account = accounts.first(where: { $0.id == id }) else { return .refused(.unknownAccount) }
        if account.interactiveReserved { return .refused(.reserved) }
        if account.isPublishOnly { return .refused(.publishOnly) }
        if account.unattended == .draining { return .refused(.draining) }
        if donors.contains(account.id) { return .refused(.donorBorrowed) }
        return .account(account)
    }

    /// cc-lane 이 고르는 계정.
    ///
    /// `usage` 는 `usage.json` 의 바이트다. 없거나 해독되지 않거나 오래되었으면 고르지 않고 `usage-unknown` 이다.
    /// `occupancy` 는 계정 id 마다 산 라우터 `grant` 와 산 실행 임대의 합이다. `excluded` 의 id 는 고르지 않는다.
    static func choose(accounts: [InventoryAccount], usage: Data?, donors: Set<String>, occupancy: [String: Int],
                       excluded: Set<String> = [], now: Int64) -> Outcome {
        guard let usage, let snapshot = BorrowUsageSnapshot.decode(usage),
              BorrowPolicy.freshHorizon(snapshot, now: now) != nil
        else { return .refused(.usageUnknown) }
        let screen = BorrowPolicy.screenCandidates(inventory: accounts, snapshot: snapshot, now: now,
                                                   excludedGroups: BorrowExcludedGroups(), excludedIDs: [])
        let facts = ReservedUsageReader.decode(usage)
        let pool = screen.ranked.enumerated().filter { _, account in
            !excluded.contains(account.id)
                && facts.account(id: account.id)?.login == LoginToken.ok.rawValue
                && judge(account.id, accounts: accounts, donors: donors) == .account(account)
        }
        // `ranked` 는 이미 여유가 큰 순, 같으면 id 순이다. 그 자리를 두 번째 키로 두어 점유 수로만 앞당긴다.
        let ordered = pool.sorted { lhs, rhs in
            let left = occupancy[lhs.element.id] ?? 0, right = occupancy[rhs.element.id] ?? 0
            if left != right { return left < right }
            return lhs.offset < rhs.offset
        }
        guard let first = ordered.first else { return .refused(.noCandidate) }
        return .account(first.element)
    }
}
