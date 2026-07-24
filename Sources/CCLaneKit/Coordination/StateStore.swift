import Foundation

/// state.json 봉투. durable은 시작 시 되읽고 authoritative, derived는 export 전용이라 되읽기 API가 없다.
public struct StateEnvelope<Durable: Codable & Sendable, Derived: Codable & Sendable>: Codable, Sendable {
    public var schema: Int          // envelope 버전, 1부터
    public var durable: Durable     // 시작 시 되읽음·authoritative
    public var derived: Derived     // export 전용·절대 되읽지 않음

    public init(schema: Int, durable: Durable, derived: Derived) {
        self.schema = schema
        self.durable = durable
        self.derived = derived
    }
}

/// 스키마 무관 durable/derived 컨테이너. actor가 아닌 final class — 앱이 유일 in-process 접근자이고
/// post-mutation 단일 경로(호출자 직렬화)라 내부 락이 불요하다(@unchecked Sendable는 이 단일-인-프로세스-호출자
/// 불변식에 근거). cross-process sole-writer는 별개 속성.
public final class StateStore<Durable: Codable & Sendable, Derived: Codable & Sendable>: StateStoring, @unchecked Sendable {
    public enum LoadError: Error, Sendable, Equatable {
        case schemaMismatch(found: Int, expected: Int)
    }

    private let path: URL
    private let schema: Int

    public init(path: URL, schema: Int) {
        self.path = path
        self.schema = schema
    }

    /// 시작 경로: durable만 반환. 영속된 derived는 디코드-후-폐기(되읽기 API 자체가 없어 stale health 부활 불가).
    /// schema 불일치 → throws LoadError.schemaMismatch(조용한 디코드로 stale durable 부활 금지). 부재 → nil.
    public func loadDurable() throws -> Durable? {
        guard let data = try StoreIO.readData(at: path) else { return nil }
        let envelope: StateEnvelope<Durable, Derived>
        do {
            envelope = try JSONDecoder().decode(StateEnvelope<Durable, Derived>.self, from: data)
        } catch {
            throw StoreError.decodeFailed(reason: String(describing: error))
        }
        if envelope.schema != schema {
            throw LoadError.schemaMismatch(found: envelope.schema, expected: schema)
        }
        return envelope.durable
    }

    /// sole-writer(앱만): 전체 envelope를 writeAtomic(.full)로 원자 기록.
    public func write(durable: Durable, derived: Derived) throws {
        let envelope = StateEnvelope(schema: schema, durable: durable, derived: derived)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(envelope)
        try StoreIO.writeAtomic(data, to: path, permissions: .ownerReadWrite, durability: .full)
    }

    /// 데몬-다운 스냅샷(CLI가 daemon.lock NB 탐침 성공 후): durable+derived+mtime을 표시 전용으로 반환.
    /// 엔진에 되먹이지 않음. 프로토콜 표면 밖 — CLI가 concrete로 직접 읽는다.
    public func readSnapshot() throws -> Snapshot? {
        guard let data = try StoreIO.readData(at: path) else { return nil }
        let envelope: StateEnvelope<Durable, Derived>
        do {
            envelope = try JSONDecoder().decode(StateEnvelope<Durable, Derived>.self, from: data)
        } catch {
            throw StoreError.decodeFailed(reason: String(describing: error))
        }
        let mtime = (try? FileManager.default.attributesOfItem(atPath: path.path)[.modificationDate] as? Date) ?? nil
        return Snapshot(durable: envelope.durable, derived: envelope.derived, asOf: mtime ?? Date(timeIntervalSince1970: 0))
    }

    public struct Snapshot: Sendable {
        public let durable: Durable
        public let derived: Derived
        public let asOf: Date
        public init(durable: Durable, derived: Derived, asOf: Date) {
            self.durable = durable
            self.derived = derived
            self.asOf = asOf
        }
    }
}
