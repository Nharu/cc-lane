import Darwin
import Foundation

/// 래치 사건의 포렌식 세부. 어떤 논리도 읽지 않는다.
struct LatchDetail: Sendable, Equatable, Codable {
    /// 미러 토큰의 epoch(W1).
    var inFlightSince: Double?
    /// 멈춘 틱 번호(W3).
    var tickSeq: Int64?
    /// 래치를 부른 결과의 오류 코드(W2·report).
    var faultCode: String?
    /// 그 순간 pending 이던 대상.
    var pendingTarget: String?

    init(inFlightSince: Double? = nil, tickSeq: Int64? = nil, faultCode: String? = nil, pendingTarget: String? = nil) {
        self.inFlightSince = inFlightSince
        self.tickSeq = tickSeq
        self.faultCode = faultCode
        self.pendingTarget = pendingTarget
    }

    enum CodingKeys: String, CodingKey {
        case inFlightSince = "in_flight_since"
        case tickSeq = "tick_seq"
        case faultCode = "fault_code"
        case pendingTarget = "pending_target"
    }
}

/// 래치 파일 한 장. `pid`·`bootEpoch` 는 포렌식 용도이고 어떤 논리도 읽지 않는다.
struct LatchFileRecord: Sendable, Equatable, Codable {
    static let schemaName = "cc-lane-safe-idle v1"

    let schema: String
    let incident: UUID
    let kind: LatchKind
    let evidenceKey: String
    let latchedAt: Double
    let pid: Int32
    let bootEpoch: Int64?
    let lane: String
    let detail: LatchDetail

    init(incident: UUID, kind: LatchKind, evidenceKey: String, latchedAt: Double,
         pid: Int32, bootEpoch: Int64?, detail: LatchDetail) {
        self.schema = Self.schemaName
        self.incident = incident
        self.kind = kind
        self.evidenceKey = evidenceKey
        self.latchedAt = latchedAt
        self.pid = pid
        self.bootEpoch = bootEpoch
        self.lane = LaneID.cc.rawValue
        self.detail = detail
    }

    enum CodingKeys: String, CodingKey {
        case schema, incident, kind, pid, lane, detail
        case evidenceKey = "evidence_key"
        case latchedAt = "latched_at"
        case bootEpoch = "boot_epoch"
    }
}

/// 래치 파일을 읽지 못한 이유.
enum LatchStoreFault: Sendable, Equatable {
    /// 열지 못했다(ENOENT 아님). 디렉터리 읽기 불가도 여기다.
    case openFailed(errno: Int32)
    case readFailed
    /// 상한(64 KiB)을 넘었다.
    case oversize
    case notJSON
    case schemaMismatch
    /// 스키마는 맞으나 필드가 맞지 않는다.
    case malformed
}

enum LatchFileRead: Sendable, Equatable {
    case absent
    case valid(LatchFileRecord)
    case unreadable(LatchStoreFault)
}

/// `unlink(ifIncident:)` 의 결과.
enum LatchUnlink: Sendable, Equatable {
    case removed
    /// 파일이 이미 없다.
    case absent
    /// 다른 유효한 사건이 있다. 지우지 않았다.
    case otherIncident(UUID)
    case unreadable(LatchStoreFault)
    case failed(errno: Int32)
}

/// 래치 파일 저장소. **래치의 io 큐에서만** 부른다(load 는 예외로 조립 안에서 동기로 부른다).
struct SafeIdleLatchStore: Sendable {
    static let readLimit = 64 * 1024

    let paths: SchedulerPaths
    /// 원자적 쓰기. 시험이 실패를 주입하는 자리다.
    private let writeData: @Sendable (Data, URL) throws -> Void

    init(paths: SchedulerPaths,
         writeData: @escaping @Sendable (Data, URL) throws -> Void = { data, url in
             try StoreIO.writeAtomic(data, to: url, permissions: .ownerReadWrite, durability: .full)
         }) {
        self.paths = paths
        self.writeData = writeData
    }

    /// 64 KiB 상한 읽기. ENOENT 만 `.absent` 이고 그 밖의 실패는 모두 `.unreadable` 이다.
    func read() -> LatchFileRead {
        let fd = paths.latchFile.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC)
        }
        if fd < 0 {
            let code = errno
            return code == ENOENT ? .absent : .unreadable(.openFailed(errno: code))
        }
        defer { close(fd) }
        let bounded = BoundedFileRead.read(limit: Self.readLimit) { maxCount in
            var buffer = [UInt8](repeating: 0, count: maxCount)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, maxCount) }
                if count > 0 { return .bytes(Data(buffer[0..<count])) }
                if count == 0 { return .endOfFile }
                if errno == EINTR { continue }
                return .failed
            }
        }
        switch bounded {
        case .unavailable: return .unreadable(.readFailed)
        case .oversize: return .unreadable(.oversize)
        case .contents(let data): return Self.decode(data)
        }
    }

    static func decode(_ data: Data) -> LatchFileRead {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .unreadable(.notJSON)
        }
        guard let schema = root["schema"] as? String, schema == LatchFileRecord.schemaName else {
            return .unreadable(.schemaMismatch)
        }
        guard let record = try? JSONDecoder().decode(LatchFileRecord.self, from: data),
              record.lane == LaneID.cc.rawValue else {
            return .unreadable(.malformed)
        }
        return .valid(record)
    }

    static func encode(_ record: LatchFileRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(record)
    }

    /// `.full` 원자적 쓰기. 디렉터리가 없으면 0700 으로 만든다.
    func write(_ record: LatchFileRecord) throws {
        try paths.ensureDirectory()
        try writeData(try Self.encode(record), paths.latchFile)
    }

    /// 읽어서 같은 사건일 때만 지운다.
    func unlink(ifIncident id: UUID) -> LatchUnlink {
        switch read() {
        case .absent:
            return .absent
        case .unreadable(let fault):
            return .unreadable(fault)
        case .valid(let record):
            guard record.incident == id else { return .otherIncident(record.incident) }
            let rc = paths.latchFile.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return Darwin.unlink(path)
            }
            if rc != 0 {
                let code = errno
                return code == ENOENT ? .absent : .failed(errno: code)
            }
            return .removed
        }
    }
}
