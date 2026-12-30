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

    /// 수집 상태 파일의 창 하나와 그 성공 관측의 시각에서. 생산자가 분율을 받아들이지 않으면 창이 없다
    /// (발행 `null`). 리셋이 없으면 `resets_at_epoch` 만 `null` 이다. 관측 시각은 응답을 받은 시각
    /// 그대로다 — 실패한 계정도 마지막 성공을 원래 시각으로 실어 판독기의 TTL 이 나이를 잰다.
    init?(_ window: UsageCollectionWindow, observedAtEpoch: Int64) {
        let utilization = window.utilization
        let observed = Double(observedAtEpoch)
        guard let utilizationNumber = UsageDocument.number(utilization),
              let observedAtNumber = UsageDocument.number(observed)
        else { return nil }
        self.utilization = utilization
        self.utilizationNumber = utilizationNumber
        self.observedAtEpoch = observed
        self.observedAtNumber = observedAtNumber
        if let reset = window.resetsAtEpoch.map(Double.init), let resetsAtNumber = UsageDocument.number(reset) {
            self.resetsAtEpoch = reset
            self.resetsAtNumber = resetsAtNumber
        } else {
            self.resetsAtEpoch = nil
            self.resetsAtNumber = nil
        }
        source = Self.oauthUsageSource
    }

    /// 사용량 주소 직접 호출의 출처 토큰. 판독기가 이 출처에 1800초 TTL 을 건다.
    static let oauthUsageSource = "oauth-usage"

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
    /// 마지막 사용량 프레임이 실어 보낸 상태 토큰의 자리. 사용량 주소 응답에는 그런 프레임이 없어 비어 있다.
    let status: String?
    let fiveHour: UsageWindow?
    let sevenDay: UsageWindow?
    /// 그 계정의 리셋권 요약. 기록을 읽지 못했으면 `nil` 이고 JSON `null` 로 실린다.
    let resetPasses: ResetPassSummary?
    /// 대여 결정. 대여에 등록된 행에만 있고, 없으면 키 자체를 싣지 않는다.
    var lending: LendingDecision? = nil
    /// 5시간 한도의 유효 상태. 모든 계정이 싣는다. 발행기가 잠금 안에서 판정과 인벤토리 지정으로 단다.
    var fiveHourLimit: FiveHourLimit = .unknownAuto
    /// 그 계정의 사용량 수집 상태. 수집 상태 파일에 항목이 없으면 `pending` 이다.
    var collection: UsageCollectionStatus = .pending

    /// 소진된 창 가운데 리셋 시각을 아는 것의 가장 늦은 리셋. 그런 창이 없으면 `nil`. 5시간 한도가 없는
    /// 계정은 주간 창만 본다 — 그 계정의 5시간 창은 소진되어도 쓰는 것을 막지 않는다.
    var exhaustedUntil: UsageWindow? {
        (fiveHourLimit.state == .unlimited ? [sevenDay] : [fiveHour, sevenDay]).compactMap { $0 }
            .filter { $0.isExhausted && $0.resetsAtEpoch != nil }
            .max { ($0.resetsAtEpoch ?? 0) < ($1.resetsAtEpoch ?? 0) }
    }

    var exhaustedUntilEpoch: Double? { exhaustedUntil?.resetsAtEpoch }

    /// 발행된 창을 하나 이상 가졌는가.
    var isObserved: Bool { fiveHour != nil || sevenDay != nil }
}

/// 계정의 사용량 수집 상태. 발행본의 `collection` 객체다.
///
/// 마지막 시도가 실패했으면 `failed` 와 그 사유, 성공했으면 `ok`, 아직 시도한 적이 없으면 `pending` 이다.
/// `succeeded_at_epoch` 는 마지막 성공 관측의 시각이고, 실패가 이어져도 그 값은 그대로 남는다.
/// `stopped_at_epoch` 는 서버가 자격을 거듭 거부해 요청을 멈춘 시각이고, 멈추지 않았으면 `null` 이다.
/// `failure_kind` 는 마지막 실패가 남긴 자격 읽기 실패의 종류, `next_attempt_at_epoch` 는 다음 시도 시각이다. 둘 다
/// `failed` 일 때만 값을 가지고, 그 밖에는 `null` 이다.
struct UsageCollectionStatus: Equatable, Sendable {
    enum State: String, Equatable, Sendable {
        case ok
        case failed
        case pending
    }

    let state: State
    let reason: UsageCollectionReason?
    let attemptedAtEpoch: Int64?
    let succeededAtEpoch: Int64?
    let stoppedAtEpoch: Int64?
    let failureKind: CredentialReadFailureKind?
    let nextAttemptAtEpoch: Int64?

    static let pending = UsageCollectionStatus(state: .pending, reason: nil, attemptedAtEpoch: nil,
                                               succeededAtEpoch: nil)

    /// 수집 상태 파일의 항목에서. 항목이 없으면 `pending` 이다.
    init(_ entry: UsageCollectionEntry?) {
        guard let entry, let attempted = entry.lastAttemptAtEpoch else {
            self = .init(state: .pending, reason: nil, attemptedAtEpoch: nil,
                         succeededAtEpoch: entry?.lastSuccess?.observedAtEpoch)
            return
        }
        let failed = entry.lastReason != nil
        self.init(state: failed ? .failed : .ok, reason: entry.lastReason,
                  attemptedAtEpoch: attempted, succeededAtEpoch: entry.lastSuccess?.observedAtEpoch,
                  stoppedAtEpoch: entry.isStopped ? entry.stoppedAtEpoch : nil,
                  failureKind: failed ? entry.lastFailureKind : nil,
                  nextAttemptAtEpoch: failed ? entry.nextAttemptAtEpoch : nil)
    }

    init(state: State, reason: UsageCollectionReason?, attemptedAtEpoch: Int64?, succeededAtEpoch: Int64?,
         stoppedAtEpoch: Int64? = nil, failureKind: CredentialReadFailureKind? = nil,
         nextAttemptAtEpoch: Int64? = nil) {
        self.state = state
        self.reason = reason
        self.attemptedAtEpoch = attemptedAtEpoch
        self.succeededAtEpoch = succeededAtEpoch
        self.stoppedAtEpoch = stoppedAtEpoch
        self.failureKind = failureKind
        self.nextAttemptAtEpoch = nextAttemptAtEpoch
    }

    /// 키 순서는 `state`, `reason`, `attempted_at_epoch`, `succeeded_at_epoch`, `stopped_at_epoch`, `failure_kind`,
    /// `next_attempt_at_epoch`.
    var value: JSONValue {
        var object = JSONObject()
        object.set("state", .mint(state.rawValue))
        object.set("reason", reason.map { .mint($0.rawValue) } ?? .null)
        object.set("attempted_at_epoch", attemptedAtEpoch.map { .mint($0) } ?? .null)
        object.set("succeeded_at_epoch", succeededAtEpoch.map { .mint($0) } ?? .null)
        object.set("stopped_at_epoch", stoppedAtEpoch.map { .mint($0) } ?? .null)
        object.set("failure_kind", failureKind.map { .mint($0.rawValue) } ?? .null)
        object.set("next_attempt_at_epoch", nextAttemptAtEpoch.map { .mint($0) } ?? .null)
        return .object(object)
    }
}

/// 계정의 5시간 한도 유효 상태와 그 출처. 발행본의 `five_hour_limit` 객체다.
struct FiveHourLimit: Equatable, Sendable {
    /// 상태를 정한 곳 — 판정기(`auto`) 또는 인벤토리의 수동 지정(`manual`).
    enum Source: String, Equatable, Sendable {
        case auto
        case manual
    }

    let state: FiveHourLimitState
    let source: Source

    /// 판정도 지정도 없는 계정의 값.
    static let unknownAuto = FiveHourLimit(state: .unknown, source: .auto)

    /// 키 순서는 `state`, `source`.
    var value: JSONValue {
        var object = JSONObject()
        object.set("state", .mint(state.rawValue))
        object.set("source", .mint(source.rawValue))
        return .object(object)
    }
}

/// `usage.json`, 스키마 `cc-lane-usage v1`.
///
/// 키 순서는 이 타입이 고정한다. 봉투는 `schema`·`written_at_epoch`·`publish_interval_s` 다음에
/// `accounts` 이고, 판독기의 파일 신선도 규칙이 앞의 둘을 잰다. 시각 키는 언제나 `_epoch` 접미 철자다.
/// 계정 키는 `id`·`config_dir`·`org_hash`·`login`·`status`·`exhausted_until_epoch`·`windows`·
/// `collection`·`five_hour_limit`·`reset_passes` 순서이고, 대여에 등록된 행만 `reset_passes` 다음에 `lending` 을 더 싣는다.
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
        object.set("collection", account.collection.value)
        object.set("five_hour_limit", account.fiveHourLimit.value)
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
