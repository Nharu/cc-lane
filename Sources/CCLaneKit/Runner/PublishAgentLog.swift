import Foundation

/// 주기 발행 잡의 로그 `<상태 루트>/cc-lane/log/usage-publisher.log`.
///
/// 상주하는 한 수명은 틱마다 그 틱 발행의 LF 의 줄을 쓴 뒤 실행 줄 하나를 쓰고, 그 사이에 닫힌 토큰만
/// 담은 수명 줄과 배치 뒤 발행의 요약 줄이 끼인다. 이 줄들에는 시각도 토큰도 없으므로 실행을 가리는 것은
/// 실행 줄뿐이다. 회전은 `AuditLog.rotateIfNeeded()` 의 절차를 따르되 일반 파일만
/// 돌리고 세대는 하나다 — 줄 찾기가 `.log` 와 `.log.1` 만 보기 때문이다.
package struct PublishAgentLog: Sendable {
    package static let fileName = "usage-publisher.log"
    package static let directoryName = "log"
    package static let defaultRotateAtBytes = 1 << 20

    package let directory: URL
    private let rotateAtBytes: Int
    /// 한도 확인과 잠금 사이의 이음매. 시험이 그 사이에 이름을 바꿔 둔다.
    private let afterThresholdCheck: @Sendable () -> Void

    package init(directory: URL, rotateAtBytes: Int = PublishAgentLog.defaultRotateAtBytes,
                 afterThresholdCheck: @escaping @Sendable () -> Void = {}) {
        self.directory = directory
        self.rotateAtBytes = rotateAtBytes
        self.afterThresholdCheck = afterThresholdCheck
    }

    /// 발행기와 같은 해석의 상태 루트 아래 로그.
    package init(environment: UsageEnvironment) {
        self.init(directory: environment.usageDirectory.appendingPathComponent(Self.directoryName, isDirectory: true))
    }

    package var path: URL { directory.appendingPathComponent(Self.fileName) }
    package var rotatedPath: URL { directory.appendingPathComponent(Self.fileName + ".1") }
    /// 회전이 `path` 와 `.1` 만 rename 하고 이 파일은 건드리지 않으므로 잠금의 정체가 회전을 넘어 같다.
    package var lockPath: URL { directory.appendingPathComponent(Self.fileName + ".lock") }

    // MARK: 실행 줄

    package struct RunnerLine: Equatable, Sendable {
        package let epoch: Int64
        package let exit: Int32
        /// 형식에 맞는 토큰. `-` 이면 nil.
        package let token: String?

        package init(epoch: Int64, exit: Int32, token: String?) {
            self.epoch = epoch
            self.exit = exit
            self.token = token
        }
    }

    private static let marker = " publish-agent run exit="
    private static let tokenMarker = " token="

    /// `YYYY-MM-DDTHH:MM:SSZ publish-agent run exit=<n> token=<t|->`. 시각은 UTC 로 초 단위 내림이다.
    package static func format(at date: Date, exit: Int32, token: String?) -> String {
        let epoch = Int64(date.timeIntervalSince1970.rounded(.down))
        let shown = PublishAgentToken.isWellFormed(token) ? token! : "-"
        return timestamp(epoch) + marker + String(exit) + tokenMarker + shown
    }

    /// 실행 줄 형식이 아니면 nil. 소수 초가 붙은 줄과 `token=` 이 없는 줄도 형식이 아니다.
    package static func parse(_ line: some StringProtocol) -> RunnerLine? {
        let text = String(line)
        guard let markerRange = text.range(of: marker) else { return nil }
        let stamp = String(text[..<markerRange.lowerBound])
        guard let epoch = epoch(of: stamp) else { return nil }
        let rest = text[markerRange.upperBound...]
        guard let tokenRange = rest.range(of: tokenMarker) else { return nil }
        let exitText = rest[..<tokenRange.lowerBound]
        guard isDecimal(exitText), let exit = Int32(exitText) else { return nil }
        let tokenText = String(rest[tokenRange.upperBound...])
        if tokenText == "-" { return RunnerLine(epoch: epoch, exit: exit, token: nil) }
        guard PublishAgentToken.isWellFormed(tokenText) else { return nil }
        return RunnerLine(epoch: epoch, exit: exit, token: tokenText)
    }

    private static func isDecimal(_ text: Substring) -> Bool {
        let digits = text.hasPrefix("-") ? text.dropFirst() : text
        return !digits.isEmpty && digits.utf8.allSatisfy { (0x30...0x39).contains($0) }
    }

    private static func timestamp(_ epoch: Int64) -> String {
        var seconds = time_t(epoch)
        var parts = tm()
        gmtime_r(&seconds, &parts)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", Int(parts.tm_year) + 1900, Int(parts.tm_mon) + 1,
                      Int(parts.tm_mday), Int(parts.tm_hour), Int(parts.tm_min), Int(parts.tm_sec))
    }

    /// 정확히 `YYYY-MM-DDTHH:MM:SSZ` 인 시각만 받는다. 범위 밖의 값은 다시 찍은 문자열이 달라 걸러진다.
    private static func epoch(of stamp: String) -> Int64? {
        let bytes = Array(stamp.utf8)
        guard bytes.count == 20 else { return nil }
        let separators: [Int: UInt8] = [4: 0x2D, 7: 0x2D, 10: 0x54, 13: 0x3A, 16: 0x3A, 19: 0x5A]
        for (index, byte) in bytes.enumerated() {
            if let expected = separators[index] {
                guard byte == expected else { return nil }
            } else {
                guard (0x30...0x39).contains(byte) else { return nil }
            }
        }
        func field(_ start: Int, _ length: Int) -> Int32 {
            bytes[start..<(start + length)].reduce(Int32(0)) { $0 * 10 + Int32($1 - 0x30) }
        }
        var parts = tm()
        parts.tm_year = field(0, 4) - 1900
        parts.tm_mon = field(5, 2) - 1
        parts.tm_mday = field(8, 2)
        parts.tm_hour = field(11, 2)
        parts.tm_min = field(14, 2)
        parts.tm_sec = field(17, 2)
        let epoch = Int64(timegm(&parts))
        return timestamp(epoch) == stamp ? epoch : nil
    }

    // MARK: 회전과 준비

    /// 크기가 한도 이상인 일반 파일이면 `.1` 로 돌린다. 실패를 내지 않는다 — 회전은 다음 실행으로
    /// 미뤄질 뿐이다.
    package func rotateIfNeeded() {
        // (가) 순수 syscall 필터. 권위 있는 판정은 잠금 안의 (다)다.
        guard needsRotation() else { return }
        afterThresholdCheck()

        // (나) 회전마다 새 open file description 을 연다. 열기·잠금 실패면 이번에는 건너뛴다.
        let fd = Darwin.open(lockPath.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if fd < 0 { return }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { return }

        // (다) 경로를 다시 본다 — 잠금을 기다리는 사이 다른 실행이 이미 돌렸으면 여기서 멈춘다.
        guard needsRotation() else { return }

        // (라) 기존 `.1` 은 대체된다. 실패는 다음 실행에 맡긴다.
        _ = rename(path.path, rotatedPath.path)
        _ = flock(fd, LOCK_UN)
    }

    private func needsRotation() -> Bool {
        var info = stat()
        guard lstat(path.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        return Int(info.st_size) >= rotateAtBytes
    }

    package enum Preparation: Equatable, Sendable {
        /// 이어 쓰기로 연 로그. 호출자가 닫는다.
        case opened(fd: Int32)
        case failed(stage: Stage, errno: Int32)
    }

    package enum Stage: String, Equatable, Sendable {
        case directory
        case open
    }

    /// 디렉터리를 0700 으로 만들고, 회전하고, 로그를 연다. 던지지 않는다 — 로그 실패로 발행을 멈추지
    /// 않으므로 호출자는 실패한 단계와 errno 를 한 줄 남기고 계속한다.
    package func prepare() -> Preparation {
        let created = Self.makeDirectory(directory.path)
        if created != 0 { return .failed(stage: .directory, errno: created) }
        rotateIfNeeded()
        let fd = Darwin.open(path.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        if fd < 0 { return .failed(stage: .open, errno: errno) }
        return .opened(fd: fd)
    }

    /// 로그 디렉터리만 만든다(이미 있으면 그대로). 실패면 errno, 성공이면 0.
    package func ensureDirectory() -> Int32 {
        Self.makeDirectory(directory.path)
    }

    /// `mkdir -p` 를 0700 으로. 없는 성분만 만든다.
    private static func makeDirectory(_ path: String) -> Int32 {
        var info = stat()
        if stat(path, &info) == 0 {
            return (info.st_mode & S_IFMT) == S_IFDIR ? 0 : ENOTDIR
        }
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty, parent != path {
            let parentResult = makeDirectory(parent)
            if parentResult != 0 { return parentResult }
        }
        if mkdir(path, 0o700) != 0 {
            let captured = errno
            if captured == EEXIST, stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR { return 0 }
            return captured
        }
        return 0
    }

    // MARK: 줄 찾기

    package struct Found: Equatable, Sendable {
        package let line: RunnerLine
        /// 실행 줄 원문.
        package let text: String
        package let file: URL
        /// 같은 파일에서 바로 앞 실행 줄 뒤(없으면 파일 처음)부터 이 줄 앞까지의, 실행 줄이 아닌 줄.
        package let precedingLines: [String]
    }

    /// `notBefore` 이후의, 같은 토큰을 단 가장 최근 실행 줄. 토큰이 다르거나 `-` 인 줄은 찾지 않는다.
    package func findRunnerLine(notBefore: Int64, token: String) -> Found? {
        last { $0.token == token && $0.epoch >= notBefore }
    }

    /// 토큰과 무관한 마지막 실행 줄.
    package func lastRunnerLine() -> Found? {
        last { _ in true }
    }

    /// 이 토큰을 단 마지막 실행 줄.
    package func lastRunnerLine(token: String) -> Found? {
        last { $0.token == token }
    }

    /// 새 파일부터 본다 — `.log` 의 줄은 `.log.1` 의 줄보다 나중에 쓰였다.
    private func last(where matches: (RunnerLine) -> Bool) -> Found? {
        for file in [path, rotatedPath] {
            if let found = Self.last(in: file, where: matches) { return found }
        }
        return nil
    }

    private static func last(in file: URL, where matches: (RunnerLine) -> Bool) -> Found? {
        guard let data = try? StoreIO.readData(at: file) else { return nil }
        let lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        var lastIndex: Int?
        for (index, text) in lines.enumerated() {
            if let line = parse(text), matches(line) { lastIndex = index }
        }
        guard let lastIndex, let line = parse(lines[lastIndex]) else { return nil }
        var preceding: [String] = []
        var index = lastIndex - 1
        while index >= 0, parse(lines[index]) == nil {
            preceding.insert(lines[index], at: 0)
            index -= 1
        }
        return Found(line: line, text: lines[lastIndex], file: file, precedingLines: preceding)
    }
}
