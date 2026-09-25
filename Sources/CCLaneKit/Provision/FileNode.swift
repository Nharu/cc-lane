import Darwin
import Foundation

/// 경로 하나를 **따라가지 않고** 본 결과.
///
/// 드리프트 판정은 링크 자체를 봐야 한다 — 링크를 따라가는 조회(`fileExists` 류)는 링크가 원본
/// 파일로 치환된 경우와 링크가 살아 있는 경우를 같은 답으로 돌려주므로, 이 판정에서 가장 중요한
/// 둘을 가를 수 없다. 그래서 `lstat(2)` 로 본다.
enum FileNode: Equatable, Sendable {
    case absent
    case symlink(destination: String)
    case regularFile
    case directory(permissions: Int)
    /// 소켓·FIFO·장치 파일 등.
    case other
    /// 없음과 구별되는 조회 실패. 없음으로 접으면 권한 문제가 「링크 없음」으로 보고되어 재연결이
    /// 그 자리에 새 링크를 만들려 들고, 그 시도가 다시 같은 이유로 실패한다.
    case unreadable(errno: Int32)

    static func at(_ url: URL) -> FileNode {
        var info = stat()
        let rc: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return lstat(path, &info)
        }
        guard rc == 0 else {
            let code = errno
            return code == ENOENT ? .absent : .unreadable(errno: code)
        }
        switch info.st_mode & S_IFMT {
        case S_IFLNK:
            guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else {
                return .unreadable(errno: EIO)
            }
            return .symlink(destination: destination)
        case S_IFREG:
            return .regularFile
        case S_IFDIR:
            return .directory(permissions: Int(info.st_mode & 0o7777))
        default:
            return .other
        }
    }
}

/// 준비·재연결이 쓰는 원시 파일 연산. 실패를 errno 째로 돌려준다 — Foundation 의 에러 래핑은
/// 「이미 있다」와 「권한 없다」를 같은 모양으로 감싸 호출자가 둘을 가르려면 문자열을 봐야 한다.
enum FileOps {
    static func makeSymlink(at link: URL, pointingTo target: String) -> Int32? {
        let rc = link.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return symlink(target, path)
        }
        return rc == 0 ? nil : errno
    }

    static func rename(_ source: URL, to destination: URL) -> Int32? {
        let rc = source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to -> Int32 in
                guard let from, let to else { return -1 }
                return Darwin.rename(from, to)
            }
        }
        return rc == 0 ? nil : errno
    }
}
