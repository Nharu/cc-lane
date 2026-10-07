import Foundation

/// 봉투 파일 판독의 결과.
enum EnvelopeRead: Sendable, Equatable {
    case absent
    case valid(TimingEnvelope)
    /// 읽지 못했거나, JSON 이 아니거나, 스키마가 맞지 않거나, 필드가 맞지 않다.
    case corrupt(String)
}

/// 시작할 때 읽은 봉투.
struct EnvelopeLoad: Sendable, Equatable {
    let envelope: TimingEnvelope
    /// 파일이 손상돼 손상 규칙으로 대신했다.
    let corrupted: Bool
    /// 디스크와 메모리가 다르다. 시작 경로가 다시 써야 한다.
    let needsWrite: Bool
}

/// 타이밍 봉투 파일 `<vaultRoot>/scheduler/envelope.json`. **스케줄러 큐만** 부른다.
///
/// 쓰기는 `.full` 이다. 변형이 도는 중에 전원이 나가면 키체인과 레인 상태가 가장 불확실하고,
/// 플래터에 닿은 선기록이 없으면 재부팅 뒤 첫 틱이 그 상태 위에서 같은 대상을 곧바로 다시 시도한다.
/// `.full` 의 throw 는 rename 뒤에 날 수 있으므로, 쓰기가 던졌다는 것은 「쓰이지 않았다」가 아니라
/// 「쓰였을 수 있다」이다.
struct SchedulerEnvelopeStore: Sendable {
    static let schemaName = "cc-lane-scheduler-envelope v1"
    /// 판독 상한. 알림 원장이 7일 넘은 열쇠를 지우므로 실제 크기는 수 KiB 다.
    static let readLimit = 1024 * 1024

    let paths: SchedulerPaths
    /// 원자적 쓰기. 시험이 실패와 시계 이동을 주입하는 자리다.
    private let writeData: @Sendable (Data, URL) throws -> Void

    init(paths: SchedulerPaths,
         writeData: @escaping @Sendable (Data, URL) throws -> Void = { data, url in
             try StoreIO.writeAtomic(data, to: url, permissions: .ownerReadWrite, durability: .full)
         }) {
        self.paths = paths
        self.writeData = writeData
    }

    func read() -> EnvelopeRead {
        let data: Data
        do {
            guard let read = try StoreIO.readData(at: paths.envelopeFile) else { return .absent }
            data = read
        } catch {
            return .corrupt("read_failed: \(error)")
        }
        guard data.count <= Self.readLimit else { return .corrupt("oversize") }
        return Self.decode(data)
    }

    static func decode(_ data: Data) -> EnvelopeRead {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .corrupt("not_json")
        }
        guard let schema = root["schema"] as? String, schema == schemaName else { return .corrupt("schema_mismatch") }
        guard let file = try? JSONDecoder().decode(EnvelopeFile.self, from: data) else { return .corrupt("malformed") }
        return .valid(file.envelope)
    }

    static func encode(_ envelope: TimingEnvelope) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(EnvelopeFile(envelope: envelope))
    }

    /// `.full` 원자적 쓰기. 디렉터리가 없으면 0700 으로 만든다.
    func write(_ envelope: TimingEnvelope) throws {
        try paths.ensureDirectory()
        try writeData(try Self.encode(envelope), paths.envelopeFile)
    }

    /// 시작할 때 읽는다. 없으면 빈 봉투, 손상됐으면 손상 규칙, 유효하면 지금보다 늦은 epoch 를 지금으로.
    func load(now: Int64, inventoryIDs: [String]) -> EnvelopeLoad {
        switch read() {
        case .absent:
            return EnvelopeLoad(envelope: .empty, corrupted: false, needsWrite: false)
        case .corrupt:
            return EnvelopeLoad(envelope: .afterCorruption(now: now, inventoryIDs: inventoryIDs),
                                corrupted: true, needsWrite: true)
        case .valid(let envelope):
            let normalized = envelope.normalized(now: now)
            return EnvelopeLoad(envelope: normalized, corrupted: false, needsWrite: normalized != envelope)
        }
    }
}

/// 파일 한 장. 스키마 필드와 봉투 필드가 한 객체에 나란히 있다.
private struct EnvelopeFile: Codable {
    let envelope: TimingEnvelope

    init(envelope: TimingEnvelope) {
        self.envelope = envelope
    }

    private enum SchemaKey: String, CodingKey {
        case schema
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: SchemaKey.self)
        let schema = try container.decode(String.self, forKey: .schema)
        guard schema == SchedulerEnvelopeStore.schemaName else {
            throw DecodingError.dataCorruptedError(forKey: .schema, in: container, debugDescription: "schema")
        }
        envelope = try TimingEnvelope(from: decoder)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: SchemaKey.self)
        try container.encode(SchedulerEnvelopeStore.schemaName, forKey: .schema)
        try envelope.encode(to: encoder)
    }
}
