import Darwin
import Foundation
@testable import CCLaneKit

/// 픽스처 uid. 센서스는 이 중 `me` 로 호출된다.
enum FixtureUID {
    static let me: uid_t = 501
    static let other: uid_t = 502
}

/// 가짜 표의 프로세스 하나. 스냅숏 항목과 pid 별 판독의 대본을 함께 둔다.
struct FixtureProcess: Sendable {
    var pid: pid_t
    var imageName: String
    var uid: uid_t = FixtureUID.me
    var isZombie = false
    var start = ProcessStartTime(seconds: 1_700_000_000, microseconds: 250)
    var imagePath: PathRead
    var argumentArea: ArgumentAreaRead
    /// 재확인의 답. `nil` 이면 스냅숏과 같은 정체로 살아 있다.
    var recheck: KernelEntryRead?

    var entry: ProcessTableEntry {
        ProcessTableEntry(pid: pid, imageName: imageName, uid: uid, isZombie: isZombie, start: start)
    }

    static let nativeImage = "/Users/me/.local/share/claude/versions/2.1.283"
    static let nodeImage = "/opt/homebrew/bin/node"

    /// 네이티브 설치 claude. 환경은 `KEY=value` 문자열 그대로다.
    static func nativeClaude(pid: pid_t, uid: uid_t = FixtureUID.me,
                             argv: [String] = ["claude"], environment: [String]) -> FixtureProcess {
        FixtureProcess(
            pid: pid, imageName: "2.1.283", uid: uid,
            imagePath: .path(nativeImage),
            argumentArea: .bytes(CensusArgumentBytes(execPath: nativeImage, argv: argv, environment: environment).area))
    }

    /// node 이미지.
    static func node(pid: pid_t, uid: uid_t = FixtureUID.me,
                     argv: [String], environment: [String]) -> FixtureProcess {
        FixtureProcess(
            pid: pid, imageName: "node", uid: uid,
            imagePath: .path(nodeImage),
            argumentArea: .bytes(CensusArgumentBytes(execPath: nodeImage, argv: argv, environment: environment).area))
    }

    /// claude 후보가 아닌 프로세스.
    static func bystander(pid: pid_t, imageName: String = "zsh", isZombie: Bool = false) -> FixtureProcess {
        FixtureProcess(pid: pid, imageName: imageName, isZombie: isZombie,
                       imagePath: .path("/bin/\(imageName)"),
                       argumentArea: .bytes(CensusArgumentBytes(execPath: "/bin/\(imageName)", argv: [imageName], environment: []).area))
    }
}

/// 가짜 프로세스 표. 잠금으로 지키고, 메서드별·pid 별 호출 수를 센다.
final class FixtureProcessTable: ProcessTableSource, @unchecked Sendable {
    enum Method: Hashable, Sendable {
        case kernelEntry, imagePath, argumentArea
    }

    private let lock = NSLock()
    private let snapshotAnswer: SnapshotRead
    private let scripts: [pid_t: FixtureProcess]
    private var snapshots = 0
    private var calls: [Method: [pid_t: Int]] = [:]

    /// `unlisted` 는 pid 별 판독에는 답하지만 스냅숏에 나오지 않는 프로세스다 — 스냅숏 뒤에
    /// 시작한 프로세스의 모양이다.
    init(_ processes: [FixtureProcess], unlisted: [FixtureProcess] = []) {
        snapshotAnswer = .entries(processes.map(\.entry))
        var scripts: [pid_t: FixtureProcess] = [:]
        for process in processes + unlisted { scripts[process.pid] = process }
        self.scripts = scripts
    }

    init(snapshotFailure code: Int32) {
        snapshotAnswer = .failed(errno: code)
        scripts = [:]
    }

    var snapshotCount: Int {
        lock.lock(); defer { lock.unlock() }
        return snapshots
    }

    func count(_ method: Method, _ pid: pid_t) -> Int {
        lock.lock(); defer { lock.unlock() }
        return calls[method]?[pid] ?? 0
    }

    func count(_ method: Method) -> Int {
        lock.lock(); defer { lock.unlock() }
        return calls[method]?.values.reduce(0, +) ?? 0
    }

    /// pid 별 판독(재확인 포함)의 총수.
    var perPidReadCount: Int {
        count(.kernelEntry) + count(.imagePath) + count(.argumentArea)
    }

    func perPidReadCount(_ pid: pid_t) -> Int {
        count(.kernelEntry, pid) + count(.imagePath, pid) + count(.argumentArea, pid)
    }

    func snapshot() -> SnapshotRead {
        lock.lock(); defer { lock.unlock() }
        snapshots += 1
        return snapshotAnswer
    }

    func kernelEntry(_ pid: pid_t) -> KernelEntryRead {
        guard let script = record(.kernelEntry, pid) else { return .absent }
        return script.recheck ?? .alive(imageName: script.imageName, start: script.start)
    }

    func imagePath(_ pid: pid_t) -> PathRead {
        record(.imagePath, pid)?.imagePath ?? .failed(errno: ESRCH)
    }

    func argumentArea(_ pid: pid_t) -> ArgumentAreaRead {
        record(.argumentArea, pid)?.argumentArea ?? .failed(errno: EINVAL)
    }

    private func record(_ method: Method, _ pid: pid_t) -> FixtureProcess? {
        lock.lock(); defer { lock.unlock() }
        calls[method, default: [:]][pid, default: 0] += 1
        return scripts[pid]
    }
}

/// 가짜 경로 정규화. 대본에 없는 경로는 `fallback` 으로 답하고, 요청받은 경로를 순서대로 남긴다.
final class FixtureResolver: PathResolving, @unchecked Sendable {
    enum Fallback: Sendable {
        /// 절대 경로를 그대로 정규 경로로 돌려준다.
        case identity
        case nonexistent
    }

    private let lock = NSLock()
    private let answers: [String: PathResolution]
    private let fallback: Fallback
    private var requests: [String] = []

    init(_ answers: [String: PathResolution] = [:], fallback: Fallback = .identity) {
        self.answers = answers
        self.fallback = fallback
    }

    /// 요청받은 경로의 순서 있는 기록.
    var calls: [String] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }

    func resolve(_ absolutePath: String) -> PathResolution {
        lock.lock()
        requests.append(absolutePath)
        lock.unlock()
        if let answer = answers[absolutePath] { return answer }
        switch fallback {
        case .identity:
            return .resolved(absolutePath)
        case .nonexistent:
            return .nonexistent
        }
    }
}

/// `KERN_PROCARGS2` 배치를 만든다. 기본값은 커널이 쓰는 모양 그대로이고, 시험이 필드마다
/// 어긋나게 줄 수 있다.
struct CensusArgumentBytes {
    /// `nil` 이면 `argv.count`.
    var argc: Int32?
    var execPath: [UInt8]
    /// `nil` 이면 `exec_path` 와 종결 NUL 을 8 바이트 배수로 올리는 NUL 패딩.
    var padding: [UInt8]?
    var argv: [String]
    /// argv 뒤 NUL 연속의 길이.
    var nulRunLength = 0
    var environment: [[UInt8]]
    var apple: [String] = ["executable_path=/fixture/claude", "ptr_munge=", "main_stack="]
    /// 끝에 NUL 없이 붙이는 바이트.
    var unterminatedTail: [UInt8] = []

    init(argc: Int32? = nil, execPath: String = "/fixture/claude", padding: [UInt8]? = nil,
         argv: [String] = ["claude"], nulRunLength: Int = 0, environment: [String] = [],
         rawEnvironment: [[UInt8]] = [], apple: [String]? = nil, unterminatedTail: [UInt8] = []) {
        self.argc = argc
        self.execPath = Array(execPath.utf8)
        self.padding = padding
        self.argv = argv
        self.nulRunLength = nulRunLength
        self.environment = environment.map { Array($0.utf8) } + rawEnvironment
        if let apple { self.apple = apple }
        self.unterminatedTail = unterminatedTail
    }

    var bytes: [UInt8] {
        var out: [UInt8] = []
        let count = UInt32(bitPattern: argc ?? Int32(argv.count))
        for shift in [0, 8, 16, 24] as [UInt32] { out.append(UInt8(truncatingIfNeeded: count >> shift)) }
        out += execPath
        out.append(0)
        let used = execPath.count + 1
        out += padding ?? [UInt8](repeating: 0, count: (used + 7) / 8 * 8 - used)
        for argument in argv { out += Array(argument.utf8); out.append(0) }
        out += [UInt8](repeating: 0, count: nulRunLength)
        for string in environment { out += string; out.append(0) }
        for string in apple { out += Array(string.utf8); out.append(0) }
        out += unterminatedTail
        return out
    }

    var area: ArgumentArea { ArgumentArea(bytes: bytes) }
}

/// 판정에서 원인 목록을 꺼낸다. `.idle`·`.live` 는 빈 목록이다.
func causes(of verdict: DirLiveness) -> [UndeterminedReason] {
    switch verdict {
    case .idle, .live:
        return []
    case .undeterminable(_, _, let causes):
        return causes
    }
}

/// 판정에서 프로세스별 원인만 꺼낸다.
func processCauses(of verdict: DirLiveness) -> [UndeterminedCause] {
    causes(of: verdict).compactMap { reason in
        if case .process(let process) = reason { return process.cause }
        return nil
    }
}

/// 판정의 센 내역. `.idle` 은 빈 내역이다.
func counted(of verdict: DirLiveness) -> DirUsage {
    switch verdict {
    case .idle:
        return .empty
    case .live(_, let counted), .undeterminable(_, let counted, _):
        return counted
    }
}

/// 판정의 정규 경로.
func resolvedPath(of verdict: DirLiveness) -> String? {
    switch verdict {
    case .idle(let path), .live(let path, _):
        return path
    case .undeterminable(let path, _, _):
        return path
    }
}
