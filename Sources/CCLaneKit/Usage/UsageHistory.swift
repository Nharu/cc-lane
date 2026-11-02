import Darwin
import Foundation

/// 계정별 창 값의 상시 이력(`usage-history/<UTC 날짜>.jsonl`), 스키마 `cc-lane-usage-history v1`.
///
/// 발행마다 계정마다 한 줄을 그 발행 시각의 UTC 날짜 파일에 덧붙이되, 그 계정이 마지막으로 쓴 줄과
/// `at` 을 뺀 값이 바이트까지 같고 시각 차가 0 이상 발행 주기 미만이면 그 계정 줄은 쓰지 않는다. 마지막으로
/// 쓴 줄은 그날 파일의 꼬리(64 KiB)에서, 그날 파일이 아직 없으면 전날 파일의 꼬리에서 찾는다. 꼬리 판독도
/// 같은 잠금 안이고, 읽지 못하면 직전 줄이 없는 것으로 보고 쓴다. 발행기가 usage.json 잠금 안에서
/// 부르므로 CLI 발행과 상주 발행이 섞여도 줄이 엉키지 않는다. 날짜 파일이 처음 생기는 발행에서 디렉터리를
/// 한 번 읽어 보존 기간(42일)보다 오래된 날짜 파일을 지우고, 그래도 합이 크기 상한(192 MiB)을 넘으면
/// 가장 오래된 날짜 파일부터 지운다. 그날 파일은 지우지 않는다.
///
/// 실패는 던지지 않는다 — 경고 문자열(경로와 사유 토큰)로 돌려주고, 발행의 성공과 usage.json 은 그대로다.
struct UsageHistory: Sendable {
    let directory: URL
    var retentionDays: Int64 = 42
    var sizeLimitBytes: Int64 = 192 * 1024 * 1024

    static let schema = "cc-lane-usage-history v1"

    /// 직전 줄을 찾으려고 날짜 파일 끝에서 읽는 상한(64 KiB). 계정 8개 기준 발행 약 29번 분량이다.
    static let tailReadLimit = 64 * 1024

    /// 문서의 계정마다 한 줄. 줄마다 정준 compact 출력과 개행이다.
    static func lines(document: UsageDocument) -> Data {
        var out = Data()
        for account in document.accounts {
            out.append(contentsOf: CanonJSON.encode(.object(line(account, at: document.writtenAtEpoch)), .compact))
            out.append(0x0A)
        }
        return out
    }

    private static func line(_ account: UsageAccount, at: Int64) -> JSONObject {
        var object = JSONObject()
        object.set("schema", .mint(schema))
        object.set("at", .mint(at))
        object.set("account", .mint(account.id))
        object.set("org_hash", account.orgHash.map { .mint($0.value) } ?? .null)
        object.set("status", account.status.map { .mint($0) } ?? .null)
        object.set("five_hour", window(account.fiveHour))
        object.set("seven_day", window(account.sevenDay))
        return object
    }

    /// 줄 객체에서 `at` 만 지운 정준 compact 바이트. 두 줄의 이것이 같으면 같은 값이다.
    private static func comparisonKey(_ object: JSONObject) -> Data {
        var object = object
        object.remove("at")
        return Data(CanonJSON.encode(.object(object), .compact))
    }

    private static func window(_ window: UsageWindow?) -> JSONValue {
        guard let window else { return .null }
        var object = JSONObject()
        object.set("u", window.utilizationNumber)
        object.set("resets_at", window.resetsAtNumber ?? .null)
        object.set("observed_at", window.observedAtNumber)
        return .object(object)
    }

    /// 그 발행의 줄을 덧붙이고, 날짜 파일이 새로 생겼으면 정리한다. 돌려주는 것은 경고 줄이다.
    ///
    /// 계정의 직전 줄과 `at` 을 뺀 값이 같고 시각 차가 0 이상 발행 주기 미만이면 그 계정 줄은 뺀다.
    /// 남은 줄이 없으면 아무것도 쓰지 않는다 — 날짜 파일을 만들지 않고 정리도 하지 않는다.
    func append(document: UsageDocument) -> [String] {
        guard !document.accounts.isEmpty else { return [] }
        do {
            try StoreIO.ensureDirectory(at: directory)
        } catch {
            return ["사용량 이력 디렉터리를 만들지 못했다(\(directory.path))"]
        }
        let today = UTCDay(epoch: document.writtenAtEpoch)
        let file = directory.appendingPathComponent(today.fileName)
        let isNewDay = !FileManager.default.fileExists(atPath: file.path)
        let previous = Self.lastLines(
            in: isNewDay ? directory.appendingPathComponent(UTCDay(number: today.number - 1).fileName) : file)
        var bytes = Data()
        for account in document.accounts {
            let object = Self.line(account, at: document.writtenAtEpoch)
            if let last = previous[account.id] {
                let (elapsed, overflow) = document.writtenAtEpoch.subtractingReportingOverflow(last.at)
                if !overflow, elapsed >= 0, elapsed < document.publishIntervalSeconds,
                   last.key == Self.comparisonKey(object) {
                    continue
                }
            }
            bytes.append(contentsOf: CanonJSON.encode(.object(object), .compact))
            bytes.append(0x0A)
        }
        guard !bytes.isEmpty else { return [] }
        var warnings: [String] = []
        if let code = JSONLineAppend.append(bytes, to: file) {
            warnings.append("사용량 이력 덧붙이기 실패 errno=\(code)(\(file.path))")
        }
        if isNewDay { warnings += prune(today: today) }
        return warnings
    }

    /// 날짜 파일 끝 `tailReadLimit` 바이트에서 계정마다 파일 순서상 마지막 줄의 `at` 과 비교 키.
    ///
    /// 꼬리가 줄 중간에서 시작하면 첫 개행까지를 버린다. 스키마가 다르거나 `at`·`account` 가 없는 줄은
    /// 건너뛴다. 열기·읽기 실패는 경고 없이 빈 결과다 — 그 결과는 「쓴다」이고 잃는 줄이 없다.
    private static func lastLines(in file: URL) -> [String: (at: Int64, key: Data)] {
        let fd = file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC)
        }
        if fd < 0 { return [:] }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return [:] }
        let start = max(0, Int64(info.st_size) - Int64(tailReadLimit))
        guard lseek(fd, off_t(start), SEEK_SET) == off_t(start) else { return [:] }
        let bounded = BoundedFileRead.read(limit: tailReadLimit) { maxCount in
            var buffer = [UInt8](repeating: 0, count: maxCount)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, maxCount) }
                if count > 0 { return .bytes(Data(buffer[0..<count])) }
                if count == 0 { return .endOfFile }
                if errno == EINTR { continue }
                return .failed
            }
        }
        guard case .contents(var data) = bounded else { return [:] }
        if start > 0 {
            guard let newline = data.firstIndex(of: 0x0A) else { return [:] }
            data = data.suffix(from: data.index(after: newline))
        }
        var last: [String: (at: Int64, key: Data)] = [:]
        for bytes in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            guard case .object(let object)? = try? CanonJSON.parse(Data(bytes)),
                  case .present(.string(let schema)) = object.get("schema"), schema.value == Self.schema,
                  case .present(.number(let at)) = object.get("at"), let atValue = at.int64Value,
                  case .present(.string(let account)) = object.get("account")
            else { continue }
            last[account.value] = (atValue, comparisonKey(object))
        }
        return last
    }

    /// 보존 기간 밖 날짜 파일을 지우고, 합이 상한을 넘으면 가장 오래된 것부터 지운다. 그날 파일은 남긴다.
    func prune(today: UTCDay) -> [String] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            return ["사용량 이력 디렉터리를 읽지 못했다(\(directory.path))"]
        }
        var files: [(day: UTCDay, url: URL, size: Int64)] = []
        for name in names {
            guard let day = UTCDay(fileName: name) else { continue }
            let url = directory.appendingPathComponent(name)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            files.append((day, url, Int64(info.st_size)))
        }
        files.sort { $0.day.number < $1.day.number }
        var warnings: [String] = []
        var kept: [(day: UTCDay, url: URL, size: Int64)] = []
        for file in files {
            if file.day.number < today.number - retentionDays {
                if unlink(file.url.path) != 0 { warnings.append("사용량 이력 정리 실패 errno=\(errno)(\(file.url.path))") }
            } else {
                kept.append(file)
            }
        }
        var total = kept.reduce(Int64(0)) { $0 + $1.size }
        for file in kept where total > sizeLimitBytes && file.day.number < today.number {
            if unlink(file.url.path) == 0 {
                total -= file.size
            } else {
                warnings.append("사용량 이력 정리 실패 errno=\(errno)(\(file.url.path))")
            }
        }
        return warnings
    }
}

/// 이력 한 줄을 되읽은 것. 대조 명령이 쓴다.
struct UsageHistoryLine: Equatable, Sendable {
    struct Window: Equatable, Sendable {
        let u: Double
        let resetsAt: Double?
        /// 트래커가 그 창을 갱신한 시각. 줄에 없거나 유한한 수가 아니면 `nil` 이다.
        var observedAt: Double? = nil
    }

    let at: Int64
    let account: String
    let orgHash: String?
    let fiveHour: Window?
    let sevenDay: Window?

    func window(_ window: ResetPassWindow) -> Window? {
        switch window {
        case .fiveHour: return fiveHour
        case .sevenDay: return sevenDay
        }
    }

    /// 스키마가 다르거나 `at`·`account` 가 없는 줄은 건너뛴다.
    static func parse(_ data: Data) -> [UsageHistoryLine] {
        data.split(separator: 0x0A, omittingEmptySubsequences: true).compactMap { bytes in
            guard case .object(let object)? = try? CanonJSON.parse(Data(bytes)),
                  case .present(.string(let schema)) = object.get("schema"), schema.value == UsageHistory.schema,
                  case .present(.number(let at)) = object.get("at"), let atValue = at.int64Value,
                  case .present(.string(let account)) = object.get("account")
            else { return nil }
            var orgHash: String?
            if case .present(.string(let value)) = object.get("org_hash"), !value.value.isEmpty {
                orgHash = value.value
            }
            return UsageHistoryLine(at: atValue, account: account.value, orgHash: orgHash,
                                    fiveHour: window(object.get("five_hour")),
                                    sevenDay: window(object.get("seven_day")))
        }
    }

    private static func window(_ slot: Slot) -> Window? {
        guard case .present(.object(let object)) = slot,
              case .present(.number(let u)) = object.get("u"), let value = u.doubleValue, value.isFinite
        else { return nil }
        var resetsAt: Double?
        if case .present(.number(let reset)) = object.get("resets_at"), let double = reset.doubleValue,
           double.isFinite {
            resetsAt = double
        }
        var observedAt: Double?
        if case .present(.number(let observed)) = object.get("observed_at"), let double = observed.doubleValue,
           double.isFinite {
            observedAt = double
        }
        return Window(u: value, resetsAt: resetsAt, observedAt: observedAt)
    }
}

/// UTC 달력의 하루. 1970-01-01 부터 센 날 수로 들고, 이름은 `YYYY-MM-DD` 다.
///
/// 시간대 데이터베이스를 거치지 않는 정수 산술이라 이력 파일 이름이 실행 환경의 시간대에 따라 갈리지 않는다.
struct UTCDay: Equatable, Sendable {
    let number: Int64

    init(number: Int64) { self.number = number }

    init(epoch: Int64) {
        number = epoch >= 0 ? epoch / 86_400 : -((-epoch + 86_399) / 86_400)
    }

    /// `YYYY-MM-DD.jsonl` 꼴 이름에서. 다른 꼴이거나 없는 날짜면 `nil` 이다.
    init?(fileName: String) {
        let scalars = Array(fileName.utf8)
        guard scalars.count == 16, fileName.hasSuffix(".jsonl"), scalars[4] == 0x2D, scalars[7] == 0x2D,
              let year = Int64(String(decoding: scalars[0..<4], as: UTF8.self)),
              let month = Int64(String(decoding: scalars[5..<7], as: UTF8.self)),
              let day = Int64(String(decoding: scalars[8..<10], as: UTF8.self)),
              scalars[0..<4].allSatisfy({ (0x30...0x39).contains($0) }),
              scalars[5..<7].allSatisfy({ (0x30...0x39).contains($0) }),
              scalars[8..<10].allSatisfy({ (0x30...0x39).contains($0) })
        else { return nil }
        let candidate = UTCDay(number: Self.days(year: year, month: month, day: day))
        guard candidate.fileName == fileName else { return nil }
        self = candidate
    }

    var epoch: Int64 { number * 86_400 }

    var fileName: String { name + ".jsonl" }

    var name: String {
        let (year, month, day) = Self.civil(number)
        return String(format: "%04lld-%02lld-%02lld", year, month, day)
    }

    /// 날 수에서 그레고리력 날짜로(Howard Hinnant 의 `civil_from_days`).
    static func civil(_ days: Int64) -> (Int64, Int64, Int64) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }

    /// 그레고리력 날짜에서 날 수로(`days_from_civil`).
    static func days(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}

/// 줄 파일에 한 번의 `write` 로 덧붙인다. 파일은 모드 600 으로 만든다.
enum JSONLineAppend {
    /// 실패하면 errno 를 돌려준다.
    static func append(_ bytes: Data, to file: URL) -> Int32? {
        let fd = Darwin.open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        if fd < 0 { return errno }
        defer { close(fd) }
        var failure: Int32?
        bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return }
            var offset = 0
            while offset < buffer.count {
                let n = write(fd, base + offset, buffer.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                offset += n
            }
        }
        return failure
    }
}
