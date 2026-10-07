import Foundation

// 판정 carry 의 디스크 원장. 상주 수명만 쓰고 수동 발행은 읽기만 한다.
//
// 계정 id 마다 carry 기록·그 id 의 축자 `config_dir`·판정 시각을 담고, 전역으로 원격 배치 표지를 담는다.
// 슬롯 이름·판정 근거·비밀 값은 담지 않는다. 시각은 모두 정수 밀리초다.
//
// 읽기 실패는 닫힌 토큰 하나로만 보고하고 없는 원장으로 다룬다 — 오류 값을 문자열로 그리지 않는다.
// 쓰기는 주입받은 쓰기 클로저 하나로 한다. 프로덕션 값은 내구 원자 쓰기다.

/// 원장 항목 하나.
struct LoginFeedEntry: Sendable, Equatable {
    let record: LoginCarryRecord
    /// 축자 `config_dir`. 기록 안의 `configDir` 과 같은 값을 두 번 적은 것이다.
    let configDir: String
    /// 판정 시각(ms). 적재 때 깎지 않는다.
    let observedAt: Int64
}

struct LoginFeedLedgerContents: Sendable, Equatable {
    var entries: [String: LoginFeedEntry] = [:]
    var remoteBatch = LoginFeedRemoteBatch()
}

/// 적재 결과. `tokens` 는 로그에 남길 닫힌 토큰들이다.
struct LoginFeedLedgerLoad: Sendable, Equatable {
    let contents: LoginFeedLedgerContents
    let tokens: [String]
}

enum LoginFeedLedger {
    static let schema = 1
    static let fileName = "login-carry.json"

    static let entryDroppedToken = "ledger=entry_dropped reason=config_dir_mismatch"

    enum Unreadable: String, Sendable {
        case io, json, schema, version

        var token: String { "ledger=unreadable reason=" + rawValue }
    }

    static func file(in directory: URL) -> URL {
        directory.appendingPathComponent(fileName, isDirectory: false)
    }

    /// 프로덕션 쓰기 클로저.
    static let durableWrite: @Sendable (Data, URL) throws -> Void = { data, url in
        try StoreIO.writeAtomic(data, to: url, permissions: .ownerReadWrite, durability: .full)
    }

    // MARK: - 부호화

    private struct SchemaProbe: Decodable {
        let schema: Int
    }

    private struct Envelope: Codable {
        let schema: Int
        let entries: [String: StoredEntry]
        let remoteBatch: StoredBatch

        enum CodingKeys: String, CodingKey {
            case schema, entries
            case remoteBatch = "remote_batch"
        }
    }

    private struct StoredEntry: Codable {
        let carry: LoginCarryRecord
        let configDir: String
        let observedAt: Int64

        enum CodingKeys: String, CodingKey {
            case carry
            case configDir = "config_dir"
            case observedAt = "observed_at"
        }
    }

    private struct StoredBatch: Codable {
        let startedAt: Int64?
        let finishedAt: Int64?

        enum CodingKeys: String, CodingKey {
            case startedAt = "started_at"
            case finishedAt = "finished_at"
        }
    }

    static func encode(_ contents: LoginFeedLedgerContents) throws -> Data {
        let envelope = Envelope(
            schema: schema,
            entries: contents.entries.mapValues {
                StoredEntry(carry: $0.record, configDir: $0.configDir, observedAt: $0.observedAt)
            },
            remoteBatch: StoredBatch(startedAt: contents.remoteBatch.startedAt,
                                     finishedAt: contents.remoteBatch.finishedAt))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }

    // MARK: - 적재

    /// 파일을 읽어 적재한다. 없으면 빈 원장이다.
    static func load(from url: URL, loadedAt: Date) -> LoginFeedLedgerLoad {
        let data: Data?
        do {
            data = try StoreIO.readData(at: url)
        } catch {
            return unreadable(.io)
        }
        guard let data else { return LoginFeedLedgerLoad(contents: LoginFeedLedgerContents(), tokens: []) }
        return decode(data, loadedAt: loadedAt)
    }

    /// 스키마를 먼저 읽고 본문을 읽는 2단 해석. 판본이 다른 원장이 「깨진 JSON」으로 보고되지 않게 한다.
    /// 미래의 원격 배치 표지는 적재 시각으로 깎는다. 두 `config_dir` 이 바이트로 다른 항목은 그 항목만 버린다.
    static func decode(_ data: Data, loadedAt: Date) -> LoginFeedLedgerLoad {
        let decoder = JSONDecoder()
        let found: Int
        do {
            found = try decoder.decode(SchemaProbe.self, from: data).schema
        } catch DecodingError.dataCorrupted(let context) where context.codingPath.isEmpty {
            return unreadable(.json)
        } catch {
            return unreadable(.schema)
        }
        guard found == schema else { return unreadable(.version) }
        guard let envelope = try? decoder.decode(Envelope.self, from: data) else { return unreadable(.schema) }

        var tokens: [String] = []
        var contents = LoginFeedLedgerContents()
        for (id, stored) in envelope.entries {
            guard sameBytes(stored.configDir, stored.carry.configDir) else {
                tokens.append(entryDroppedToken)
                continue
            }
            contents.entries[id] = LoginFeedEntry(record: stored.carry, configDir: stored.configDir,
                                                  observedAt: stored.observedAt)
        }
        let limit = loginMilliseconds(loadedAt)
        contents.remoteBatch = LoginFeedRemoteBatch(startedAt: envelope.remoteBatch.startedAt.map { min($0, limit) },
                                                    finishedAt: envelope.remoteBatch.finishedAt.map { min($0, limit) })
        return LoginFeedLedgerLoad(contents: contents, tokens: tokens)
    }

    private static func unreadable(_ reason: Unreadable) -> LoginFeedLedgerLoad {
        LoginFeedLedgerLoad(contents: LoginFeedLedgerContents(), tokens: [reason.token])
    }

    // MARK: - 가지치기

    /// 인벤토리에 없는 id 의 항목은 보류나 읽기 억제가 지금보다 뒤에 끝나는 동안만 남긴다 — 다시 들어온
    /// 계정의 간격을 지키되 원장이 끝없이 자라지 않게.
    static func pruned(_ contents: LoginFeedLedgerContents, keeping ids: Set<String>,
                       now: Date) -> LoginFeedLedgerContents {
        let nowMs = loginMilliseconds(now)
        var kept = contents
        kept.entries = contents.entries.filter { id, entry in
            if ids.contains(id) { return true }
            let held = entry.record.remoteHeldUntil.map { $0 > nowMs } ?? false
            let suspended = entry.record.readSuspensionUntil.map { $0 > nowMs } ?? false
            return held || suspended
        }
        return kept
    }

    /// 축자 비교. Swift 문자열의 같음은 정규화 동치를 같게 보므로 바이트로 잰다.
    static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }
}
