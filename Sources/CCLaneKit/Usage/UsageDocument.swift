import Foundation

/// 사용량 파일 한 창의 관측.
///
/// 창은 숫자 생산자가 받아들인 값으로만 만들어진다. 그래서 소진 시각·관측 수·발행 바이트가 언제나 같은
/// 창을 읽는다 — 내부 창과 직렬화가 갈리는 자리가 없다.
struct UsageWindow: Equatable, Sendable {
    /// 분율 `p / 100`. 클램프하지 않는다 — 1.0 을 넘는 값이 실제로 관측된다.
    let utilization: Double
    /// 유닉스 epoch 초. 정수로 만들지 않는다.
    let resetsAtEpoch: Double?
    let observedAtEpoch: Double
    let source: String
    /// 생산자가 받아들인 JSON 숫자. 직렬화는 이것을 그대로 싣는다.
    let utilizationNumber: JSONValue
    let resetsAtNumber: JSONValue?
    let observedAtNumber: JSONValue

    /// 트래커 행의 원시 값에서. 생산자가 분율이나 관측 시각을 받아들이지 않으면 창이 없다(발행
    /// `null`). 리셋이 없거나 생산자가 받아들이지 않으면 `resets_at_epoch` 만 `null` 이다.
    init?(percentRaw: Double?, resetCocoa: Double?, lastUpdatedCocoa: Double?) {
        guard let percentRaw, let lastUpdatedCocoa else { return nil }
        let utilization = percentRaw / 100
        let observed = lastUpdatedCocoa + TrackerIngest.cocoaEpochOffset
        guard let utilizationNumber = UsageDocument.number(utilization),
              let observedAtNumber = UsageDocument.number(observed)
        else { return nil }
        self.utilization = utilization
        self.utilizationNumber = utilizationNumber
        self.observedAtEpoch = observed
        self.observedAtNumber = observedAtNumber
        let reset = resetCocoa.map { $0 + TrackerIngest.cocoaEpochOffset }
        if let reset, let resetsAtNumber = UsageDocument.number(reset) {
            self.resetsAtEpoch = reset
            self.resetsAtNumber = resetsAtNumber
        } else {
            self.resetsAtEpoch = nil
            self.resetsAtNumber = nil
        }
        source = Self.trackerSource
    }

    /// 트래커 출처 토큰. 판독기가 이 출처에 1800초 TTL 을 건다.
    static let trackerSource = "tracker"

    /// `utilization ≥ 1.0` 이면 리셋 시각까지 소진이다.
    var isExhausted: Bool { utilization >= 1 }
}

/// 사용량 파일의 계정 한 항목.
struct UsageAccount: Equatable, Sendable {
    let id: String
    /// 인벤토리의 축자 문자열.
    let configDir: String
    let orgHash: OrgHash?
    /// 판정할 수 없으면 `nil` 이고 JSON `null` 로 실린다.
    let login: LoginToken?
    /// 마지막 사용량 프레임이 실어 보낸 상태 토큰의 자리. 트래커에는 그런 프레임이 없어 비어 있다.
    let status: String?
    let fiveHour: UsageWindow?
    let sevenDay: UsageWindow?
    /// 그 계정의 리셋권 요약. 기록을 읽지 못했으면 `nil` 이고 JSON `null` 로 실린다.
    let resetPasses: ResetPassSummary?
    /// 대여 결정. 대여에 등록된 행에만 있고, 없으면 키 자체를 싣지 않는다.
    var lending: LendingDecision? = nil

    /// 소진된 창 가운데 리셋 시각을 아는 것의 가장 늦은 리셋. 그런 창이 없으면 `nil`.
    var exhaustedUntil: UsageWindow? {
        [fiveHour, sevenDay].compactMap { $0 }
            .filter { $0.isExhausted && $0.resetsAtEpoch != nil }
            .max { ($0.resetsAtEpoch ?? 0) < ($1.resetsAtEpoch ?? 0) }
    }

    var exhaustedUntilEpoch: Double? { exhaustedUntil?.resetsAtEpoch }

    /// 발행된 창을 하나 이상 가졌는가.
    var isObserved: Bool { fiveHour != nil || sevenDay != nil }
}

/// `usage.json`, 스키마 `cc-lane-usage v1`.
///
/// 키 순서는 이 타입이 고정한다. 봉투는 `schema`·`written_at_epoch`·`publish_interval_s` 다음에
/// `accounts` 이고, 판독기의 파일 신선도 규칙이 앞의 둘을 잰다. 시각 키는 언제나 `_epoch` 접미 철자다.
/// 대여에 등록된 행만 `reset_passes` 다음에 `lending` 을 더 싣는다.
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
        object.set("login", account.login.map { .mint($0.rawValue) } ?? .null)
        object.set("status", account.status.map { .mint($0) } ?? .null)
        object.set("exhausted_until_epoch", account.exhaustedUntil?.resetsAtNumber ?? .null)
        var windows = JSONObject()
        windows.set("five_hour", window(account.fiveHour))
        windows.set("seven_day", window(account.sevenDay))
        object.set("windows", .object(windows))
        object.set("reset_passes", account.resetPasses.map(resetPasses) ?? .null)
        if let lending = account.lending { object.set("lending", lending.value) }
        return .object(object)
    }

    private static func resetPasses(_ summary: ResetPassSummary) -> JSONValue {
        var object = JSONObject()
        object.set("held", .array(summary.held.map { held in
            var pass = JSONObject()
            pass.set("id", .mint(held.id))
            pass.set("kind", .mint(held.kind.rawValue))
            pass.set("expires_at_epoch", .mint(held.expiresAtEpoch))
            return .object(pass)
        }))
        var reserve = JSONObject()
        reserve.set("five_hour", summary.reserveFiveHour.flatMap(number) ?? .null)
        reserve.set("seven_day", summary.reserveSevenDay.flatMap(number) ?? .null)
        object.set("reserve", .object(reserve))
        return .object(object)
    }

    private static func window(_ window: UsageWindow?) -> JSONValue {
        guard let window else { return .null }
        var object = JSONObject()
        object.set("utilization", window.utilizationNumber)
        object.set("resets_at_epoch", window.resetsAtNumber ?? .null)
        object.set("observed_at_epoch", window.observedAtNumber)
        object.set("source", .mint(window.source))
        return .object(object)
    }

    /// `Double` 을 JSON 숫자로. 받아들이지 않으면 `nil` 이다.
    ///
    /// 유한한 값만 받는다. 토큰은 `description` 에서 끝의 `.0` 을 뗀 것이고, 그 토큰을 파서로 되읽어
    /// 비트가 같을 때만 받는다 — 파서를 거치므로 JSON 문법에 맞지 않는 표기가 파일에 실릴 수 없고, 비트
    /// 대조로 읽는 쪽이 같은 값을 얻는다. `-0.0` 은 `-0` 이 된다.
    static func number(_ value: Double) -> JSONValue? {
        guard value.isFinite else { return nil }
        var token = value.description
        if token.hasSuffix(".0") { token.removeLast(2) }
        guard case .number(let number)? = try? CanonJSON.parse(Array(token.utf8)),
              number.doubleValue?.bitPattern == value.bitPattern
        else { return nil }
        return .number(number)
    }
}
