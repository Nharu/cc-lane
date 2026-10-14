import Foundation

/// 리셋권 한 장이 채우는 사용량 창.
package enum ResetPassWindow: String, CaseIterable, Sendable {
    case fiveHour = "five_hour"
    case sevenDay = "seven_day"
}

/// 리셋권의 창 종류.
///
/// 리셋 한 장은 5시간 창이나 주간 창 가운데 하나만 채운다. 사람이 누르는 순간 종류를 모를 수 있으므로
/// `unknown` 을 두고, 그 리셋권은 어느 창도 덮지 않는다 — 틀린 추측이 엉뚱한 창에 예비 공급을 세는 것보다
/// 아무것도 세지 않는 편이 안전한 쪽의 오류다. `both` 는 계약에만 정의하고 입력으로는 받지 않는다.
/// 모르는 문자열은 그대로 품고 다시 쓴다 — 새 바이너리가 쓴 값을 옛 바이너리가 지우지 않게.
package enum ResetPassKind: Equatable, Hashable, Sendable {
    case fiveHour
    case sevenDay
    case unknown
    case both
    /// 이 판본이 모르는 종류 문자열. 어느 창도 덮지 않는다.
    case other(String)

    /// 기록 파일의 문자열에서. `^[a-z_]{1,32}$` 가 아니면 `nil` 이다.
    package init?(raw: String) {
        guard Self.isWellFormed(raw) else { return nil }
        switch raw {
        case "five_hour": self = .fiveHour
        case "seven_day": self = .sevenDay
        case "unknown": self = .unknown
        case "both": self = .both
        default: self = .other(raw)
        }
    }

    /// 사람이 입력할 수 있는 종류에서. `five_hour`·`seven_day`·`unknown` 만 받는다.
    package init?(input: String) {
        switch input {
        case "five_hour": self = .fiveHour
        case "seven_day": self = .sevenDay
        case "unknown": self = .unknown
        default: return nil
        }
    }

    package var rawValue: String {
        switch self {
        case .fiveHour: return "five_hour"
        case .sevenDay: return "seven_day"
        case .unknown: return "unknown"
        case .both: return "both"
        case .other(let raw): return raw
        }
    }

    /// 이 종류가 채우는 창. `unknown` 과 모르는 문자열은 빈 집합이다.
    package var coveredWindows: Set<ResetPassWindow> {
        switch self {
        case .fiveHour: return [.fiveHour]
        case .sevenDay: return [.sevenDay]
        case .both: return [.fiveHour, .sevenDay]
        case .unknown, .other: return []
        }
    }

    package func covers(_ window: ResetPassWindow) -> Bool { coveredWindows.contains(window) }

    static func isWellFormed(_ raw: String) -> Bool {
        let scalars = raw.unicodeScalars
        guard (1...32).contains(scalars.count) else { return false }
        return scalars.allSatisfy { ("a"..."z").contains($0) || $0 == "_" }
    }
}

/// 기록 파일의 리셋권 한 장을 타입으로 읽은 것.
///
/// 보유·사용·만료는 저장하지 않고 필드에서 유도한다. 시각은 전부 유닉스 epoch 정수 초다.
package struct ResetPass: Equatable, Sendable {
    package let id: String
    /// 인벤토리 계정 id.
    package let account: String
    package let kind: ResetPassKind
    package let expiresAtEpoch: Int64
    package let addedAtEpoch: Int64
    package let usedAtEpoch: Int64?
    package let note: String?

    package init(id: String, account: String, kind: ResetPassKind, expiresAtEpoch: Int64, addedAtEpoch: Int64,
                 usedAtEpoch: Int64?, note: String?) {
        self.id = id
        self.account = account
        self.kind = kind
        self.expiresAtEpoch = expiresAtEpoch
        self.addedAtEpoch = addedAtEpoch
        self.usedAtEpoch = usedAtEpoch
        self.note = note
    }

    /// 검사를 통과한 객체에서만 만든다.
    init?(_ object: JSONObject) {
        guard let id = ResetPassValidator.string(object, ResetPassField.id),
              let account = ResetPassValidator.string(object, ResetPassField.account),
              let kind = ResetPassValidator.string(object, ResetPassField.kind).flatMap(ResetPassKind.init(raw:)),
              let expires = ResetPassValidator.integer(object, ResetPassField.expiresAt),
              let added = ResetPassValidator.integer(object, ResetPassField.addedAt),
              let used = ResetPassValidator.nullableInteger(object, ResetPassField.usedAt),
              let note = ResetPassValidator.nullableString(object, ResetPassField.note)
        else { return nil }
        self.init(id: id, account: account, kind: kind, expiresAtEpoch: expires, addedAtEpoch: added,
                  usedAtEpoch: used, note: note)
    }

    /// 아직 쓰지 않았고 만료가 지금보다 뒤면 보유다.
    package func isHeld(now: Int64) -> Bool { usedAtEpoch == nil && expiresAtEpoch > now }

    /// 사용 또는 만료로 끝난 시각. 보유 중이면 `nil`.
    package func endedAtEpoch(now: Int64) -> Int64? {
        if let usedAtEpoch { return usedAtEpoch }
        return expiresAtEpoch <= now ? expiresAtEpoch : nil
    }

    /// 새 항목의 JSON 객체. 키는 계약 순서로 싣는다.
    var object: JSONObject {
        var object = JSONObject()
        object.set(ResetPassField.id, .mint(id))
        object.set(ResetPassField.account, .mint(account))
        object.set(ResetPassField.kind, .mint(kind.rawValue))
        object.set(ResetPassField.expiresAt, .mint(expiresAtEpoch))
        object.set(ResetPassField.addedAt, .mint(addedAtEpoch))
        object.set(ResetPassField.usedAt, usedAtEpoch.map { .mint($0) } ?? .null)
        object.set(ResetPassField.note, note.map { .mint($0) } ?? .null)
        return object
    }

    /// 만료가 이른 순, 같으면 id 순.
    package static func byExpiry(_ lhs: ResetPass, _ rhs: ResetPass) -> Bool {
        (lhs.expiresAtEpoch, lhs.id) < (rhs.expiresAtEpoch, rhs.id)
    }
}

/// 리셋권 객체의 키 이름. 새 항목은 이 선언 순서로 키를 싣는다.
enum ResetPassField {
    static let id = "id"
    static let account = "account"
    static let kind = "kind"
    static let expiresAt = "expires_at_epoch"
    static let addedAt = "added_at_epoch"
    static let usedAt = "used_at_epoch"
    static let note = "note"
}

/// 기록 파일(`reset-passes.json`)의 문서 하나. 스키마 `cc-lane-reset-passes v1`.
package struct ResetPassRecord: Equatable, Sendable {
    package let passes: [ResetPass]

    package init(passes: [ResetPass]) {
        self.passes = passes
    }

    /// 그 계정의 보유 리셋권을 만료가 이른 순으로.
    package func held(account: String, now: Int64) -> [ResetPass] {
        passes.filter { $0.account == account && $0.isHeld(now: now) }.sorted(by: ResetPass.byExpiry)
    }

    package static let schema = "cc-lane-reset-passes v1"
    package static let fileName = "reset-passes.json"
}

/// 기록 문서의 검사 위반 하나.
package struct ResetPassViolation: Equatable, Sendable {
    package let reason: String
    /// 위반한 리셋권의 id. 봉투 위반이거나 id 를 읽지 못했으면 `nil`.
    package let pass: String?
}

/// 기록 문서의 검사.
///
/// 위반이 하나라도 있으면 저장소는 쓰지 않고, 판독기는 문서 전체를 판독 실패로 본다 — 깨진 항목 하나를
/// 조용히 건너뛰면 사람이 넣은 리셋권이 사라진 것과 구별되지 않는다.
enum ResetPassValidator {
    static let idPrefix = "rp-"
    static let noteLimit = 200

    static func violations(of root: JSONValue) -> [ResetPassViolation] {
        guard case .object(let envelope) = root else { return [ResetPassViolation(reason: "not-an-object", pass: nil)] }
        var found: [ResetPassViolation] = []
        if string(envelope, "schema") != ResetPassRecord.schema {
            found.append(ResetPassViolation(reason: "schema", pass: nil))
        }
        guard case .present(.array(let items)) = envelope.get("passes") else {
            return found + [ResetPassViolation(reason: "passes-not-an-array", pass: nil)]
        }
        var seen: Set<String> = []
        for item in items {
            guard case .object(let object) = item else {
                found.append(ResetPassViolation(reason: "pass-not-an-object", pass: nil))
                continue
            }
            let id = string(object, ResetPassField.id)
            func flag(_ reason: String) { found.append(ResetPassViolation(reason: reason, pass: id)) }
            if let id {
                if !isPassID(id) { flag("id") }
                if !seen.insert(id).inserted { flag("id-duplicate") }
            } else {
                flag("id")
            }
            if (string(object, ResetPassField.account) ?? "").isEmpty { flag("account") }
            if string(object, ResetPassField.kind).flatMap(ResetPassKind.init(raw:)) == nil { flag("kind") }
            if integer(object, ResetPassField.expiresAt) == nil { flag("expires_at_epoch") }
            if integer(object, ResetPassField.addedAt) == nil { flag("added_at_epoch") }
            if nullableInteger(object, ResetPassField.usedAt) == nil { flag("used_at_epoch") }
            switch nullableString(object, ResetPassField.note) {
            case nil: flag("note")
            case .some(let note?) where note.count > noteLimit: flag("note-too-long")
            default: break
            }
        }
        return found
    }

    /// `rp-` 뒤에 소문자 16진 8자리.
    static func isPassID(_ value: String) -> Bool {
        guard value.hasPrefix(idPrefix) else { return false }
        let digits = value.unicodeScalars.dropFirst(idPrefix.count)
        return digits.count == 8 && digits.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    static func string(_ object: JSONObject, _ key: String) -> String? {
        guard case .present(.string(let value)) = object.get(key) else { return nil }
        return value.value
    }

    /// 정수 초. 소수 토큰이나 범위 밖이면 `nil`.
    static func integer(_ object: JSONObject, _ key: String) -> Int64? {
        guard case .present(.number(let value)) = object.get(key) else { return nil }
        return value.int64Value
    }

    /// 없거나 `null` 이면 안쪽 `nil`, 형이 틀리면 바깥 `nil`.
    static func nullableInteger(_ object: JSONObject, _ key: String) -> Int64?? {
        switch object.get(key) {
        case .absent, .present(.null): return .some(nil)
        case .present(.number(let value)): return value.int64Value.map { .some($0) }
        default: return nil
        }
    }

    /// 없거나 `null` 이면 안쪽 `nil`, 형이 틀리면 바깥 `nil`.
    static func nullableString(_ object: JSONObject, _ key: String) -> String?? {
        switch object.get(key) {
        case .absent, .present(.null): return .some(nil)
        case .present(.string(let value)): return .some(value.value)
        default: return nil
        }
    }
}

/// 변형 중인 기록 문서.
///
/// 봉투와 리셋권 객체를 **파싱한 트리 그대로** 들고 필요한 키만 `set` 한다(``InventoryDraft`` 와 같은 이유).
/// 다른 판본이 쓴 모르는 필드와 모르는 종류 문자열이 다른 리셋권을 바꾸는 쓰기에서 그대로 살아남는다.
struct ResetPassDraft: Equatable, Sendable {
    var envelope: JSONObject
    var passes: [JSONObject]

    /// 구조가 멀쩡한 문서에서만 만든다.
    init?(_ root: JSONValue) {
        guard case .object(let envelope) = root,
              case .present(.array(let items)) = envelope.get("passes")
        else { return nil }
        var passes: [JSONObject] = []
        for item in items {
            guard case .object(let object) = item else { return nil }
            passes.append(object)
        }
        self.envelope = envelope
        self.passes = passes
    }

    static func empty() -> ResetPassDraft {
        var envelope = JSONObject()
        envelope.set("schema", .mint(ResetPassRecord.schema))
        envelope.set("passes", .array([]))
        return ResetPassDraft(.object(envelope))!
    }

    var root: JSONValue {
        var out = envelope
        out.set("passes", .array(passes.map(JSONValue.object)))
        return .object(out)
    }

    /// 타입으로 읽은 리셋권. 검사를 통과한 문서에서는 빠지는 항목이 없다.
    var typed: [ResetPass] { passes.compactMap(ResetPass.init) }

    func index(of id: String) -> Int? {
        passes.firstIndex { ResetPassValidator.string($0, ResetPassField.id) == id }
    }
}
