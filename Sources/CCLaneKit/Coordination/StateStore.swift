import Foundation

/// 상태 봉투 스키마 버전.
///
/// 값이 durable 영역에 실려 디스크에 남으므로 열거로 닫아 둔다. **`default:` 를 두지 않는다** —
/// 판본을 하나 더하면 아래 스위치가 컴파일 에러가 되어 그 판본의 처리를 반드시 정하게 된다.
package enum StateSchema: Int, Sendable, CaseIterable {
    /// 최초 판본.
    case v1 = 1
    /// 감사 행위자에 무인 케이스가, 변형 의도에 마이그레이션 케이스가 더해진 판본.
    ///
    /// 세 값 — 행위자 토큰 · 의도 토큰 · 봉투 자신 — 이 모두 durable 영역으로 흘러갈 수 있으므로
    /// 스키마 올림 하나가 셋 모두의 디코드 위험을 덮는다. 올리지 않으면 새 토큰을 담은 파일을
    /// 옛 판본 바이너리가 읽었을 때 스키마는 맞는데 값이 미지인 상태가 되고, 그 실패는
    /// `schemaMismatch`가 아니라 파스 실패로 나타나 원인을 잘못 지목한다.
    case v2 = 2

    /// 이 판본을 읽었을 때 무엇을 해야 하는가.
    package var upgradeNote: String {
        switch self {
        case .v1:
            return "무인 행위자와 마이그레이션 의도를 모르는 판본 — 현재 판본으로 다시 쓰기 전에는 읽지 않는다"
        case .v2:
            return "현재 판본"
        }
    }

    /// 새로 쓰는 파일이 다는 판본.
    package static let current: StateSchema = .v2
}

/// state.json 봉투. durable은 시작 시 되읽고 authoritative, derived는 export 전용이라 되읽기 API가 없다.
package struct StateEnvelope<Durable: Codable & Sendable, Derived: Codable & Sendable>: Codable, Sendable {
    package var schema: Int          // envelope 버전, 1부터
    package var durable: Durable     // 시작 시 되읽음·authoritative
    package var derived: Derived     // export 전용·절대 되읽지 않음

    package init(schema: Int, durable: Durable, derived: Derived) {
        self.schema = schema
        self.durable = durable
        self.derived = derived
    }
}

/// 스키마 무관 durable/derived 컨테이너. actor가 아닌 final class이며, **가변 저장 상태가 없어**
/// (경로와 스키마 번호는 불변) 정식 `Sendable`이다. cross-process sole-writer는 별개 속성이다.
package final class StateStore<Durable: Codable & Sendable, Derived: Codable & Sendable>: StateStoring, Sendable {
    private let path: URL
    private let schema: Int

    package init(path: URL, schema: Int = StateSchema.current.rawValue) {
        self.path = path
        self.schema = schema
    }

    /// 봉투에서 **`schema` 만** 먼저 읽는 1단 디코드.
    ///
    /// 전체 봉투를 먼저 디코드하면 옛 판본의 `durable` 형상이 다를 때 그 디코드가 **스키마 비교보다
    /// 먼저 실패**해 `decodeFailed`(JSON 파스 실패)가 나오고 `schemaMismatch`에는 도달하지 못한다.
    /// 그러면 "판본이 다르다"가 "파일이 깨졌다"로 보고되어 조치 축이 완전히 어긋난다.
    private struct SchemaProbe: Decodable { let schema: Int }

    private func decodedSchema(from data: Data) throws -> Int {
        do {
            return try JSONDecoder().decode(SchemaProbe.self, from: data).schema
        } catch {
            throw StoreError.decodeFailed(reason: String(describing: error))
        }
    }

    /// 시작 경로: durable만 반환. 영속된 derived는 디코드-후-폐기(되읽기 API 자체가 없어 stale health 부활 불가).
    /// schema 불일치 → throws StoreError.schemaMismatch(조용한 디코드로 stale durable 부활 금지). 부재 → nil.
    package func loadDurable() throws -> Durable? {
        guard let data = try StoreIO.readData(at: path) else { return nil }
        let found = try decodedSchema(from: data)
        if found != schema { throw StoreError.schemaMismatch(found: found, expected: schema) }
        let envelope: StateEnvelope<Durable, Derived>
        do {
            envelope = try JSONDecoder().decode(StateEnvelope<Durable, Derived>.self, from: data)
        } catch {
            throw StoreError.decodeFailed(reason: String(describing: error))
        }
        return envelope.durable
    }

    /// sole-writer(앱만): 전체 envelope를 writeAtomic(.full)로 원자 기록.
    package func write(durable: Durable, derived: Derived) throws {
        let envelope = StateEnvelope(schema: schema, durable: durable, derived: derived)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(envelope)
        try StoreIO.writeAtomic(data, to: path, permissions: .ownerReadWrite, durability: .full)
    }

    /// 데몬-다운 스냅샷(CLI가 daemon.lock NB 탐침 성공 후): durable+derived+mtime을 표시 전용으로 반환.
    /// 엔진에 되먹이지 않음. 프로토콜 표면 밖 — CLI가 concrete로 직접 읽는다.
    ///
    /// `loadDurable`과 같은 2단 디코드를 쓴다 — 같은 순서 문제를 갖고 있어 한쪽만 고치면
    /// 두 진입점이 같은 파일에 서로 다른 원인을 보고한다.
    package func readSnapshot() throws -> Snapshot? {
        guard let data = try StoreIO.readData(at: path) else { return nil }
        let found = try decodedSchema(from: data)
        if found != schema { throw StoreError.schemaMismatch(found: found, expected: schema) }
        let envelope: StateEnvelope<Durable, Derived>
        do {
            envelope = try JSONDecoder().decode(StateEnvelope<Durable, Derived>.self, from: data)
        } catch {
            throw StoreError.decodeFailed(reason: String(describing: error))
        }
        let mtime = (try? FileManager.default.attributesOfItem(atPath: path.path)[.modificationDate] as? Date) ?? nil
        return Snapshot(durable: envelope.durable, derived: envelope.derived, asOf: mtime ?? Date(timeIntervalSince1970: 0))
    }

    package struct Snapshot: Sendable {
        package let durable: Durable
        package let derived: Derived
        package let asOf: Date
        package init(durable: Durable, derived: Derived, asOf: Date) {
            self.durable = durable
            self.derived = derived
            self.asOf = asOf
        }
    }
}
