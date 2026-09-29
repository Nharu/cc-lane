import Foundation

/// 사용량 파일 한 창의 관측.
struct UsageWindow: Equatable, Sendable {
    /// 분율. 클램프하지 않는다 — 1.0 을 넘는 값이 실제로 관측된다.
    let utilization: Decimal
    let resetsAtEpoch: Int64?
    let observedAtEpoch: Int64
    let source: String

    /// 트래커 창에서. 시각은 비관 방향으로 정수화한다 — 관측 시각은 내림(더 오래된 쪽이라 신선도를
    /// 짧게 잰다), 리셋 시각은 올림(리셋을 늦게 보는 쪽이라 이미 굴렀다고 앞질러 말하지 않는다).
    init(tracker window: TrackerWindow, observedAt: Double) {
        utilization = window.utilization
        resetsAtEpoch = window.resetsAtEpoch.flatMap { Self.integer($0.rounded(.up)) }
        observedAtEpoch = Self.integer(observedAt.rounded(.down)) ?? 0
        source = Self.trackerSource
    }

    /// 트래커 출처 토큰. 판독기가 이 출처에 1800초 TTL 을 건다.
    static let trackerSource = "tracker"

    /// `utilization ≥ 1.0` 이면 리셋 시각까지 소진이다.
    var isExhausted: Bool { utilization >= 1 }

    private static func integer(_ value: Double) -> Int64? {
        guard value.isFinite, value >= Double(Int64.min), value < Double(Int64.max) else { return nil }
        return Int64(value)
    }
}

/// 사용량 파일의 계정 한 항목.
struct UsageAccount: Equatable, Sendable {
    let id: String
    /// 인벤토리의 축자 문자열.
    let configDir: String
    let orgHash: OrgHash?
    let login: AccountLogin
    /// 마지막 사용량 프레임이 실어 보낸 상태 토큰의 자리. 트래커에는 그런 프레임이 없어 비어 있다.
    let status: String?
    let fiveHour: UsageWindow?
    let sevenDay: UsageWindow?

    /// 소진된 창들의 리셋 시각 중 가장 늦은 값. 소진된 창이 없거나 리셋 시각을 모르면 `nil`.
    var exhaustedUntilEpoch: Int64? {
        [fiveHour, sevenDay].compactMap { window in
            window.flatMap { $0.isExhausted ? $0.resetsAtEpoch : nil }
        }.max()
    }
}

/// `usage.json`, 스키마 `cc-lane-usage v1`.
///
/// 키 순서는 이 타입이 고정한다. 봉투는 `schema`·`written_at_epoch`·`publish_interval_s` 다음에
/// `accounts` 이고, 판독기의 파일 신선도 규칙이 앞의 둘을 잰다. 시각 키는 언제나 `_epoch` 접미 철자다.
struct UsageDocument: Equatable, Sendable {
    let writtenAtEpoch: Int64
    let publishIntervalSeconds: Int64
    let accounts: [UsageAccount]

    static let schema = "cc-lane-usage v1"

    var root: JSONValue {
        var envelope = JSONObject()
        envelope.set("schema", .mint(Self.schema))
        envelope.set("written_at_epoch", .mint(writtenAtEpoch))
        envelope.set("publish_interval_s", .mint(publishIntervalSeconds))
        envelope.set("accounts", .array(accounts.map(Self.account)))
        return .object(envelope)
    }

    /// 파일에 쓸 바이트 — 정준 출력과 끝 개행.
    var bytes: Data {
        var out = CanonJSON.encode(root, .pretty)
        out.append(0x0A)
        return Data(out)
    }

    private static func account(_ account: UsageAccount) -> JSONValue {
        var object = JSONObject()
        object.set("id", .mint(account.id))
        object.set("config_dir", .mint(account.configDir))
        object.set("org_hash", account.orgHash.map { .mint($0.value) } ?? .null)
        object.set("login", .mint(account.login.rawValue))
        object.set("status", account.status.map { .mint($0) } ?? .null)
        object.set("exhausted_until_epoch", account.exhaustedUntilEpoch.map { .mint($0) } ?? .null)
        var windows = JSONObject()
        windows.set("five_hour", window(account.fiveHour))
        windows.set("seven_day", window(account.sevenDay))
        object.set("windows", .object(windows))
        return .object(object)
    }

    private static func window(_ window: UsageWindow?) -> JSONValue {
        guard let window, let utilization = number(window.utilization) else { return .null }
        var object = JSONObject()
        object.set("utilization", utilization)
        object.set("resets_at_epoch", window.resetsAtEpoch.map { .mint($0) } ?? .null)
        object.set("observed_at_epoch", .mint(window.observedAtEpoch))
        object.set("source", .mint(window.source))
        return .object(object)
    }

    /// 십진 분율을 JSON 숫자로. 숫자 생성 경로가 Int64 전용이므로 십진 표기를 파서에 통과시켜 원
    /// 토큰으로 싣는다 — 파서를 거치므로 JSON 문법에 맞지 않는 표기가 파일에 실릴 수 없다.
    static func number(_ value: Decimal) -> JSONValue? {
        guard !value.isNaN, case .number(let number)? = try? CanonJSON.parse(Array(value.description.utf8))
        else { return nil }
        return .number(number)
    }
}
