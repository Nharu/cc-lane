import Foundation

/// 재연결이 항목 하나에 한 일.
enum RelinkAction: Equatable, Sendable {
    /// 이미 링크였다.
    case unchanged
    /// 빠진 링크를 만들었다.
    case created
    /// 다른 곳을 가리키던 링크를 원본을 가리키게 바꿨다. 이전 대상을 싣는다.
    case retargeted(previous: String)
    /// 링크 자리의 실물을 옆으로 옮기고 링크를 만들었다. 옮겨 둔 경로를 싣는다.
    case movedAsideAndLinked(movedTo: String)
    /// 고치지 않았다 — 원본이 없거나 조회가 실패했다. 이 도구가 만들 수 없는 것을 지어내지 않는다.
    case reportedOnly(SharedItemState)
}

/// 재연결 결과.
struct RelinkReport: Equatable, Sendable {
    let id: AccountDirID
    let actions: [(item: SharedItem, action: RelinkAction)]
    /// 재연결 뒤의 검사 결과.
    let after: AccountDriftReport

    func action(for item: SharedItem) -> RelinkAction? {
        actions.first { $0.item == item }?.action
    }

    static func == (lhs: RelinkReport, rhs: RelinkReport) -> Bool {
        lhs.id == rhs.id && lhs.after == rhs.after
            && lhs.actions.map(\.item) == rhs.actions.map(\.item)
            && lhs.actions.map(\.action) == rhs.actions.map(\.action)
    }
}

/// 드리프트한 공유 링크를 되살린다.
///
/// **아무것도 지우지 않는다.** 링크 자리의 실물은 같은 디렉터리의
/// `<이름>.cc-lane-drift-<UTC 시각>` 으로 옮겨 둔다 — 그 실물은 설정 쓰기가 링크를 치환하며
/// 남긴 것일 수 있고, 그렇다면 공유 원본에 반영되지 않은 사람의 변경을 담고 있다. 옮겨 둔
/// 파일은 사람이 원본과 비교해 합칠 수 있게 남는다.
///
/// 잘못된 대상을 가리키는 링크는 임시 링크를 만든 뒤 `rename(2)` 로 덮는다. 링크를 먼저 지우고
/// 새로 만들면 그 사이에 이름이 비는 창이 생기고, 그 창에 CLI 가 기동하면 공유 항목 없이 뜬다.
struct AccountRelinker: Sendable {
    let layout: AccountHomeLayout
    /// 옮겨 둔 이름의 시각. 주입한다 — 시험이 이름을 결정적으로 단언할 수 있어야 한다.
    let now: @Sendable () -> Date

    init(layout: AccountHomeLayout, now: @escaping @Sendable () -> Date = Date.init) {
        self.layout = layout
        self.now = now
    }

    static let driftSuffix = ".cc-lane-drift-"

    func relink(_ id: AccountDirID) throws(ProvisionError) -> RelinkReport {
        let inspector = AccountDriftInspector(layout: layout)
        let directory = layout.accountDirectory(id)
        switch inspector.directoryState(of: id) {
        case .present:
            break
        case .missing:
            throw .accountDirectoryMissing(path: directory.path)
        case .notADirectory:
            throw .notADirectory(path: directory.path)
        case .modeMismatch(let found):
            throw .directoryModeMismatch(path: directory.path, expected: AccountHomeLayout.directoryMode,
                                         found: found)
        case .unreadable(let code):
            throw .statFailed(path: directory.path, errno: code)
        }

        let stamp = Self.stamp(now())
        var actions: [(item: SharedItem, action: RelinkAction)] = []
        for item in SharedItem.allCases {
            let state = inspector.state(of: item, in: id)
            let link = layout.linkLocation(item, in: id)
            let target = layout.linkTarget(item)
            let action: RelinkAction
            switch state {
            case .linked:
                action = .unchanged
            case .missing:
                if let code = FileOps.makeSymlink(at: link, pointingTo: target) {
                    throw .linkFailed(path: link.path, errno: code)
                }
                action = .created
            case .wrongTarget(let previous):
                try replaceLink(at: link, pointingTo: target, stamp: stamp)
                action = .retargeted(previous: previous)
            case .replaced:
                // 원본이 없는데 실물을 옮기면 그 자리에 끊긴 링크만 남는다 — 실물이 유일한 사본일
                // 수 있으므로 원본이 있을 때만 옮긴다.
                guard FileManager.default.fileExists(atPath: layout.source(item).path) else {
                    action = .reportedOnly(.sourceMissing)
                    break
                }
                let aside = try moveAside(link, stamp: stamp)
                if let code = FileOps.makeSymlink(at: link, pointingTo: target) {
                    throw .linkFailed(path: link.path, errno: code)
                }
                action = .movedAsideAndLinked(movedTo: aside.path)
            case .sourceMissing, .unreadable:
                action = .reportedOnly(state)
            }
            actions.append((item: item, action: action))
        }
        return RelinkReport(id: id, actions: actions, after: inspector.inspect(id))
    }

    private func replaceLink(at link: URL, pointingTo target: String, stamp: String) throws(ProvisionError) {
        let staging = link.deletingLastPathComponent()
            .appendingPathComponent(".\(link.lastPathComponent).cc-lane-relink-\(stamp)-\(UUID().uuidString)")
        if let code = FileOps.makeSymlink(at: staging, pointingTo: target) {
            throw .linkFailed(path: staging.path, errno: code)
        }
        // 덮기가 실패하면 임시 링크는 그대로 남는다. 지우지 않는다는 규칙의 예외를 만들지 않으며,
        // 남은 점 파일이 실패가 어디서 났는지를 가리킨다.
        if let code = FileOps.rename(staging, to: link) {
            throw .linkFailed(path: link.path, errno: code)
        }
    }

    /// 실물을 옆 이름으로 옮긴다. 같은 초에 두 번 돌면 이름이 겹치므로 겹치지 않는 이름을 찾는다 —
    /// `rename(2)` 는 대상이 있으면 덮어쓰므로, 확인 없이 옮기면 앞서 옮겨 둔 실물이 사라진다.
    private func moveAside(_ url: URL, stamp: String) throws(ProvisionError) -> URL {
        let base = url.lastPathComponent + Self.driftSuffix + stamp
        let parent = url.deletingLastPathComponent()
        var candidate = parent.appendingPathComponent(base)
        var counter = 2
        while FileNode.at(candidate) != .absent {
            candidate = parent.appendingPathComponent("\(base)-\(counter)")
            counter += 1
        }
        if let code = FileOps.rename(url, to: candidate) {
            throw .moveAsideFailed(path: url.path, errno: code)
        }
        return candidate
    }

    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: date)
    }
}
