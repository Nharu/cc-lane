import Foundation

/// 임대 파일의 키 이름. 전부 이 한 곳에 모은다.
///
/// 계약이 문자 그대로 정한 이름은 `config_dir` 하나뿐이다. 소유 pid 와 프로세스 지문은 기록자가
/// 싣는다고만 정해졌고 이름은 아직 고정되지 않았으므로, 여기 적힌 두 이름은 이쪽의 가정이다 —
/// 그래서 두 필드는 **없으면 살아 있는 쪽으로** 읽힌다. 이름이 다르게 정해지면 이 둘만 고치면
/// 되고, 그 전까지 틀린 이름이 만드는 결과는 거절 쪽이다.
enum LeaseFileKeys {
    static let configDir = "config_dir"
    static let ownerPid = "owner_pid"
    static let ownerFingerprint = "owner_fingerprint"
}

/// 임대 하나. 계보당 파일 하나라 계보 id 는 파일 이름에서 온다.
struct LeaseRecord: Equatable, Sendable {
    let lineage: String
    /// **축자 문자열이다.** 정규화하지 않는다 — 끝 슬래시 하나가 다른 자격 증명 슬롯을 뜻하는
    /// 값이라, 여기서 다듬으면 기록자가 뜻한 디렉터리와 다른 것을 들고 다니게 된다. 대상과의
    /// 대조는 ``LeaseDirectoryMatch`` 가 따로 한다.
    let configDir: String
    let ownerPid: pid_t?
    let ownerFingerprint: String?
}

/// 임대 표를 판정할 수 없는 이유.
enum LeaseTableFault: Equatable, Sendable {
    case notADirectory(path: String)
    case directoryUnreadable(path: String, errno: Int32)
    case entryUnreadable(path: String)
    case unparsableEntry(path: String, reason: String)
}

/// 임대 표 판독 결과.
enum LeaseTableRead: Equatable, Sendable {
    case table([LeaseRecord])
    /// 표 전체를 믿을 수 없다. **닫힌 실패다** — 해석하지 못한 파일 하나가 바로 지금 이 디렉터리를
    /// 쥔 임대일 수 있으므로, 나머지 파일만으로 허용을 판정하면 그 임대를 못 본 채 재바인딩한다.
    case undecidable(LeaseTableFault)
}

/// 기기 전역 임대 표를 **읽기 전용으로** 읽는다.
///
/// 디렉터리가 없으면 빈 표다 — 무인 실행이 한 번도 돈 적 없는 기기의 정상 상태다. 점 파일(원자적
/// 쓰기의 임시 파일)과 하위 디렉터리(기록자가 `mkdir` 로 잡는 락)는 임대가 아니므로 건너뛴다.
struct LeaseTableReader: Sendable {
    let leasesDirectory: URL

    init(leasesDirectory: URL) {
        self.leasesDirectory = leasesDirectory
    }

    func read() -> LeaseTableRead {
        let path = leasesDirectory.path
        switch FileNode.at(leasesDirectory) {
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
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: path).sorted()
        } catch {
            let code = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? Int(EIO)
            return .undecidable(.directoryUnreadable(path: path, errno: Int32(code)))
        }
        var records: [LeaseRecord] = []
        for name in names where !name.hasPrefix(".") {
            let entry = leasesDirectory.appendingPathComponent(name)
            switch FileNode.at(entry) {
            case .directory:
                continue
            case .absent:
                // 나열과 조회 사이에 기록자가 치웠다 — 회수된 임대다.
                continue
            case .regularFile, .symlink:
                break
            case .other, .unreadable:
                return .undecidable(.entryUnreadable(path: entry.path))
            }
            guard let data = try? Data(contentsOf: entry) else {
                return .undecidable(.entryUnreadable(path: entry.path))
            }
            switch Self.parse(data, lineage: Self.lineage(fromFileName: name)) {
            case .success(let record):
                records.append(record)
            case .failure(let reason):
                return .undecidable(.unparsableEntry(path: entry.path, reason: reason.message))
            }
        }
        return .table(records)
    }

    static func lineage(fromFileName name: String) -> String {
        name.hasSuffix(".json") ? String(name.dropLast(5)) : name
    }

    struct ParseFailure: Error {
        let message: String
    }

    static func parse(_ data: Data, lineage: String) -> Result<LeaseRecord, ParseFailure> {
        guard let tree = try? CanonJSON.parse(data) else { return .failure(ParseFailure(message: "JSON 이 아니다")) }
        guard case .object(let object) = tree else { return .failure(ParseFailure(message: "최상위가 객체가 아니다")) }
        guard case .present(.string(let configDir)) = object.get(LeaseFileKeys.configDir) else {
            return .failure(ParseFailure(message: "\(LeaseFileKeys.configDir) 가 없거나 문자열이 아니다"))
        }
        // 상대 경로는 어느 디렉터리를 뜻하는지 기록자의 작업 디렉터리 없이는 정할 수 없다.
        guard configDir.value.hasPrefix("/") else {
            return .failure(ParseFailure(message: "\(LeaseFileKeys.configDir) 가 절대 경로가 아니다"))
        }
        var pid: pid_t?
        switch object.get(LeaseFileKeys.ownerPid) {
        case .absent, .present(.null):
            pid = nil
        case .present(.number(let number)):
            guard let value = number.int64Value, value > 0, value <= Int64(Int32.max) else {
                return .failure(ParseFailure(message: "\(LeaseFileKeys.ownerPid) 가 양의 pid 가 아니다"))
            }
            pid = pid_t(value)
        case .present:
            return .failure(ParseFailure(message: "\(LeaseFileKeys.ownerPid) 가 숫자가 아니다"))
        }
        var fingerprint: String?
        switch object.get(LeaseFileKeys.ownerFingerprint) {
        case .absent, .present(.null):
            fingerprint = nil
        case .present(.string(let value)):
            fingerprint = value.value
        case .present:
            return .failure(ParseFailure(message: "\(LeaseFileKeys.ownerFingerprint) 가 문자열이 아니다"))
        }
        return .success(LeaseRecord(lineage: lineage, configDir: configDir.value,
                                    ownerPid: pid, ownerFingerprint: fingerprint))
    }
}

/// 임대의 `config_dir` 가 대상 디렉터리와 같은 디렉터리인지.
///
/// **거절 쪽으로 기운다.** 축자 일치, 끝 슬래시 차이, 표준화 경로 일치, 링크 해소 경로 일치 중
/// 하나라도 맞으면 같다고 본다. 축자 규칙은 기록자가 문자열을 다듬지 말라는 규칙이지 두 문자열이
/// 다르면 다른 디렉터리라는 보장이 아니다 — 여기서 틀리는 방향이 「살아 있는 임대를 쥔 디렉터리를
/// 재바인딩」이면 되돌릴 수 없고, 반대 방향은 거절 한 번이다.
enum LeaseDirectoryMatch {
    static func isSameDirectory(_ configDir: String, _ target: URL) -> Bool {
        let targetPath = target.path
        if configDir == targetPath || configDir == targetPath + "/" { return true }
        let lease = URL(fileURLWithPath: configDir)
        if lease.standardizedFileURL.path == target.standardizedFileURL.path { return true }
        return lease.resolvingSymlinksInPath().path == target.resolvingSymlinksInPath().path
    }
}
