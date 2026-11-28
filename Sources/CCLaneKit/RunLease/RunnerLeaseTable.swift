import Darwin
import Foundation

/// 실행 임대 표를 판정할 수 없는 이유.
enum RunnerLeaseFault: Equatable, Sendable {
    case notADirectory(path: String)
    case directoryUnreadable(path: String, errno: Int32)
    /// 읽지 못했거나 비었거나 JSON 이 아닌 임대 파일이 부팅 뒤에 있다(부팅 시각을 모르면 언제든).
    case entryUnreadable(path: String)
    /// JSON 이지만 실행 임대 기록으로 받을 수 없다. `why` 는 검증의 사유 토큰이다.
    case invalidRecord(path: String, why: String)

    /// 결함이 가리키는 경로. 디렉터리 결함이면 표 디렉터리, 파일 결함이면 그 파일이다.
    var path: String {
        switch self {
        case .notADirectory(let path), .directoryUnreadable(let path, _),
             .entryUnreadable(let path), .invalidRecord(let path, _):
            return path
        }
    }

    /// 사람용 문구. 파일 하나가 표를 막으면 그 파일을 판독에서 빼는 격리 명령을 같이 싣는다 — 옮긴 이름은
    /// `.json` 으로 끝나지 않아 나열되지 않는다.
    var describe: String {
        switch self {
        case .notADirectory(let path):
            return "실행 임대 표 자리에 디렉터리가 아닌 것이 있다: \(path)"
        case .directoryUnreadable(let path, let code):
            return "실행 임대 표를 나열하지 못했다(errno \(code)): \(path)"
        case .entryUnreadable(let path):
            return "부팅 뒤에 쓰인 실행 임대 파일을 읽지 못했거나 JSON 이 아니다: \(path). " + Self.quarantine(path)
        case .invalidRecord(let path, let why):
            return "실행 임대 기록으로 받을 수 없다(\(why)): \(path). " + Self.quarantine(path)
        }
    }

    private static func quarantine(_ path: String) -> String {
        "확인 뒤 `mv '\(path)' '\(path).quarantine'` 로 옮기면 판독에서 빠진다"
    }
}

enum RunnerLeaseTableRead: Equatable, Sendable {
    /// 판정 가능한 표의 모든 유효 기록. 죽은 임대도 들어 있다.
    case table([RunnerLease])
    /// 표 전체를 믿을 수 없다. **닫힌 실패다** — 산 임대를 놓쳤을 수 있다.
    case undecidable(RunnerLeaseFault)
}

/// 잠금 구간의 진입·쓰기·풀기 실패.
enum RunnerLeaseTableError: Error, Equatable, Sendable {
    /// 다른 쓰는 쪽이 예산 동안 잠금을 놓지 않았다.
    case lockTimeout(path: String)
    case lockFailed(path: String, errno: Int32)
    case directoryCreateFailed(path: String, errno: Int32)
    case notADirectory(path: String)
    case writeFailed(path: String, errno: Int32)
    case removeFailed(path: String, errno: Int32)
    /// 쓰려던 기록이 판독의 검증을 통과하지 못했다. `why` 는 검증의 사유 토큰이다.
    case invalidRecord(why: String)
    /// id 가 소문자 16진 32자가 아니다.
    case malformedID
}

/// cc-lane 이 소유하는 실행 임대 표.
///
/// 판독(``read()``)은 잠금을 잡지도 파일을 지우지도 않는다. 쓰는 쪽은 ``withLock(_:)`` 하나로 들어와 디렉터리
/// 마련, `.lock` 의 배타 잠금, 죽은 기록 정리를 거친 뒤 호출자의 클로저 안에서 ``RunnerLeaseWriter`` 로
/// 쓰고 푼다. 이 표 밖의 디렉터리에는 아무것도 만들지 않는다.
struct RunnerLeaseTable: Sendable {
    static let lockFileName = ".lock"

    let directory: URL
    let probe: any ProcessProbing
    /// 부팅 시각(epoch 초). 모르면 `nil` 이고, 그러면 부팅 이전 파일 건너뛰기와 지우기가 없다.
    let bootEpoch: @Sendable () -> Int64?
    /// 잠금 대기 예산. 같은 모듈의 다른 저장소와 같은 5초다.
    let lockBudget: Duration

    init(directory: URL, probe: any ProcessProbing, bootEpoch: @escaping @Sendable () -> Int64?,
         lockBudget: Duration = .seconds(5)) {
        self.directory = directory
        self.probe = probe
        self.bootEpoch = bootEpoch
        self.lockBudget = lockBudget
    }

    var lockFile: URL { directory.appendingPathComponent(Self.lockFileName) }

    // MARK: 판독

    func read() -> RunnerLeaseTableRead {
        let path = directory.path
        switch FileNode.at(directory) {
        case .absent:
            return .table([])
        case .directory, .symlink:
            break
        case .unreadable(let code):
            return .undecidable(.directoryUnreadable(path: path, errno: code))
        case .regularFile, .other:
            return .undecidable(.notADirectory(path: path))
        }
        let names: [String]
        switch listing() {
        case .names(let listed): names = listed
        case .fault(let fault): return .undecidable(fault)
        }
        var leases: [RunnerLease] = []
        for name in names where Self.isRecordName(name) {
            let entry = directory.appendingPathComponent(name)
            guard let value = RouterLeaseTable.parse(entry) else {
                // 나열과 판독 사이에 사라진 파일은 풀린 임대다.
                if case .absent = FileNode.at(entry) { continue }
                // 부팅 전에 마지막으로 쓰인 파일의 보유자는 부팅과 함께 모두 죽었다.
                if isWrittenBeforeBoot(entry) { continue }
                return .undecidable(.entryUnreadable(path: entry.path))
            }
            switch RunnerLease.validate(value, stem: Self.stem(name)) {
            case .valid(let lease):
                leases.append(lease)
            case .invalid(let why):
                return .undecidable(.invalidRecord(path: entry.path, why: why))
            }
        }
        return .table(leases)
    }

    /// 판정 가능한 표의 산 임대만. 표를 판정할 수 없으면 `nil`.
    func liveLeases() -> [RunnerLease]? {
        guard case .table(let leases) = read() else { return nil }
        return leases.filter { RunnerLiveness.isLive($0, probe: probe) }
    }

    /// 점으로 시작하지 않고 `.json` 으로 끝나는 이름. `.lock`·임시 파일·격리한 `.json.quarantine` 은 아니다.
    static func isRecordName(_ name: String) -> Bool {
        !name.hasPrefix(".") && name.hasSuffix(RunnerLease.fileSuffix) && name.count > RunnerLease.fileSuffix.count
    }

    static func stem(_ name: String) -> String { String(name.dropLast(RunnerLease.fileSuffix.count)) }

    static func fileName(id: String) -> String { id + RunnerLease.fileSuffix }

    private enum Listing {
        case names([String])
        case fault(RunnerLeaseFault)
    }

    private func listing() -> Listing {
        do {
            return .names(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted())
        } catch {
            let code = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? Int(EIO)
            return .fault(.directoryUnreadable(path: directory.path, errno: Int32(code)))
        }
    }

    fileprivate func isWrittenBeforeBoot(_ entry: URL) -> Bool {
        guard let boot = bootEpoch(), let modified = RouterLeaseTable.modificationEpoch(entry) else { return false }
        return modified < boot
    }

    // MARK: 잠금 구간

    /// 디렉터리를 마련하고 `.lock` 을 배타로 잡은 뒤 정리하고 `body` 를 부른다. 끝나면 잠금을 푼다.
    ///
    /// 없는 디렉터리 구성 요소만 모드 700 으로 만들고, 이미 있는 디렉터리의 모드는 바꾸지 않는다. 잠금 파일은
    /// 없으면 모드 600 으로 생긴다. 예산 안에 잠금을 잡지 못하면 ``RunnerLeaseTableError/lockTimeout(path:)`` 다.
    func withLock<T>(_ body: (RunnerLeaseWriter) throws(RunnerLeaseTableError) -> T) throws(RunnerLeaseTableError) -> T {
        try prepareDirectory()
        let fd: Int32
        do {
            fd = try UsagePublisher.lock(lockFile, budget: lockBudget)
        } catch {
            switch error {
            case .lockTimedOut(let path): throw .lockTimeout(path: path)
            case .lockFailed(let path, let code): throw .lockFailed(path: path, errno: code)
            default: throw .lockFailed(path: lockFile.path, errno: EIO)
            }
        }
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        sweep()
        return try body(RunnerLeaseWriter(table: self))
    }

    private func prepareDirectory() throws(RunnerLeaseTableError) {
        var missing: [URL] = []
        var cursor = directory
        walk: while true {
            switch Self.directoryState(cursor) {
            case .directory:
                break walk
            case .notADirectory:
                throw .notADirectory(path: cursor.path)
            case .failed(let code):
                throw .directoryCreateFailed(path: cursor.path, errno: code)
            case .absent:
                missing.append(cursor)
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break walk }
                cursor = parent
            }
        }
        for component in missing.reversed() {
            let rc = component.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return mkdir(path, 0o700)
            }
            if rc != 0 {
                let code = errno
                // 다른 쓰는 쪽이 그 사이 만들었으면 그 디렉터리를 그대로 쓴다.
                if code == EEXIST, case .directory = Self.directoryState(component) { continue }
                throw .directoryCreateFailed(path: component.path, errno: code)
            }
            // umask 가 깎은 비트와 상관없이 새로 만든 디렉터리는 700 이다.
            _ = component.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return chmod(path, 0o700)
            }
        }
    }

    private enum DirectoryState {
        case directory
        case absent
        case notADirectory
        case failed(Int32)
    }

    /// 링크를 따라가 본다 — 표 디렉터리나 그 조상이 디렉터리를 가리키는 링크면 그 디렉터리를 쓴다.
    private static func directoryState(_ url: URL) -> DirectoryState {
        var info = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return stat(path, &info)
        }
        guard rc == 0 else {
            let code = errno
            return code == ENOENT ? .absent : .failed(code)
        }
        return info.st_mode & S_IFMT == S_IFDIR ? .directory : .notADirectory
    }

    /// 잠금을 쥔 동안만 부른다. 죽은 임대, 부팅 전에 쓰인 읽을 수 없는 파일, 죽은 쓰는 쪽이 남긴 점 임시 파일을
    /// 지운다. 유효하지 않은 JSON 기록은 언제 쓰였든 지우지 않는다 — 사람이 보고 옮길 몫이다. 지우지 못한 파일은
    /// 다음 쓰는 쪽이 다시 본다.
    private func sweep() {
        guard case .names(let names) = listing() else { return }
        for name in names {
            let entry = directory.appendingPathComponent(name)
            if name.hasPrefix(".") {
                if name != Self.lockFileName, case .regularFile = FileNode.at(entry) { unlink(entry.path) }
                continue
            }
            guard Self.isRecordName(name) else { continue }
            guard let value = RouterLeaseTable.parse(entry) else {
                if isWrittenBeforeBoot(entry) { unlink(entry.path) }
                continue
            }
            if case .valid(let lease) = RunnerLease.validate(value, stem: Self.stem(name)),
               !RunnerLiveness.isLive(lease, probe: probe) {
                unlink(entry.path)
            }
        }
    }
}

/// 잠금 구간 안에서만 받는 쓰기 손잡이. ``RunnerLeaseTable/withLock(_:)`` 밖에서는 만들 수 없다.
struct RunnerLeaseWriter {
    fileprivate let table: RunnerLeaseTable

    fileprivate init(table: RunnerLeaseTable) {
        self.table = table
    }

    /// 잠금을 쥔 채 표를 다시 읽는다.
    func read() -> RunnerLeaseTableRead { table.read() }

    /// 기록 하나를 넣는다. 같은 id 의 파일이 있으면 바꾼다.
    ///
    /// 점으로 시작하는 임시 파일(모드 600)에 쓰고, 쓴 바이트를 판독의 검증기로 다시 검사한 뒤 이름을 바꾼다.
    /// 판독자는 옛 파일이나 새 파일 하나만 본다.
    func write(_ lease: RunnerLease) throws(RunnerLeaseTableError) {
        guard RunnerLease.isWellFormedID(lease.id) else { throw .malformedID }
        let data = RunnerLease.encode(lease)
        guard let parsed = try? CanonJSON.parse(data) else { throw .invalidRecord(why: "not-json") }
        if case .invalid(let why) = RunnerLease.validate(parsed, stem: lease.id) { throw .invalidRecord(why: why) }
        let target = table.directory.appendingPathComponent(RunnerLeaseTable.fileName(id: lease.id))
        var template = Array(table.directory
            .appendingPathComponent("." + RunnerLeaseTable.fileName(id: lease.id) + ".tmp.XXXXXX").path.utf8CString)
        let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        if fd < 0 { throw .writeFailed(path: target.path, errno: errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let tempPath = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }

        func fail(closing: Bool) -> RunnerLeaseTableError {
            let code = errno
            if closing { close(fd) }
            unlink(tempPath)
            return .writeFailed(path: target.path, errno: code)
        }

        let written = data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Bool in
            guard let base = buffer.baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                let n = Darwin.write(fd, base + offset, buffer.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
        guard written else { throw fail(closing: true) }
        guard fchmod(fd, 0o600) == 0, fsync(fd) == 0 else { throw fail(closing: true) }
        close(fd)
        guard Darwin.rename(tempPath, target.path) == 0 else { throw fail(closing: false) }
        let directoryFD = Darwin.open(table.directory.path, O_RDONLY | O_CLOEXEC)
        if directoryFD >= 0 {
            _ = fsync(directoryFD)
            close(directoryFD)
        }
    }

    /// 그 id 의 기록을 지운다. 이미 없으면 성공이다.
    func remove(id: String) throws(RunnerLeaseTableError) {
        guard RunnerLease.isWellFormedID(id) else { throw .malformedID }
        let target = table.directory.appendingPathComponent(RunnerLeaseTable.fileName(id: id))
        guard unlink(target.path) != 0 else { return }
        let code = errno
        guard code == ENOENT else { throw .removeFailed(path: target.path, errno: code) }
    }
}
