import Darwin

/// 운영 프로세스 표. **하위 프로세스를 만들지 않는다** — 모든 판독이 커널에 직접 묻는 시스템
/// 호출이다. 이 디렉터리에서 커널·파일 시스템 호출을 부르는 파일은 이것 하나다.
struct DarwinProcessTable: ProcessTableSource {
    /// 스냅숏 데이터 조회를 몇 번까지 시도하는가. 크기 조회와 데이터 조회 사이에 표가 커지면
    /// 커널이 `ENOMEM` 을 내고, 그때만 크기를 다시 재서 재시도한다.
    static let snapshotAttemptLimit = 3

    init() {}

    /// 호출한 프로세스의 실 uid. 운영 센서스가 「다른 사용자」를 가르는 기준이다.
    static func invokingUID() -> uid_t {
        getuid()
    }

    func snapshot() -> SnapshotRead {
        Self.snapshotWithRetry(
            querySize: {
                var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
                var size = 0
                if sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) != 0 {
                    return .failed(errno: errno)
                }
                return .bytes(size)
            },
            queryData: { capacity in
                var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
                let stride = MemoryLayout<kinfo_proc>.stride
                var buffer = [kinfo_proc](repeating: kinfo_proc(), count: capacity / stride + 1)
                var size = buffer.count * stride
                let code: Int32 = buffer.withUnsafeMutableBytes { raw in
                    sysctl(&mib, u_int(mib.count), raw.baseAddress, &size, nil, 0) == 0 ? 0 : errno
                }
                if code != 0 { return .failed(errno: code) }
                return .entries(buffer.prefix(size / stride).map(Self.entry(from:)))
            })
    }

    func kernelEntry(_ pid: pid_t) -> KernelEntryRead {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        if sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) != 0 {
            return .failed(errno: errno)
        }
        // 거둬진 pid 는 성공한 호출이 0 바이트를 돌려주는 것으로, 좀비는 p_stat 으로만 드러난다.
        if size == 0 { return .absent }
        let entry = Self.entry(from: info)
        if entry.isZombie { return .zombie }
        return .alive(imageName: entry.imageName, start: entry.start)
    }

    func imagePath(_ pid: pid_t) -> PathRead {
        // 버퍼 크기는 C 의 PROC_PIDPATHINFO_MAXSIZE 정의와 같은 값이다. 그 매크로는 Swift 로
        // 들어오지 않는다.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        if length <= 0 { return .failed(errno: errno) }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        return .path(String(decoding: bytes, as: UTF8.self))
    }

    func argumentArea(_ pid: pid_t) -> ArgumentAreaRead {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        if sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) != 0 {
            return .failed(errno: errno)
        }
        var bytes = [UInt8](repeating: 0, count: size)
        let code: Int32 = bytes.withUnsafeMutableBytes { raw in
            sysctl(&mib, u_int(mib.count), raw.baseAddress, &size, nil, 0) == 0 ? 0 : errno
        }
        if code != 0 { return .failed(errno: code) }
        return .bytes(ArgumentArea(bytes: Array(bytes.prefix(size))))
    }

    /// 크기 조회로 크기를 재고 1/8 여유를 둔 버퍼로 데이터를 읽는다. 데이터 조회가 `ENOMEM` 이면
    /// 크기부터 다시 재서 `snapshotAttemptLimit` 번까지 시도한다. 그 밖의 실패는 곧바로 돌려준다.
    ///
    /// 두 호출을 클로저로 받는 순수 도우미라, 원할 때 재현되지 않는 커널 경합 없이 재시도 규칙을
    /// 시험할 수 있다.
    static func snapshotWithRetry(querySize: () -> SnapshotSizeRead,
                                  queryData: (_ capacity: Int) -> SnapshotRead) -> SnapshotRead {
        var lastCode = ENOMEM
        for _ in 0..<snapshotAttemptLimit {
            let size: Int
            switch querySize() {
            case .bytes(let measured):
                size = measured
            case .failed(let code):
                return .failed(errno: code)
            }
            switch queryData(size + size / 8) {
            case .entries(let entries):
                return .entries(entries)
            case .failed(let code):
                if code != ENOMEM { return .failed(errno: code) }
                lastCode = code
            }
        }
        return .failed(errno: lastCode)
    }

    private static func entry(from info: kinfo_proc) -> ProcessTableEntry {
        let proc = info.kp_proc
        let start = proc.p_un.__p_starttime
        return ProcessTableEntry(
            pid: proc.p_pid,
            imageName: withUnsafeBytes(of: proc.p_comm) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            },
            uid: info.kp_eproc.e_ucred.cr_uid,
            isZombie: Int32(proc.p_stat) == SZOMB,
            start: ProcessStartTime(seconds: Int64(start.tv_sec), microseconds: Int32(start.tv_usec)))
    }
}

/// 스냅숏 크기 조회의 결과.
enum SnapshotSizeRead: Sendable, Equatable {
    case bytes(Int)
    case failed(errno: Int32)
}

/// 운영 경로 정규화. 심볼릭 링크와 `/var` → `/private/var` 를 풀고 대소문자를 디스크의 철자로
/// 맞춘다. Foundation 의 경로 표준화는 그러지 않으므로 쓰지 않는다.
struct RealpathResolver: PathResolving {
    init() {}

    func resolve(_ absolutePath: String) -> PathResolution {
        guard let resolved = realpath(absolutePath, nil) else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return .nonexistent }
            return .failed(errno: code)
        }
        defer { free(resolved) }
        return .resolved(String(cString: resolved))
    }
}
