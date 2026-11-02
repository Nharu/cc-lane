import Foundation

/// 계정이 무인 임대를 받는지. 닫힌 열거다 — 라우터가 이 셋 밖의 값을 인벤토리 깨짐으로 읽는다.
package enum UnattendedState: String, CaseIterable, Sendable {
    /// 새 임대를 받는다.
    case enabled
    /// 은퇴용이다. 새 임대를 받지 않고, 살아 있는 임대는 끝까지 간다.
    case draining
    /// 임대를 받지 않는다. 사람이 그 디렉터리 안에서 로그인하기 전의 계정과 예약 계정이 여기 있다.
    case disabled
}

/// 대화형 예약 계정의 남는 한도를 무인 런에 빌려 주는 것을 허용하는지. 키가 없으면 `off` 다.
package enum InteractiveLending: String, CaseIterable, Sendable {
    case auto
    case off
}

/// 계정의 5시간 한도를 사람이 어떻게 지정했는지. 키가 없으면 `auto` 다 — 발행기의 자동 판정을 따른다.
package enum FiveHourLimitSetting: String, CaseIterable, Sendable {
    /// 자동 판정을 따른다.
    case auto
    /// 5시간 한도가 없다.
    case unlimited
    /// 5시간 한도가 있다.
    case limited
}

/// 인벤토리의 계정 한 항목을 타입으로 읽은 것. 불변식을 통과한 문서에서만 만든다.
package struct InventoryAccount: Equatable, Sendable {
    package let id: String
    /// **축자 문자열이다.** 어디에서도 정규화하지 않는다 — 끝 슬래시 하나가 키체인 슬롯을 통째로
    /// 바꾸고, 틀린 슬롯은 「로그아웃된 계정」으로 나타난다.
    package let configDir: String
    package let label: String
    package let interactiveReserved: Bool
    package let unattended: UnattendedState
    package let addedAt: String
    /// **총함수 판독이다.** 값이 정확히 문자열 `"auto"` 일 때만 `.auto` 이고, 키가 없거나 `"off"` 거나 결함
    /// 값(값 밖 문자열·문자열 아닌 값·`null`)이면 `.off` 다. 결함 값은 연성 위반이라 이 항목을 만들지
    /// 못하게 하면 읽는 쪽의 개수 대조가 닫힌다.
    package let interactiveLending: InteractiveLending
    /// **총함수 판독이다.** 값이 불리언 `true` 일 때만 참이고, 키가 없거나 `false` 거나 결함 값(불리언 아닌
    /// 값·`null`)이면 거짓이다. 결함 값은 연성 위반이라 이 항목을 만들지 못하게 하면 읽는 쪽의 개수 대조가
    /// 닫힌다.
    package let publishOnly: Bool
    /// **총함수 판독이다.** 값이 `"auto"`·`"unlimited"`·`"limited"` 가운데 하나인 문자열일 때만 그 값이고,
    /// 키가 없거나 결함 값(값 밖 문자열·문자열 아닌 값·`null`)이면 `.auto` 다. 결함 값은 연성 위반이라 이
    /// 항목을 만들지 못하게 하면 읽는 쪽의 개수 대조가 닫힌다.
    package let fiveHourLimit: FiveHourLimitSetting

    /// 대여에 등록됐는지 — `auto` 이고, 대화형 예약이고, 무인 꺼짐일 때만.
    package var isLendingEnrolled: Bool {
        interactiveLending == .auto && interactiveReserved && unattended == .disabled
    }

    /// 발행 전용 행인지 — `publish_only` 가 참이고, 대화형 예약이 아니고, 무인 꺼짐이고, 대여가 `auto` 가
    /// 아닐 때만.
    package var isPublishOnly: Bool {
        publishOnly && !interactiveReserved && unattended == .disabled && interactiveLending != .auto
    }

    init?(_ object: JSONObject) {
        guard let id = InventoryValidator.string(object, AccountField.id),
              let configDir = InventoryValidator.string(object, AccountField.configDir),
              let label = InventoryValidator.string(object, AccountField.label),
              let reserved = InventoryValidator.bool(object, AccountField.interactiveReserved),
              let unattended = InventoryValidator.string(object, AccountField.unattended)
                  .flatMap(UnattendedState.init(rawValue:)),
              let addedAt = InventoryValidator.string(object, AccountField.addedAt)
        else { return nil }
        self.id = id
        self.configDir = configDir
        self.label = label
        self.interactiveReserved = reserved
        self.unattended = unattended
        self.addedAt = addedAt
        self.interactiveLending =
            InventoryValidator.string(object, AccountField.interactiveLending) == InteractiveLending.auto.rawValue
            ? .auto : .off
        self.publishOnly = InventoryValidator.bool(object, AccountField.publishOnly) == true
        self.fiveHourLimit = InventoryValidator.string(object, AccountField.fiveHourLimit)
            .flatMap(FiveHourLimitSetting.init(rawValue:)) ?? .auto
    }
}

/// 계정 객체의 키 이름. 새 항목은 이 선언 순서로 키를 싣는다.
enum AccountField {
    static let id = "id"
    static let configDir = "config_dir"
    static let label = "label"
    static let interactiveReserved = "interactive_reserved"
    static let unattended = "unattended"
    static let addedAt = "added_at"
    static let interactiveLending = "interactive_lending"
    static let publishOnly = "publish_only"
    static let fiveHourLimit = "five_hour_limit"
}

/// 인벤토리 파일 판독의 결과.
enum InventoryRead: Equatable, Sendable {
    /// 파일이 없다. 라우팅이 꺼진 상태다.
    case absent
    /// JSON 으로 읽혔다. 불변식은 아직 보지 않았다.
    case present(JSONValue)
    /// 읽지 못했거나 JSON 이 아니다. 라우터는 이것을 깨짐으로 읽고 런 시작을 거부한다.
    case unreadable(reason: String)
}

/// 변형 중인 인벤토리.
///
/// 봉투와 계정 객체를 **파싱한 트리 그대로** 들고 필요한 키만 `set` 한다. 다른 판본의 기록자가 더한
/// 모르는 키를 이 기록자가 조용히 지우지 않게 하려는 것이다 — 타입으로 읽었다가 다시 직렬화하면
/// 모르는 키는 그 왕복에서 사라진다.
struct InventoryDraft: Equatable, Sendable {
    var envelope: JSONObject
    var accounts: [JSONObject]

    /// 구조가 멀쩡한 문서에서만 만든다. 구조 위반이 있으면 `nil`.
    init?(_ root: JSONValue) {
        guard case .object(let envelope) = root,
              case .present(.array(let items)) = envelope.get("accounts")
        else { return nil }
        var accounts: [JSONObject] = []
        for item in items {
            guard case .object(let object) = item else { return nil }
            accounts.append(object)
        }
        self.envelope = envelope
        self.accounts = accounts
    }

    /// 계정이 하나도 없는 새 문서.
    static func empty() -> InventoryDraft {
        var envelope = JSONObject()
        envelope.set("schema", .mint(InventoryValidator.schema))
        envelope.set("accounts", .array([]))
        // 위에서 만든 봉투는 구조 조건을 만족하므로 실패하지 않는다.
        return InventoryDraft(.object(envelope))!
    }

    /// 직렬화할 트리. 계정 배열을 봉투 안 원래 자리에 되쓴다.
    var root: JSONValue {
        var out = envelope
        out.set("accounts", .array(accounts.map(JSONValue.object)))
        return .object(out)
    }

    /// id 가 스칼라 단위로 같은 첫 계정의 위치.
    func index(of id: String) -> Int? {
        let wanted = InventoryValidator.scalars(id)
        return accounts.firstIndex { object in
            InventoryValidator.string(object, AccountField.id).map(InventoryValidator.scalars) == wanted
        }
    }
}
