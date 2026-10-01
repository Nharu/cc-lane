import Foundation

/// 링크 치유의 결과. 「치유됨」·「막힘」·「대상 없음」만 감사 이벤트가 된다.
enum CLILinkHealOutcome: Equatable {
    /// 번들이 `.app` 이 아니거나 `.build` 아래의 개발 빌드다. 아무것도 하지 않는다.
    case notApplicable
    /// 번들의 `Contents/MacOS/cc-lane` 이 실행 가능하지 않다. 아무것도 하지 않는다.
    case targetMissing
    case alreadyCorrect
    case healed
    /// 링크 자리에 사람이 둔 일반 파일이나 디렉토리가 있다. 덮어쓰지 않는다.
    case blocked
    case failed(String)
}

/// `~/.local/bin/cc-lane` 이 실행 중인 번들의 CLI 를 가리키게 맞춘다.
///
/// 두 URL 을 주입받으므로 홈 디렉토리 API 를 쓰지 않는다 — 이 파일은 테스트 타깃에도 컴파일된다.
/// 링크 텍스트는 셸 쪽 적용·프로브와 바이트 단위로 비교하므로, 호출자는 셸의 `pwd -P` 와 같은
/// 정규형의 번들 URL 을 넘긴다.
struct CLILinkHealer {
    let bundleURL: URL
    let linkURL: URL

    /// 링크가 가리켜야 할 텍스트.
    var targetPath: String { bundleURL.path + "/Contents/MacOS/cc-lane" }

    func heal() -> CLILinkHealOutcome {
        guard bundleURL.pathExtension == "app",
              !bundleURL.standardizedFileURL.pathComponents.contains(".build") else {
            return .notApplicable
        }
        guard FileManager.default.isExecutableFile(atPath: targetPath) else { return .targetMissing }

        var info = stat()
        if lstat(linkURL.path, &info) != 0 {
            let code = errno
            guard code == ENOENT else { return .failed("lstat: \(String(cString: strerror(code)))") }
            do {
                try FileManager.default.createDirectory(
                    at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            } catch {
                return .failed("mkdir: \(error)")
            }
            guard symlink(targetPath, linkURL.path) == 0 else {
                return .failed("symlink: \(String(cString: strerror(errno)))")
            }
            return .healed
        }
        guard info.st_mode & S_IFMT == S_IFLNK else { return .blocked }
        if let text = try? FileManager.default.destinationOfSymbolicLink(atPath: linkURL.path),
           text == targetPath {
            return .alreadyCorrect
        }
        return replaceLink()
    }

    /// 같은 디렉토리에 임시 이름의 링크를 만들고 `rename(2)` 로 옮긴다. `rename` 은 대상 자리의
    /// 심볼릭 링크를 따라가지 않으므로, 디렉토리를 가리키는 링크도 그 안으로 들어가지 않고 링크
    /// 자체가 바뀐다.
    private func replaceLink() -> CLILinkHealOutcome {
        let temporary = linkURL.deletingLastPathComponent()
            .appendingPathComponent(".\(linkURL.lastPathComponent).heal-\(UUID().uuidString)")
        guard symlink(targetPath, temporary.path) == 0 else {
            return .failed("symlink: \(String(cString: strerror(errno)))")
        }
        guard rename(temporary.path, linkURL.path) == 0 else {
            let message = String(cString: strerror(errno))
            unlink(temporary.path)
            return .failed("rename: \(message)")
        }
        return .healed
    }
}
