import Darwin
import Foundation

/// 계정 디렉터리 준비·재연결의 실패.
enum ProvisionError: Error, Equatable, Sendable {
    /// 계정 디렉터리 이름 자리에 디렉터리가 아닌 것이 있다.
    case notADirectory(path: String)
    /// 이미 있는 계정 디렉터리의 모드가 소유자 전용이 아니다.
    case directoryModeMismatch(path: String, expected: Int, found: Int)
    case directoryCreateFailed(path: String, errno: Int32)
    /// 재연결은 디렉터리를 만들지 않는다 — 없는 계정을 재연결로 만들면 준비의 모드 검사를 우회한다.
    case accountDirectoryMissing(path: String)
    case statFailed(path: String, errno: Int32)
    case linkFailed(path: String, errno: Int32)
    case moveAsideFailed(path: String, errno: Int32)
}

/// 계정 디렉터리를 만들고 빠진 공유 링크를 채운다. 멱등이다.
///
/// **이미 있는 실물은 덮어쓰지 않는다.** 링크 자리에 일반 파일이 있다면 그것은 사람이 둔 계정별
/// 설정이거나 설정 쓰기가 링크를 치환한 흔적이고, 어느 쪽이든 내용을 가진 파일이다. 준비가 그것을
/// 지우면 되돌릴 수 없으므로 드리프트로 보고하고 처분은 재연결(옆으로 옮겨 둠)에 맡긴다.
///
/// **이미 있는 디렉터리의 모드를 고치지 않는다.** 넓어진 모드는 다른 도구가 그 경로를 자기 것으로
/// 만들었다는 신호일 수 있어, 조용히 되돌리면 증거를 지우면서 원인을 남긴다(vault 부트스트랩과
/// 같은 규칙).
struct AccountProvisioner: Sendable {
    let layout: AccountHomeLayout

    init(layout: AccountHomeLayout) {
        self.layout = layout
    }

    /// 준비 뒤의 검사 결과를 돌려준다. 원본이 없는 항목은 링크를 만들지 않는다 — 끊긴 링크를
    /// 미리 깔아 두면 원본이 없다는 사실이 「링크 있음」 뒤로 숨는다.
    @discardableResult
    func provision(_ id: AccountDirID) throws(ProvisionError) -> AccountDriftReport {
        try ensureDirectory(id)
        let inspector = AccountDriftInspector(layout: layout)
        for item in SharedItem.allCases where inspector.state(of: item, in: id) == .missing {
            let link = layout.linkLocation(item, in: id)
            if let code = FileOps.makeSymlink(at: link, pointingTo: layout.linkTarget(item)) {
                throw .linkFailed(path: link.path, errno: code)
            }
        }
        return inspector.inspect(id)
    }

    private func ensureDirectory(_ id: AccountDirID) throws(ProvisionError) {
        let url = layout.accountDirectory(id)
        switch FileNode.at(url) {
        case .directory(let permissions):
            guard permissions == AccountHomeLayout.directoryMode else {
                throw .directoryModeMismatch(path: url.path, expected: AccountHomeLayout.directoryMode,
                                             found: permissions)
            }
        case .absent:
            let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return mkdir(path, mode_t(AccountHomeLayout.directoryMode))
            }
            guard rc == 0 else { throw .directoryCreateFailed(path: url.path, errno: errno) }
            // mkdir 의 모드는 umask 로 좁혀질 뿐 넓어지지는 않지만, 결과를 확인하지 않으면 그 사실이
            // 가정으로 남는다. 방금 만든 디렉터리는 이 도구의 것이므로 여기서는 모드를 맞춰도 된다.
            guard chmod(url.path, mode_t(AccountHomeLayout.directoryMode)) == 0 else {
                throw .directoryCreateFailed(path: url.path, errno: errno)
            }
        case .unreadable(let code):
            throw .statFailed(path: url.path, errno: code)
        case .symlink, .regularFile, .other:
            throw .notADirectory(path: url.path)
        }
    }
}
