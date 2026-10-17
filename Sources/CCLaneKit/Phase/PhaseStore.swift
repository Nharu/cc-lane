import Darwin
import Foundation

/// 운용 단계 기록 쓰기의 실패. 싣는 것은 경로와 errno 뿐이다.
package enum PhaseStoreError: Error, Equatable, Sendable {
    /// 다른 프로세스가 기록 락을 쥐고 놓지 않았다.
    case lockTimedOut(path: String)
    case lockFailed(path: String, errno: Int32)
    case directoryUnavailable(path: String)
    case store(path: String, StoreError)
}

/// 쓰기 하나의 결과.
package struct PhaseWriteResult: Sendable, Equatable {
    /// 새로 쓴 기록.
    package let record: OperatingPhaseRecord
    /// 읽을 수 없는 기존 파일(읽기 실패나 손상)을 덮어썼다. 호출자가 경고를 낸다.
    package let overwroteUnreadable: Bool
}

/// 운용 단계 기록 파일(`phase.json`)의 판독과 원자적 기록.
///
/// 쓰는 쪽은 cc-lane CLI 하나이고 읽는 쪽은 라우터다. 읽기-변형-쓰기 전체를 같은 디렉터리의 락 파일에 대한
/// `flock` 아래에서 한다 — 두 CLI 가 동시에 써도 서로의 변경을 지우지 않게. 판독은 락을 잡지 않는다 — 쓰기가
/// 원자적이라 늘 온전한 파일을 읽는다. 판독은 파일을 바꾸지 않으므로, 마감이 지난 몰아 쓰기를 되써 넣지 않는다.
///
/// 읽을 수 없는 기존 파일은 쓰기를 막지 않는다. 손상된 파일이 모든 쓰기를 막으면, 라우터가 그 파일을
/// 쉼/`corrupt` 로 읽는 동안 운영자가 몰아 쓰기를 선언할 길이 없다.
package struct PhaseStore: Sendable {
    package let file: URL
    var lockBudget: Duration = .seconds(5)

    package init(file: URL) {
        self.file = file
    }

    init(file: URL, lockBudget: Duration) {
        self.file = file
        self.lockBudget = lockBudget
    }

    /// 사용량 파일과 같은 상태 디렉터리의 기록. borrow.json 과 같은 관용구다.
    package init(environment: UsageEnvironment) {
        self.init(file: environment.usageDirectory.appendingPathComponent(OperatingPhaseRecord.fileName))
    }

    var lockFile: URL { file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).lock") }

    // MARK: 판독

    /// 파일 종류를 `lstat` 으로 먼저 보고 심링크를 따라가지 않는다. 심링크나 일반 파일이 아닌 것은 손상이다.
    package func read() -> OperatingPhaseRead {
        let path = file.path
        var info = stat()
        if lstat(path, &info) != 0 {
            return errno == ENOENT ? .absent : .unreadable
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return .corrupt }
        // 확인과 열기 사이에 심링크나 FIFO 로 바뀐 파일도 따라가거나 막히지 않게 연다.
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            switch errno {
            case ENOENT: return .absent
            case ELOOP: return .corrupt
            default: return .unreadable
            }
        }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0 else { return .unreadable }
        guard opened.st_mode & S_IFMT == S_IFREG else { return .corrupt }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                return .unreadable
            }
            if count == 0 { break }
            data.append(contentsOf: chunk[0..<count])
        }
        return OperatingPhaseCodec.decode(data)
    }

    // MARK: 변형

    /// 몰아 쓰기를 선언한다. 마감만 갈아 끼우고 몰아 쓰기 시간은 그대로 둔다.
    @discardableResult
    package func declareBurst(until: Int64, now: Int64) throws(PhaseStoreError) -> PhaseWriteResult {
        try mutate { existing in
            OperatingPhaseRecord(phase: OperatingPhase.burst.rawValue, setAtEpoch: now, untilEpoch: until,
                                 burstLengthSeconds: Self.retainedLength(existing))
        }
    }

    /// 쉼을 선언한다. 몰아 쓰기 시간은 그대로 둔다.
    @discardableResult
    package func declareRest(now: Int64) throws(PhaseStoreError) -> PhaseWriteResult {
        try mutate { existing in
            OperatingPhaseRecord(phase: OperatingPhase.rest.rawValue, setAtEpoch: now, untilEpoch: nil,
                                 burstLengthSeconds: Self.retainedLength(existing))
        }
    }

    /// 몰아 쓰기 시간을 바꾼다. 유효한 기존 기록이 있으면 나머지 원시값은 그대로 두고, 없거나 읽을 수 없으면
    /// 쉼 기록을 새로 만든다.
    @discardableResult
    package func setBurstLength(_ seconds: Int64, now: Int64) throws(PhaseStoreError) -> PhaseWriteResult {
        try mutate { existing in
            guard var record = existing else {
                return OperatingPhaseRecord(phase: OperatingPhase.rest.rawValue, setAtEpoch: now, untilEpoch: nil,
                                            burstLengthSeconds: seconds)
            }
            record.burstLengthSeconds = seconds
            return record
        }
    }

    /// 유효한 기존 기록의 범위 안 몰아 쓰기 시간, 아니면 기본값.
    private static func retainedLength(_ existing: OperatingPhaseRecord?) -> Int64 {
        guard let length = existing?.burstLengthSeconds,
              OperatingPhaseRecord.burstLengthRange.contains(length)
        else { return OperatingPhaseRecord.defaultBurstLength }
        return length
    }

    /// 락 아래에서 현재 기록을 읽고 `body` 가 만든 기록을 쓴다. `body` 는 유효한 기존 기록을 받고, 파일이 없거나
    /// 읽을 수 없으면 `nil` 을 받는다.
    private func mutate(_ body: (OperatingPhaseRecord?) -> OperatingPhaseRecord) throws(PhaseStoreError)
        -> PhaseWriteResult {
        let directory = file.deletingLastPathComponent()
        do {
            try StoreIO.ensureDirectory(at: directory)
        } catch {
            throw .directoryUnavailable(path: directory.path)
        }
        let lockPath = lockFile.path
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if fd < 0 { throw .lockFailed(path: lockPath, errno: errno) }
        defer { close(fd) }
        try acquire(fd, path: lockPath)
        defer { _ = flock(fd, LOCK_UN) }

        let existing: OperatingPhaseRecord?
        let overwrote: Bool
        switch read() {
        case .absent:
            (existing, overwrote) = (nil, false)
        case .unreadable, .corrupt:
            (existing, overwrote) = (nil, true)
        case .valid(let record):
            (existing, overwrote) = (record, false)
        }
        let record = body(existing)
        do {
            try StoreIO.writeAtomic(OperatingPhaseCodec.encode(record), to: file, permissions: .ownerReadWrite)
        } catch let error as StoreError {
            throw .store(path: file.path, error)
        } catch {
            throw .store(path: file.path, .writeFailed(errno: EIO))
        }
        return PhaseWriteResult(record: record, overwroteUnreadable: overwrote)
    }

    private func acquire(_ fd: Int32, path: String) throws(PhaseStoreError) {
        let deadline = Date().addingTimeInterval(lockBudget.phaseSeconds)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return }
            let captured = errno
            if captured == EINTR { continue }
            guard captured == EWOULDBLOCK || captured == EAGAIN else {
                throw .lockFailed(path: path, errno: captured)
            }
            if Date() >= deadline { throw .lockTimedOut(path: path) }
            usleep(20_000)
        }
    }
}

private extension Duration {
    var phaseSeconds: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
