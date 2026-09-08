import Foundation

/// vault 파일 트리의 멱등 생성.
///
/// **이미 있으면 모드를 확인하고 어긋나면 시끄럽게 실패한다.** 조용히 고치지 않는 이유는
/// 넓어진 모드가 사고가 아니라 다른 도구가 그 경로를 자기 것으로 만들었다는 신호일 수 있기
/// 때문이다 — 그 경우 모드를 되돌리는 것은 증거를 지우면서 원인을 남긴다.
///
/// 부트스트랩은 `EngineEnv` 만 받고 keychain 을 만지지 않는다.
enum VaultBootstrap {
    /// vault 디렉터리와 빈 풀 파일을 보장한다. 두 번 돌려도 바이트가 바뀌지 않는다.
    static func ensure(_ layout: VaultLayout) throws(VaultError) {
        for directory in layout.directories {
            try ensureDirectory(directory)
        }
        guard !FileManager.default.fileExists(atPath: layout.poolFile.path) else { return }
        try VaultFileIO.writeAtomically(PoolFile.empty.encoded(), to: layout.poolFile)
    }

    private static func ensureDirectory(_ url: URL) throws(VaultError) {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw .notADirectory(path: url.path) }
            let found = try mode(of: url)
            guard found == VaultLayout.directoryMode else {
                throw .directoryModeMismatch(
                    path: url.path, expected: VaultLayout.directoryMode, found: found
                )
            }
            return
        }
        do {
            try fm.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: VaultLayout.directoryMode)]
            )
        } catch {
            throw .directoryCreateFailed(path: url.path, message: String(describing: error))
        }
    }

    private static func mode(of url: URL) throws(VaultError) -> Int {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
        } catch {
            throw .fileReadFailed(path: url.path, message: String(describing: error))
        }
    }
}

/// vault 파일 쓰기. 임시 파일에 쓰고 모드를 좁힌 뒤 제자리로 옮긴다 — 넓은 모드의 파일이
/// 최종 경로에 잠깐이라도 존재하는 창을 만들지 않는다.
enum VaultFileIO {
    static func writeAtomically(_ data: Data, to url: URL) throws(VaultError) {
        let directory = url.deletingLastPathComponent()
        let temp = directory.appendingPathComponent(
            ".\(url.lastPathComponent).tmp-\(UUID().uuidString)"
        )
        do {
            try data.write(to: temp, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: VaultLayout.fileMode)],
                ofItemAtPath: temp.path
            )
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw .fileWriteFailed(path: url.path, message: String(describing: error))
        }
        let renamed = temp.withUnsafeFileSystemRepresentation { source in
            url.withUnsafeFileSystemRepresentation { destination in
                guard let source, let destination else { return Int32(-1) }
                return rename(source, destination)
            }
        }
        guard renamed == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temp)
            throw .fileWriteFailed(path: url.path, message: "rename errno \(code)")
        }
    }

    static func read(_ url: URL) throws(VaultError) -> Data {
        do {
            return try Data(contentsOf: url)
        } catch {
            throw .fileReadFailed(path: url.path, message: String(describing: error))
        }
    }
}

/// vault 파일 연산의 실패.
enum VaultError: Error, Equatable, Sendable {
    case notADirectory(path: String)
    case directoryModeMismatch(path: String, expected: Int, found: Int)
    case directoryCreateFailed(path: String, message: String)
    case fileReadFailed(path: String, message: String)
    case fileWriteFailed(path: String, message: String)
    case snapshotDecodeFailed(path: String, reason: AccountSnapshotError)
    case poolDecodeFailed(path: String, reason: PoolFileError)
}
