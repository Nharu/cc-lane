import Foundation

/// 공유 항목 하나의 상태.
enum SharedItemState: Equatable, Sendable {
    /// 원본의 절대 경로를 가리키는 링크이고 원본이 있다.
    case linked
    /// 계정 디렉터리에 그 이름이 없다. 원본은 있다.
    case missing
    /// 링크이지만 다른 곳을 가리킨다. 실제 대상을 싣는다.
    case wrongTarget(actual: String)
    /// 링크가 있어야 할 자리에 실물이 있다. 설정 쓰기가 링크를 일반 파일로 치환하면 여기로 온다.
    case replaced(ReplacedKind)
    /// 공유 원본 쪽 항목이 없다. 이 도구가 만들 수 있는 것이 아니므로 고치지 않고 보고만 한다.
    case sourceMissing
    /// 조회 자체가 실패했다.
    case unreadable(errno: Int32)
}

/// 링크 자리를 차지한 실물의 종류.
enum ReplacedKind: Equatable, Sendable {
    case file
    case directory
    case other
}

/// 계정 디렉터리 자체의 상태.
enum AccountDirectoryState: Equatable, Sendable {
    case present
    case missing
    /// 디렉터리가 아니다(링크 포함). 계정 디렉터리를 링크로 두면 그 대상이 같은 이름 글롭의
    /// 보호를 받는다는 보장이 없다.
    case notADirectory
    case modeMismatch(found: Int)
    case unreadable(errno: Int32)
}

/// 계정 하나의 검사 결과.
struct AccountDriftReport: Equatable, Sendable {
    let id: AccountDirID
    let directory: AccountDirectoryState
    /// ``SharedItem/allCases`` 순서. 디렉터리가 없거나 디렉터리가 아니면 비어 있다 — 그 안을
    /// 들여다본 결과가 없는데 항목별 상태를 채우면 지어낸 값이 된다.
    let items: [(item: SharedItem, state: SharedItemState)]

    /// 디렉터리가 정상이 아니거나 링크가 아닌 항목이 하나라도 있으면 참. 드리프트한 계정은
    /// 라우팅에서 배제되고 보고된다.
    var isDrifted: Bool {
        directory != .present || items.contains { $0.state != .linked }
    }

    func state(of item: SharedItem) -> SharedItemState? {
        items.first { $0.item == item }?.state
    }

    static func == (lhs: AccountDriftReport, rhs: AccountDriftReport) -> Bool {
        lhs.id == rhs.id && lhs.directory == rhs.directory
            && lhs.items.map(\.item) == rhs.items.map(\.item)
            && lhs.items.map(\.state) == rhs.items.map(\.state)
    }
}

/// 여러 계정을 한 번에 본 결과 — `account check` 가 부르는 형태.
struct AccountCheckReport: Equatable, Sendable {
    /// 요청 순서 그대로.
    let accounts: [AccountDriftReport]

    /// 라우팅에서 배제할 계정.
    var excluded: [AccountDirID] { accounts.filter(\.isDrifted).map(\.id) }
    var isClean: Bool { excluded.isEmpty }
}

/// 계정 디렉터리의 드리프트를 읽기 전용으로 판정한다.
///
/// **던지지 않는다.** 한 계정의 조회 실패는 그 계정의 보고서 안에 상태로 실리고 다음 계정의
/// 검사는 그대로 진행된다 — 검사가 던지면 드리프트한 계정 하나가 나머지 계정의 판정을 통째로
/// 가리고, 밤 실행은 그 한 계정 때문에 멈추지 않아야 한다.
struct AccountDriftInspector: Sendable {
    let layout: AccountHomeLayout

    init(layout: AccountHomeLayout) {
        self.layout = layout
    }

    func inspect(_ id: AccountDirID) -> AccountDriftReport {
        let directory = directoryState(of: id)
        guard directory == .present || isModeOnly(directory) else {
            return AccountDriftReport(id: id, directory: directory, items: [])
        }
        let items = SharedItem.allCases.map { item in (item: item, state: state(of: item, in: id)) }
        return AccountDriftReport(id: id, directory: directory, items: items)
    }

    func inspectAll(_ ids: [AccountDirID]) -> AccountCheckReport {
        AccountCheckReport(accounts: ids.map(inspect))
    }

    func directoryState(of id: AccountDirID) -> AccountDirectoryState {
        switch FileNode.at(layout.accountDirectory(id)) {
        case .absent:
            return .missing
        case .directory(let permissions):
            return permissions == AccountHomeLayout.directoryMode ? .present : .modeMismatch(found: permissions)
        case .unreadable(let code):
            return .unreadable(errno: code)
        case .symlink, .regularFile, .other:
            return .notADirectory
        }
    }

    func state(of item: SharedItem, in id: AccountDirID) -> SharedItemState {
        let sourcePresent = FileManager.default.fileExists(atPath: layout.source(item).path)
        switch FileNode.at(layout.linkLocation(item, in: id)) {
        case .absent:
            return sourcePresent ? .missing : .sourceMissing
        case .symlink(let destination):
            guard destination == layout.linkTarget(item) else { return .wrongTarget(actual: destination) }
            return sourcePresent ? .linked : .sourceMissing
        case .regularFile:
            return .replaced(.file)
        case .directory:
            return .replaced(.directory)
        case .other:
            return .replaced(.other)
        case .unreadable(let code):
            return .unreadable(errno: code)
        }
    }

    /// 모드만 어긋난 디렉터리는 안을 들여다볼 수 있다 — 항목 상태를 함께 보고해야 사람이 한 번에
    /// 고칠 수 있다.
    private func isModeOnly(_ state: AccountDirectoryState) -> Bool {
        if case .modeMismatch = state { return true }
        return false
    }
}
