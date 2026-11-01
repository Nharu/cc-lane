import Foundation

/// 인벤토리 위반의 사유 토큰.
///
/// 앞의 열넷은 cc-cmds 라우터의 인벤토리 검증이 내는 토큰과 **철자와 순서가 같다.** 라우터는 규칙을
/// 이 순서로 훑어 첫 위반 하나만 내므로, 이 열거의 선언 순서가 곧 두 판정이 같은 답을 내는 조건이다.
/// 그다음 다섯은 라우터가 보지 않는 기록자 쪽 검사이고, 라우터 토큰을 전부 통과한 뒤에만 첫 위반이
/// 된다 — 그래서 이 기록자가 통과시킨 파일은 라우터도 통과시킨다.
/// 마지막 다섯은 연성 토큰이다(``isSoft``). 치명 규칙을 모두 본 뒤 이 순서로 검사하고, 인벤토리 전체의
/// 유효성을 바꾸지 않는다 — 읽는 쪽은 ``InventoryValidator/fatalViolations(of:prefix:)`` 로 거르고,
/// 쓰는 쪽은 연성 위반도 새로 만들지 않게 모든 위반으로 거부한다.
package enum InventoryReason: String, CaseIterable, Sendable {
    case notObject = "not-object"
    case schema
    case accounts
    case accountNotObject = "account-not-object"
    case id
    case idDuplicate = "id-duplicate"
    case configDir = "config_dir"
    case configDirControl = "config_dir-control"
    case configDirPrefix = "config_dir-prefix"
    case configDirTrailingSlash = "config_dir-trailing-slash"
    case configDirDuplicate = "config_dir-duplicate"
    case unattended
    case interactiveReserved = "interactive_reserved"
    case reservedNotDisabled = "reserved-not-disabled"
    /// id 가 ASCII 영숫자와 `-` 밖의 문자를 담았다. 원장 행의 `계정=` 값이 안전 문자여야 한다.
    case idCharset = "id-charset"
    case label
    case addedAt = "added_at"
    /// `$HOME/.claude-` 뒤의 이름이 비었거나 `/` 를 담았거나 `.`·`..` 이다. 계정 디렉터리는 홈 바로 아래
    /// 디렉터리 하나여야 하고, 이 검사가 없으면 `.claude-x/../.claude-cc` 같은 철자가 예약 검사를 비켜 간다.
    case configDirName = "config_dir-name"
    /// 예약 이름(대소문자 무시)의 디렉터리다. 공유 원본(`shared`)은 계정이 될 수 없고, 사람의 대화형
    /// 디렉터리(`cc`)는 `interactive_reserved` 로만 오른다. 라우터는 예약을 플래그로만 판정하므로 이
    /// 불변식을 지킬 수 있는 곳은 기록자뿐이다.
    case configDirReserved = "config_dir-reserved"
    /// `interactive_lending` 이 있는데 문자열 `"auto"`·`"off"` 가 아니다(문자열 아닌 값과 `null` 포함).
    case interactiveLending = "interactive-lending"
    /// `interactive_lending` 이 `"auto"` 인데 `interactive_reserved` 가 참이 아니다.
    case lendingNotReserved = "lending-not-reserved"
    /// `publish_only` 가 있는데 불리언이 아니다(`null` 포함).
    case publishOnly = "publish-only"
    /// `publish_only` 가 참인데 `interactive_reserved` 가 참이거나, `unattended` 가 `disabled` 가 아니거나,
    /// `interactive_lending` 이 `"auto"` 다.
    case publishNotIsolated = "publish-not-isolated"
    /// `five_hour_limit` 이 있는데 문자열 `"auto"`·`"unlimited"`·`"limited"` 가 아니다(문자열 아닌 값과 `null`
    /// 포함).
    case fiveHourLimit = "five-hour-limit"

    /// 라우터도 같은 토큰으로 판정하는 검사인지.
    package var isRouterChecked: Bool {
        switch self {
        case .idCharset, .label, .addedAt, .configDirName, .configDirReserved,
             .interactiveLending, .lendingNotReserved, .publishOnly, .publishNotIsolated, .fiveHourLimit:
            return false
        case .notObject, .schema, .accounts, .accountNotObject, .id, .idDuplicate, .configDir,
             .configDirControl, .configDirPrefix, .configDirTrailingSlash, .configDirDuplicate,
             .unattended, .interactiveReserved, .reservedNotDisabled:
            return true
        }
    }

    /// 봉투 구조가 깨진 위반인지. 이런 문서에는 어떤 변형도 얹지 않는다 — 계정 목록이 무엇인지부터
    /// 알 수 없으므로 한 항목을 고치는 변형이 성립하지 않는다.
    package var isStructural: Bool {
        switch self {
        case .notObject, .schema, .accounts, .accountNotObject:
            return true
        case .id, .idDuplicate, .configDir, .configDirControl, .configDirPrefix, .configDirTrailingSlash,
             .configDirDuplicate, .unattended, .interactiveReserved, .reservedNotDisabled,
             .idCharset, .label, .addedAt, .configDirName, .configDirReserved,
             .interactiveLending, .lendingNotReserved, .publishOnly, .publishNotIsolated, .fiveHourLimit:
            return false
        }
    }

    /// 연성 위반인지. 연성 위반만 있는 인벤토리는 유효하고, 결함 값은 대여 등록 아님·발행 전용 아님·5시간
    /// 한도 자동으로 읽힌다.
    package var isSoft: Bool {
        switch self {
        case .interactiveLending, .lendingNotReserved, .publishOnly, .publishNotIsolated, .fiveHourLimit:
            return true
        case .notObject, .schema, .accounts, .accountNotObject, .id, .idDuplicate, .configDir,
             .configDirControl, .configDirPrefix, .configDirTrailingSlash, .configDirDuplicate,
             .unattended, .interactiveReserved, .reservedNotDisabled,
             .idCharset, .label, .addedAt, .configDirName, .configDirReserved:
            return false
        }
    }
}

/// 인벤토리 위반 하나.
package struct InventoryViolation: Equatable, Sendable {
    package let reason: InventoryReason
    /// 위반한 계정. 봉투 수준 위반이면 `nil`, id 가 문자열이 아니면 `#<배열 위치>`.
    package let account: String?

    package init(reason: InventoryReason, account: String?) {
        self.reason = reason
        self.account = account
    }
}

/// 인벤토리 문서의 불변식 검사.
///
/// 불변식 셋 — (1) `config_dir` 가 `$HOME/.claude-` 로 시작하고 끝 슬래시·제어 문자가 없다, (2) `id` 와
/// `config_dir` 가 각각 유일하다, (3) `interactive_reserved` 는 `unattended: disabled` 를 함의한다 — 과
/// 그 앞의 타입 검사를 라우터와 같은 규칙 순서로 적용한다. 기록자 쪽 검사(id 문자 집합·`label`·
/// `added_at`·디렉터리 이름·예약 이름)는 그 뒤에 붙고, 연성 검사(`interactive_lending`·`publish_only`·
/// `five_hour_limit`)는 맨
/// 뒤에 붙는다.
///
/// **첫 위반에서 멈추지 않고 규칙별로 전부 모은다.** `account check` 가 한 번에 보고해야 사람이 한 번에
/// 고친다. 모으는 순서가 규칙 우선이라 목록의 첫 라우터 토큰이 라우터의 답과 같다.
///
/// **문자열 비교는 유니코드 스칼라 단위다.** Swift 의 `String` 동등은 정준 동치를 따르므로(`K` 와 켈빈
/// 기호가 같다) 그대로 쓰면 라우터가 서로 다르다고 보는 두 id 를 중복으로 판정한다. 라우터는 코드
/// 포인트로 비교하므로 여기서도 스칼라 열로 비교한다.
enum InventoryValidator {
    static let schema = "cc-lane-accounts v1"

    static func violations(of root: JSONValue, prefix: String) -> [InventoryViolation] {
        guard case .object(let envelope) = root else { return [.init(reason: .notObject, account: nil)] }
        guard case .present(.string(let schemaValue)) = envelope.get("schema"),
              scalars(schemaValue.value) == scalars(schema)
        else { return [.init(reason: .schema, account: nil)] }
        guard case .present(.array(let items)) = envelope.get("accounts") else {
            return [.init(reason: .accounts, account: nil)]
        }
        var objects: [(label: String, object: JSONObject)] = []
        var out: [InventoryViolation] = []
        for (index, item) in items.enumerated() {
            guard case .object(let object) = item else {
                out.append(.init(reason: .accountNotObject, account: "#\(index)"))
                continue
            }
            objects.append((label(of: object, index: index), object))
        }
        if !out.isEmpty { return out }

        func each(_ reason: InventoryReason, _ violated: (JSONObject) -> Bool) {
            for entry in objects where violated(entry.object) {
                out.append(.init(reason: reason, account: entry.label))
            }
        }
        func duplicates(_ reason: InventoryReason, _ key: String) {
            var seen: Set<[Unicode.Scalar]> = []
            for entry in objects {
                guard let value = string(entry.object, key) else { continue }
                if !seen.insert(scalars(value)).inserted {
                    out.append(.init(reason: reason, account: entry.label))
                }
            }
        }
        let prefixBytes = Array(prefix.utf8)

        each(.id) { string($0, "id").map(\.isEmpty) ?? true }
        duplicates(.idDuplicate, "id")
        each(.configDir) { string($0, "config_dir") == nil }
        each(.configDirControl) { object in
            string(object, "config_dir")?.unicodeScalars.contains { $0.properties.generalCategory == .control } ?? false
        }
        each(.configDirPrefix) { object in
            string(object, "config_dir").map { !$0.utf8.starts(with: prefixBytes) } ?? false
        }
        each(.configDirTrailingSlash) { string($0, "config_dir")?.utf8.last == UInt8(ascii: "/") }
        duplicates(.configDirDuplicate, "config_dir")
        each(.unattended) { object in
            string(object, "unattended").flatMap(UnattendedState.init(rawValue:)) == nil
        }
        each(.interactiveReserved) { bool($0, "interactive_reserved") == nil }
        each(.reservedNotDisabled) { object in
            bool(object, "interactive_reserved") == true && string(object, "unattended") != UnattendedState.disabled.rawValue
        }
        each(.idCharset) { object in
            guard let id = string(object, "id"), !id.isEmpty else { return false }
            return !id.unicodeScalars.allSatisfy(isIDScalar)
        }
        each(.label) { string($0, "label") == nil }
        each(.addedAt) { string($0, "added_at") == nil }

        // 이름 검사는 라우터 쪽 `config_dir` 위반이 없는 계정에만 낸다 — 끝 슬래시 하나가 두 토큰을 내지 않게.
        let pathFaults: Set<InventoryReason> = [.configDir, .configDirControl, .configDirPrefix,
                                                .configDirTrailingSlash, .configDirDuplicate]
        let faulted = Set(out.filter { pathFaults.contains($0.reason) }.compactMap(\.account))
        func tail(_ object: JSONObject) -> String? {
            guard let configDir = string(object, "config_dir"), configDir.utf8.starts(with: prefixBytes) else { return nil }
            return String(decoding: configDir.utf8.dropFirst(prefixBytes.count), as: UTF8.self)
        }
        for entry in objects where !faulted.contains(entry.label) {
            guard let name = tail(entry.object) else { continue }
            if name.isEmpty || name.contains("/") || name == "." || name == ".." {
                out.append(.init(reason: .configDirName, account: entry.label))
            }
        }
        for entry in objects {
            guard let name = tail(entry.object)?.lowercased(), AccountDirID.reserved.contains(name) else { continue }
            if name == "shared" || bool(entry.object, "interactive_reserved") != true {
                out.append(.init(reason: .configDirReserved, account: entry.label))
            }
        }

        each(.interactiveLending) { object in
            guard case .present(let value) = object.get(AccountField.interactiveLending) else { return false }
            guard case .string(let text) = value else { return true }
            return InteractiveLending(rawValue: text.value) == nil
        }
        each(.lendingNotReserved) { object in
            string(object, AccountField.interactiveLending) == InteractiveLending.auto.rawValue
                && bool(object, "interactive_reserved") != true
        }
        each(.publishOnly) { object in
            guard case .present(let value) = object.get(AccountField.publishOnly) else { return false }
            guard case .bool = value else { return true }
            return false
        }
        each(.publishNotIsolated) { object in
            bool(object, AccountField.publishOnly) == true
                && (bool(object, "interactive_reserved") == true
                    || string(object, "unattended") != UnattendedState.disabled.rawValue
                    || string(object, AccountField.interactiveLending) == InteractiveLending.auto.rawValue)
        }
        each(.fiveHourLimit) { object in
            guard case .present(let value) = object.get(AccountField.fiveHourLimit) else { return false }
            guard case .string(let text) = value else { return true }
            return FiveHourLimitSetting(rawValue: text.value) == nil
        }
        return out
    }

    /// 연성 위반을 뺀 위반. 인벤토리를 거부하는 읽는 쪽은 이것이 비었는지로 판정한다.
    static func fatalViolations(of root: JSONValue, prefix: String) -> [InventoryViolation] {
        violations(of: root, prefix: prefix).filter { !$0.reason.isSoft }
    }

    /// 라우터가 이 문서에 낼 답. 라우터 토큰 위반이 없으면 `ok`.
    static func routerVerdict(_ violations: [InventoryViolation]) -> String {
        violations.first { $0.reason.isRouterChecked }?.reason.rawValue ?? "ok"
    }

    /// 연성 판정. 첫 연성 토큰, 없으면 `ok`. 구조가 깨진 문서는 계정 규칙까지 가지 않으므로 `ok` 다.
    static func softVerdict(_ violations: [InventoryViolation]) -> String {
        violations.first { $0.reason.isSoft }?.reason.rawValue ?? "ok"
    }

    /// id 한 글자로 쓸 수 있는 스칼라 — ASCII 영숫자와 `-`.
    static func isIDScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D: return true
        default: return false
        }
    }

    static func scalars(_ value: String) -> [Unicode.Scalar] { Array(value.unicodeScalars) }

    static func string(_ object: JSONObject, _ key: String) -> String? {
        guard case .present(.string(let value)) = object.get(key) else { return nil }
        return value.value
    }

    static func bool(_ object: JSONObject, _ key: String) -> Bool? {
        guard case .present(.bool(let value)) = object.get(key) else { return nil }
        return value
    }

    private static func label(of object: JSONObject, index: Int) -> String {
        if let id = string(object, "id"), !id.isEmpty { return id }
        return "#\(index)"
    }
}
