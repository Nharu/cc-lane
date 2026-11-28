import Darwin
import Foundation

/// 실행기가 cc-lane 에서 받은 계정 하나의 임대 기록. 실행 임대 표의 `<id>.json` 파일 하나다.
///
/// 라우터 임대와 달리 cc-lane 이 쓰고 지운다. 보유 프로세스는 커널이 준 정수 시작 시각으로 적으므로
/// 생존 판정에 시간대 해석이 끼지 않는다.
struct RunnerLease: Equatable, Sendable {
    static let schema = "cc-lane-run-lease v1"
    static let fileSuffix = ".json"

    /// 소문자 16진 32자. 파일 이름 줄기와 같다.
    let id: String
    /// 임대가 겨냥한 인벤토리 계정 id.
    let account: String
    /// 인벤토리의 `config_dir` 그대로. 절대 경로다.
    let configDir: String
    /// 비어 있지 않다.
    let holders: [Holder]
    let acquiredAtEpoch: Int64
    let via: Via
    /// 사람이 붙인 이름. 제어 문자가 없다.
    let label: String?

    struct Holder: Equatable, Sendable {
        let pid: pid_t
        /// 커널이 준 프로세스 시작 시각(epoch 초, 내림).
        let startEpoch: Int64
    }

    /// 임대를 만든 통로.
    enum Via: String, Equatable, Sendable {
        /// `cc-lane run` 이 자식 실행 동안 쥔다.
        case run
        /// `cc-lane lease acquire` 로 받아 `release` 로 푼다.
        case acquire
    }

    // MARK: id

    private static let idLength = 32

    /// 128비트 난수를 소문자 16진 32자로 만든다.
    static func newID() -> String {
        var generator = SystemRandomNumberGenerator()
        var text = ""
        for _ in 0..<16 {
            let byte = UInt8.random(in: .min ... .max, using: &generator)
            text += String(format: "%02x", byte)
        }
        return text
    }

    /// `[0-9a-f]{32}` 만 받는다.
    static func isWellFormedID(_ value: String) -> Bool {
        value.utf8.count == idLength
            && value.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    // MARK: 직렬화

    private enum Key {
        static let schema = "schema"
        static let id = "id"
        static let account = "account"
        static let configDir = "config_dir"
        static let holders = "holders"
        static let pid = "pid"
        static let startEpoch = "start_epoch"
        static let acquiredAtEpoch = "acquired_at_epoch"
        static let via = "via"
        static let label = "label"
    }

    /// 한 줄 JSON 과 줄바꿈. 필드 순서는 고정이고 `label` 은 있을 때만 싣는다.
    static func encode(_ lease: RunnerLease) -> Data {
        var object = JSONObject()
        object.set(Key.schema, .mint(schema))
        object.set(Key.id, .mint(lease.id))
        object.set(Key.account, .mint(lease.account))
        object.set(Key.configDir, .mint(lease.configDir))
        object.set(Key.holders, .array(lease.holders.map { holder in
            var entry = JSONObject()
            entry.set(Key.pid, .mint(Int64(holder.pid)))
            entry.set(Key.startEpoch, .mint(holder.startEpoch))
            return .object(entry)
        }))
        object.set(Key.acquiredAtEpoch, .mint(lease.acquiredAtEpoch))
        object.set(Key.via, .mint(lease.via.rawValue))
        if let label = lease.label { object.set(Key.label, .mint(label)) }
        var data = CanonJSON.encodeToData(.object(object), .compact)
        data.append(0x0A)
        return data
    }

    // MARK: 검증

    enum RecordCheck: Equatable {
        case valid(RunnerLease)
        /// 케밥 표기의 사유 토큰.
        case invalid(String)
    }

    /// 판독과 쓰기가 같이 쓰는 검증. `stem` 은 파일 이름에서 `.json` 을 뗀 것이다. 모르는 키는 무시한다.
    static func validate(_ value: JSONValue, stem: String) -> RecordCheck {
        guard case .object(let object) = value else { return .invalid("not-object") }
        guard let schema = InventoryValidator.string(object, Key.schema),
              InventoryValidator.scalars(schema) == InventoryValidator.scalars(Self.schema)
        else { return .invalid("schema") }
        guard let id = InventoryValidator.string(object, Key.id), isWellFormedID(id) else { return .invalid("id") }
        guard InventoryValidator.scalars(id) == InventoryValidator.scalars(stem) else { return .invalid("id-mismatch") }
        guard let account = InventoryValidator.string(object, Key.account), !account.isEmpty else {
            return .invalid("account")
        }
        guard let configDir = InventoryValidator.string(object, Key.configDir), configDir.hasPrefix("/") else {
            return .invalid("config-dir")
        }
        guard case .present(.array(let items)) = object.get(Key.holders), !items.isEmpty else {
            return .invalid("holders")
        }
        var holders: [Holder] = []
        for item in items {
            guard case .object(let entry) = item,
                  let pid = integer(entry.get(Key.pid)).flatMap({ pid_t(exactly: $0) }),
                  let start = integer(entry.get(Key.startEpoch))
            else { return .invalid("holders") }
            holders.append(Holder(pid: pid, startEpoch: start))
        }
        guard let acquired = integer(object.get(Key.acquiredAtEpoch)) else { return .invalid("acquired-at") }
        guard let viaText = InventoryValidator.string(object, Key.via), let via = Via(rawValue: viaText) else {
            return .invalid("via")
        }
        let label: String?
        switch object.get(Key.label) {
        case .absent, .present(.null):
            label = nil
        case .present(.string(let text)):
            guard !text.value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
                return .invalid("label")
            }
            label = text.value
        case .present:
            return .invalid("label")
        }
        return .valid(RunnerLease(id: id, account: account, configDir: configDir, holders: holders,
                                  acquiredAtEpoch: acquired, via: via, label: label))
    }

    /// 정수 토큰만 받는다. 소수점·지수가 있거나 `Int64` 를 넘는 수는 정수가 아니다.
    private static func integer(_ slot: Slot) -> Int64? {
        guard case .present(.number(let number)) = slot else { return nil }
        return number.int64Value
    }
}

/// 실행 임대의 생존 판정.
///
/// 보유자는 그 pid 가 있고(`kill(pid, 0)` 이 성공하거나 권한 없음으로 실패) 시작 시각을 읽을 수 없거나
/// 기록과 정확히 같을 때 살아 있다. 라우터 임대의 판정과 달리 시간대 차이를 허용하지 않는다 —
/// 기록이 지역 시각 문자열이 아니라 커널이 준 정수라서다.
enum RunnerLiveness {
    static func isLive(_ holder: RunnerLease.Holder, probe: any ProcessProbing) -> Bool {
        guard probe.isAlive(holder.pid) else { return false }
        guard let actual = probe.startEpochSecond(of: holder.pid) else { return true }
        return actual == holder.startEpoch
    }

    /// 보유자 하나라도 살아 있으면 산다.
    static func isLive(_ lease: RunnerLease, probe: any ProcessProbing) -> Bool {
        lease.holders.contains { isLive($0, probe: probe) }
    }
}
