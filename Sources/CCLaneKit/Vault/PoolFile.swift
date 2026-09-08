import Foundation

/// `vault/pool.json` — 신원·자격증명 핸들·라이브 바인딩 인덱스.
///
/// **시크릿은 여기 없다.** 계정이 드는 것은 자기 시크릿을 담은 keychain 슬롯의 *이름*이며 값이
/// 아니다. 평문 토큰이 디스크에 남지 않는다는 성질을 파일 스키마 자체가 든다.
struct PoolFile: Equatable, Sendable {
    static let schemaVersion: Int64 = 1

    /// 풀에 등록된 계정 하나.
    struct Account: Equatable, Sendable {
        /// 파일명·슬롯명에 실리는 안정 식별자.
        let slug: String
        /// 사람이 읽는 표시 이름.
        let label: String
        /// 이 계정의 시크릿을 담은 슬롯의 서비스명.
        let credentialService: String

        init(slug: String, label: String, credentialService: String) {
            self.slug = slug
            self.label = label
            self.credentialService = credentialService
        }
    }

    /// 레인 하나가 어느 계정에 묶여 있는지와 그 레인의 generation.
    struct Binding: Equatable, Sendable {
        let lane: String
        let slug: String
        let generation: Int64

        init(lane: String, slug: String, generation: Int64) {
            self.lane = lane
            self.slug = slug
            self.generation = generation
        }
    }

    var accounts: [Account]
    var bindings: [Binding]

    init(accounts: [Account] = [], bindings: [Binding] = []) {
        self.accounts = accounts
        self.bindings = bindings
    }

    /// 부트스트랩이 만드는 빈 풀.
    static let empty = PoolFile()
}

extension PoolFile {
    var value: JSONValue {
        var root = JSONObject()
        root.set("schema", .mint(Self.schemaVersion))
        root.set("accounts", .array(accounts.map(\.value)))
        root.set("bindings", .array(bindings.map(\.value)))
        return .object(root)
    }

    func encoded() -> Data {
        CanonJSON.encodeToData(value, .pretty)
    }

    static func decode(_ data: Data) throws(PoolFileError) -> PoolFile {
        guard let tree = try? CanonJSON.parse(data) else { throw .parseFailed }
        guard case .object(let root) = tree else { throw .notAnObject }
        guard case .present(.number(let schema)) = root.get("schema"),
              schema.int64Value == schemaVersion
        else {
            throw .schemaMismatch
        }
        guard case .present(.array(let accountValues)) = root.get("accounts") else {
            throw .accountsNotAnArray
        }
        guard case .present(.array(let bindingValues)) = root.get("bindings") else {
            throw .bindingsNotAnArray
        }
        var accounts: [Account] = []
        for element in accountValues {
            guard let account = Account(element) else { throw .malformedAccount }
            accounts.append(account)
        }
        var bindings: [Binding] = []
        for element in bindingValues {
            guard let binding = Binding(element) else { throw .malformedBinding }
            bindings.append(binding)
        }
        return PoolFile(accounts: accounts, bindings: bindings)
    }
}

extension PoolFile.Account {
    var value: JSONValue {
        var obj = JSONObject()
        obj.set("slug", .mint(slug))
        obj.set("label", .mint(label))
        obj.set("credentialService", .mint(credentialService))
        return .object(obj)
    }

    init?(_ value: JSONValue) {
        guard case .object(let obj) = value,
              let slug = PoolFileCodec.string(obj, "slug"),
              let label = PoolFileCodec.string(obj, "label"),
              let service = PoolFileCodec.string(obj, "credentialService")
        else {
            return nil
        }
        self.init(slug: slug, label: label, credentialService: service)
    }
}

extension PoolFile.Binding {
    var value: JSONValue {
        var obj = JSONObject()
        obj.set("lane", .mint(lane))
        obj.set("slug", .mint(slug))
        obj.set("generation", .mint(generation))
        return .object(obj)
    }

    init?(_ value: JSONValue) {
        guard case .object(let obj) = value,
              let lane = PoolFileCodec.string(obj, "lane"),
              let slug = PoolFileCodec.string(obj, "slug"),
              let generation = PoolFileCodec.int(obj, "generation")
        else {
            return nil
        }
        self.init(lane: lane, slug: slug, generation: generation)
    }
}

/// 풀 파일의 리프 판독 헬퍼. 두 중첩 타입이 같은 판독을 쓰므로 한 자리에 둔다.
enum PoolFileCodec {
    static func string(_ obj: JSONObject, _ key: String) -> String? {
        guard case .present(.string(let s)) = obj.get(key) else { return nil }
        return s.value
    }

    static func int(_ obj: JSONObject, _ key: String) -> Int64? {
        guard case .present(.number(let n)) = obj.get(key) else { return nil }
        return n.int64Value
    }
}

enum PoolFileError: Error, Equatable, Sendable {
    case parseFailed
    case notAnObject
    case schemaMismatch
    case accountsNotAnArray
    case bindingsNotAnArray
    case malformedAccount
    case malformedBinding
}
