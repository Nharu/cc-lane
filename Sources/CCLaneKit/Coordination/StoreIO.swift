import Darwin
import Foundation

/// 공유 원자 쓰기 프리미티브. mkstemp(대상 같은 디렉토리) → write → fsync/F_FULLFSYNC → fchmod
/// → rename(2) → 디렉토리 fsync 순으로, 기존 파일을 전부-옛/전부-새로 교체한다.
/// temp가 대상과 같은 디렉토리에 있어 rename이 intra-filesystem·원자적이다. JSONSerialization 미사용.
package enum StoreIO {

    /// POSIX 파일 모드. 락·상태·로그 파일은 0600, 디렉토리는 0700.
    package struct FilePermissions: Sendable, Equatable {
        package let raw: mode_t
        package init(raw: mode_t) { self.raw = raw }
        package static let ownerReadWrite = FilePermissions(raw: 0o600)
        package static let ownerAll = FilePermissions(raw: 0o700)
    }

    /// 이중 durability tier. .standard=plain fsync(드라이브 캐시까지), .full=F_FULLFSYNC(플래터 배리어).
    /// state.json만 .full, 그 외 우리 파일은 .standard.
    package enum Durability: Sendable { case standard, full }

    /// 대상 파일을 원자적으로 교체 기록한다. 실패 시 temp를 unlink하고 던진다.
    package static func writeAtomic(_ data: Data, to url: URL,
                                    permissions: FilePermissions = .ownerReadWrite,
                                    durability: Durability = .standard) throws {
        let dir = url.deletingLastPathComponent()
        var template = Array(dir.appendingPathComponent("tmp.XXXXXX").path.utf8CString)
        let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        if fd < 0 { throw StoreError.tempCreateFailed(errno: errno) }
        // mkstemp는 플래그를 받지 않으므로 생성 직후 close-on-exec을 건다. 락 fd가 아니라
        // crash-exact와는 무관하지만, 자식에게 상속시킬 이유가 없는 fd라는 점은 같다.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let tempPath = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }

        func fail(_ makeError: (Int32) -> StoreError, closing: Bool) -> StoreError {
            let captured = errno
            if closing { close(fd) }
            unlink(tempPath)
            return makeError(captured)
        }

        // 전체 바이트 write (short write·EINTR 처리).
        do {
            try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                guard let base = buffer.baseAddress, buffer.count > 0 else { return }
                var offset = 0
                while offset < buffer.count {
                    let n = write(fd, base + offset, buffer.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw fail(StoreError.writeFailed, closing: true)
                    }
                    offset += n
                }
            }
        } catch let error as StoreError {
            throw error
        }

        // 파일 durability flush.
        let fileSyncRc: Int32
        switch durability {
        case .standard: fileSyncRc = fsync(fd)
        case .full: fileSyncRc = fcntl(fd, F_FULLFSYNC)
        }
        if fileSyncRc != 0 { throw fail(StoreError.fsyncFailed, closing: true) }

        if fchmod(fd, permissions.raw) != 0 { throw fail(StoreError.permissionSetFailed, closing: true) }

        close(fd)

        if rename(tempPath, url.path) != 0 { throw fail(StoreError.renameFailed, closing: false) }

        // rename 뒤 디렉토리 엔트리 durability. 파일 배리어는 rename **이전**에 발행되고 그 fd는
        // rename 전에 닫히므로, rename 뒤에 file-fd 배리어를 다시 거는 것은 불가능하다(EBADF).
        // 따라서 .full tier가 커밋된 이름까지 플래터 durability를 얻으려면 이 디렉토리 fd에
        // F_FULLFSYNC를 발행해야 한다 — plain fsync(dir)만으로는 드라이브 캐시까지다.
        let dirFd = Darwin.open(dir.path, O_RDONLY | O_CLOEXEC)
        if dirFd >= 0 {
            switch durability {
            case .standard: _ = fsync(dirFd)
            case .full: _ = fcntl(dirFd, F_FULLFSYNC)
            }
            close(dirFd)
        }
    }

    /// mkdir -p. 이미 존재하면 무해.
    package static func ensureDirectory(at url: URL, permissions: FilePermissions = .ownerAll) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: permissions.raw)])
    }

    /// 파일 바이트를 읽는다. 부재 → nil, 존재하나 못 읽음 → throw.
    package static func readData(at url: URL) throws -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw StoreError.readFailed(errno: errno)
        }
        defer { close(fd) }
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                throw StoreError.readFailed(errno: errno)
            }
            if n == 0 { break }
            out.append(contentsOf: chunk[0..<n])
        }
        return out
    }
}

/// StoreIO 실패 타입. MutationFault.store의 payload라 Equatable 필수 — 그래서 decode 실패는
/// Error가 아니라 String 이유로 담아 Equatable을 유지한다.
package enum StoreError: Error, Equatable, Sendable {
    case tempCreateFailed(errno: Int32)
    case writeFailed(errno: Int32)
    case fsyncFailed(errno: Int32)
    case renameFailed(errno: Int32)
    case permissionSetFailed(errno: Int32)
    case readFailed(errno: Int32)
    case decodeFailed(reason: String)
    /// 봉투 스키마 버전 불일치. 손상된 durable로 취급해 저하·기동 거부로 처리한다.
    case schemaMismatch(found: Int, expected: Int)

    /// 오라클 error_code 패리티 문자열.
    package var code: String {
        switch self {
        case .tempCreateFailed, .writeFailed, .fsyncFailed, .renameFailed, .permissionSetFailed, .readFailed:
            return "IO_FAILED"
        case .decodeFailed:
            return "JSON_PARSE_FAILED"
        case .schemaMismatch:
            // 오라클에 대응물이 없는 우리 네임스페이스 문자열. state.json 전용이라 어떤 차등
            // 비교에도 닿지 않는다. found/expected를 살린 의미가 뭉개지므로 기존 코드를 재사용하지 않는다.
            return "SCHEMA_MISMATCH"
        }
    }
}
