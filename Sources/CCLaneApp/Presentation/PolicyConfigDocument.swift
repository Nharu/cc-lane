import Foundation
import CCLaneKit

// 정책 config(`cc-swap.config.json`)의 판독과 토글 기록.
//
// 이 파일에는 writer 가 둘이다 — 편집기의 사용자와 토글을 뒤집는 앱. 그래서 앱의 기록은
// 언제나 **디스크에서 새로 읽은 문서**에 키 하나만 바꿔 원자적으로 되쓴다. 메모리에 들고 있던
// 사본으로 되쓰면 그 사이 사용자가 고친 priority 가 조용히 사라진다.
//
// 이 판본이 읽고 쓰는 형태:
//   lanes.<레인>.pool[]            — 원소는 `{"slug": …, "priority": …}` (우선순위 목록)
//   accounts.<slug>.showInMenuBar  — 계정별 「상단바 표시」 토글, 없으면 표시
//   menu.accountSort               — 드롭다운 계정 목록의 정렬 기준 원값, 없거나 모르는 값이면 id 순
// 이 밖의 키는 해석하지 않고 전부 보존한다. 최상위 `borrow`(`{"enabled": true}` 만 켜짐)는 차용
// 스위치의 자리이고, 그 판독과 쓰기는 Kit 의 `BorrowSwitch` 가 한다 — 토글은 이 키도 그대로 둔다.
// 최상위 `autoSwap`(`{"enabled": true}` 와 현재 판 `auto-swap` 동의가 함께 있을 때만 켜짐, 없으면 꺼짐)은
// 자동 스왑 스위치의 자리이고, 그 판독은 Kit 의 `AutoSwapSwitch` 가 한다 — 이 문서는 같은 바이트를 그
// 해석기에 넘겨 결과를 싣기만 하고, 토글은 이 키도 그대로 둔다. 최상위 `consent`(고지 id 별 동의 기록)도
// Kit 의 `FeatureConsent` 가 읽고 쓰는 자리이고, 토글은 이 키도 그대로 둔다.

/// 판독된 정책 중 표현 계층이 쓰는 부분.
struct PolicyConfig: Equatable, Sendable {
    /// 레인 → 우선순위 순 slug. 같은 우선순위는 파일 순서를 따른다.
    let priorityByLane: [String: [String]]
    /// 계정별 상단바 표시 토글. 키가 없는 계정은 표시한다.
    let menuBarToggles: [String: Bool]
    /// Kit 해석기가 읽은 자동 스왑 스위치.
    var autoSwap: AutoSwapSetting = .disabled
    /// 드롭다운 계정 목록의 정렬 기준.
    var accountSort: AccountSortOrder = .id

    static let empty = PolicyConfig(priorityByLane: [:], menuBarToggles: [:])

    /// 어느 레인 우선순위에든 오른 slug.
    var pooledSlugs: Set<String> { Set(priorityByLane.values.joined()) }

    /// monitor-only ≡ 어느 레인 우선순위에도 없는 계정. 별도 플래그 없이 파생한다.
    func isMonitorOnly(_ slug: String) -> Bool { !pooledSlugs.contains(slug) }

    func showsInMenuBar(_ slug: String) -> Bool { menuBarToggles[slug] ?? true }

    /// slug 가 우선순위에 오른 레인. 이름순.
    func lanes(containing slug: String) -> [String] {
        priorityByLane.filter { $0.value.contains(slug) }.map(\.key).sorted()
    }
}

enum PolicyConfigError: Error, Equatable, Sendable {
    /// 파일은 있으나 JSON 객체가 아니다. 이때 앱은 **되쓰지 않는다** — 되쓰면 사용자의 반쯤
    /// 고친 문서를 앱의 한 키짜리 문서로 덮는다.
    case notAJSONObject
    case readFailed(String)
    case writeFailed(String)

    /// 이 실패가 자동 스왑 스위치에 뜻하는 것. 읽기 쪽 실패는 Kit 해석기와 같이 꺼짐이고, 쓰기 실패는
    /// 디스크의 문서를 바꾸지 않았으므로 `nil` 이다.
    var autoSwap: AutoSwapSetting? {
        switch self {
        case .notAJSONObject: return .invalid(.notAJSONObject)
        case .readFailed: return .invalid(.readFailed)
        case .writeFailed: return nil
        }
    }
}

struct PolicyConfigDocument: Sendable {
    static let lanesKey = "lanes"
    static let poolKey = "pool"
    static let slugKey = "slug"
    static let priorityKey = "priority"
    static let accountsKey = "accounts"
    static let menuBarToggleKey = "showInMenuBar"
    static let menuKey = "menu"
    static let accountSortKey = "accountSort"

    let url: URL
    let writer: any AtomicFileWriting

    init(url: URL, writer: any AtomicFileWriting = FileSystemAtomicWriter()) {
        self.url = url
        self.writer = writer
    }

    /// 매번 디스크에서 새로 읽는다. 파일이 없으면 빈 정책이고 자동 스왑은 꺼짐이다.
    func load() throws(PolicyConfigError) -> PolicyConfig {
        guard let read = try readObject() else { return Self.interpret([:]) }
        return Self.interpret(read.root, autoSwap: AutoSwapSwitch.setting(read.data))
    }

    /// 계정 하나의 상단바 토글을 바꾼다. 새로 읽은 문서에서 그 키 하나만 바꾸고 나머지는 보존한다.
    @discardableResult
    func setShowInMenuBar(_ shown: Bool, slug: String) throws(PolicyConfigError) -> PolicyConfig {
        var root = try readObject()?.root ?? [:]
        var accounts = root[Self.accountsKey] as? [String: Any] ?? [:]
        var entry = accounts[slug] as? [String: Any] ?? [:]
        entry[Self.menuBarToggleKey] = shown
        accounts[slug] = entry
        root[Self.accountsKey] = accounts
        return try write(root)
    }

    /// 드롭다운 계정 목록의 정렬 기준을 바꾼다. 새로 읽은 문서의 `menu` 객체에서 그 키 하나만 바꾸고
    /// `menu` 안팎의 나머지는 보존한다. `menu` 가 객체가 아니면 객체로 바꾼다.
    @discardableResult
    func setAccountSort(_ order: AccountSortOrder) throws(PolicyConfigError) -> PolicyConfig {
        var root = try readObject()?.root ?? [:]
        var menu = root[Self.menuKey] as? [String: Any] ?? [:]
        menu[Self.accountSortKey] = order.rawValue
        root[Self.menuKey] = menu
        return try write(root)
    }

    /// 문서를 직렬화해 원자적으로 쓰고, 쓴 문서를 다시 해석한다.
    private func write(_ root: [String: Any]) throws(PolicyConfigError) -> PolicyConfig {
        let data: Data
        do {
            data = try JSONSerialization.data(
                withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        } catch {
            throw .writeFailed(String(describing: error))
        }
        do {
            try writer.writeAtomic(data, to: url)
        } catch {
            throw .writeFailed(String(describing: error))
        }
        return Self.interpret(root, autoSwap: AutoSwapSwitch.setting(data))
    }

    /// 읽은 바이트와 그 객체. 자동 스왑 판정은 같은 바이트로 한다.
    private func readObject() throws(PolicyConfigError) -> (data: Data, root: [String: Any])? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw .readFailed(String(describing: error))
        }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw .notAJSONObject
        }
        return (data, object)
    }

    /// 문서에서 표현 계층이 쓰는 부분만 뽑는다. 모르는 형태는 무시하고 실패하지 않는다 —
    /// 이 판독은 표시용이고, 정책 검증은 그것을 소비하는 스케줄러의 몫이다. 자동 스왑은 Kit 해석기가 이미
    /// 판정한 값을 싣는다.
    static func interpret(_ root: [String: Any], autoSwap: AutoSwapSetting = .disabled) -> PolicyConfig {
        var priorityByLane: [String: [String]] = [:]
        if let lanes = root[lanesKey] as? [String: Any] {
            for (lane, value) in lanes {
                guard let pool = (value as? [String: Any])?[poolKey] as? [Any] else { continue }
                let entries: [(slug: String, priority: Double, index: Int)] = pool.enumerated()
                    .compactMap { index, raw in
                        guard let entry = raw as? [String: Any],
                              let slug = entry[slugKey] as? String, !slug.isEmpty else { return nil }
                        let priority = UsageSnapshotReader.number(entry[priorityKey]) ?? .infinity
                        return (slug, priority, index)
                    }
                priorityByLane[lane] = entries
                    .sorted { ($0.priority, $0.index) < ($1.priority, $1.index) }
                    .map(\.slug)
            }
        }
        var toggles: [String: Bool] = [:]
        if let accounts = root[accountsKey] as? [String: Any] {
            for (slug, value) in accounts {
                guard let flag = (value as? [String: Any])?[menuBarToggleKey] as? NSNumber,
                      CFGetTypeID(flag) == CFBooleanGetTypeID() else { continue }
                toggles[slug] = flag.boolValue
            }
        }
        let accountSort = ((root[menuKey] as? [String: Any])?[accountSortKey] as? String)
            .flatMap(AccountSortOrder.init(rawValue:)) ?? .id
        return PolicyConfig(priorityByLane: priorityByLane, menuBarToggles: toggles, autoSwap: autoSwap,
                            accountSort: accountSort)
    }
}
