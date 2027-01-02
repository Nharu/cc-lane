import Foundation

// 사용량 파일(`cc-lane/usage.json`, 스키마 `cc-lane-usage v1`)의 판독기.
//
// 이 디렉터리는 앱 타깃과 `CCLaneKitTests` 양쪽에 컴파일된다(시험 쪽은 심볼릭 링크로 같은
// 파일을 본다). 그래서 Foundation·Dispatch·Observation·CCLaneKit 만 쓰고, 홈 디렉터리 API 와
// 프로세스 환경 조회는 두지 않는다 — 환경은 사전으로 주입받는다.
//
// 기록자(발행기)는 이 저장소에 없다. 판독기는 파일이 없거나 낡았으면 모든 계정을 unknown 으로
// 돌려주고, unknown 은 어떤 경로로도 「여유 있음」으로 읽히지 않는다.

/// 창 하나를 왜 모르는가. 표시와 진단용이며 판정은 전부 `unknown` 한 갈래로 모인다.
enum UsageUnknownReason: String, Equatable, Sendable {
    /// 기동 뒤 첫 틱 전이다.
    case notYetRead
    /// 경로를 해소할 환경이 없다(`XDG_STATE_HOME`·`HOME` 둘 다 비었다).
    case pathUnresolved
    case fileMissing
    case readFailed
    case parseFailed
    case schemaMismatch
    /// 봉투의 신선도 필드(`written_at_epoch`·`publish_interval_s`)가 없거나 쓸 수 없다.
    case envelopeMalformed
    /// `now - written_at_epoch > 3 × publish_interval_s`.
    case fileStale
    case accountAbsent
    case windowAbsent
    case windowMalformed
    /// 창이 자기 출처의 TTL 을 넘었다.
    case windowStale
    /// 계약이 TTL 을 정하지 않은 출처다. 신선도를 잴 수 없으므로 여유로 읽지 않는다.
    case sourceWithoutTTL
    /// 잠자기에서 깨어나 캐시를 무효화했고 아직 다시 읽지 않았다.
    case invalidatedOnWake
}

/// 창 하나의 판독 결과.
///
/// `resetElapsed` 는 `unknown` 과 섞지 않는다 — 그 창은 미지가 아니라 이미 유리하게 굴렀음이
/// 알려진 상태이고, 섞으면 방금 리셋된 계정이 낡은 수치를 든 계정보다 아래로 밀린다.
enum WindowReading: Equatable, Sendable {
    /// `utilization` 은 클램프하지 않은 원값이다(1.0 을 넘는 값이 실제로 관측된다).
    case known(utilization: Double, resetsAtEpoch: Double?)
    case resetElapsed
    case unknown(UsageUnknownReason)

    /// 알려진 사용률. 알려지지 않았으면 `nil` 이며, 호출자가 `nil` 을 0 으로 접으면 unknown 이
    /// 여유로 읽힌다 — 그래서 기본값을 주는 편의 접근자를 두지 않는다.
    var knownUtilization: Double? {
        if case .known(let utilization, _) = self { return utilization }
        return nil
    }

    var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}

/// 대여에 등록된 행의 `lending` 객체. 칸 이름과 뜻은 발행기가 쓰는 객체와 같다.
///
/// 표시 전용이다. 칸 하나가 없거나 `null` 이거나 형이 다르면 그 칸만 `nil` 이고, 표시는 그 자리를 `-` 로 보인다.
struct LendingReading: Equatable, Sendable {
    enum State: String, Equatable, Sendable {
        case open
        case closed
    }

    let state: State
    let reason: String?
    let mode: String?
    let untilEpoch: Double?
    let pWaived: Bool?
    let evaluatedAtEpoch: Double?
    let resetsAtEpoch: Double?
    let keepBp: Double?
    let ceilingBp: Double?
    let lendableBp: Double?
    let rateBpPerHour: Double?
    let rateSource: String?
    let pBp: Double?
    let mBp: Double?
    let netArmed: Bool?
    let donorReady: Bool?
    let lentLive: Double?
    let tripUntilEpoch: Double?
}

/// 행의 `collection` 객체. 발행기가 사용량 주소 수집의 마지막 결과를 싣는 칸이다.
///
/// 표시 전용이다. 객체가 아니거나 `state` 가 `ok`·`failed`·`pending` 밖이면 객체 전체를 읽지 않고, 나머지 칸은
/// 하나가 없거나 `null` 이거나 형이 다르면 그 칸만 `nil` 이다.
struct CollectionReading: Equatable, Sendable {
    enum State: String, Equatable, Sendable {
        case ok
        case failed
        case pending
    }

    let state: State
    let reason: String?
    let attemptedAtEpoch: Double?
    let succeededAtEpoch: Double?
    /// 인증 거부가 이어져 이 계정의 수집을 멈춘 시각. 멈추지 않았거나 값이 정수가 아니면 `nil` 이다.
    var stoppedAtEpoch: Double? = nil
    /// 자격 읽기 실패의 종류. 발행본의 원시 값 그대로이고, 표시 문구는 아는 값만 옮긴다.
    var failureKind: String? = nil
    /// 실패한 계정의 다음 시도 시각.
    var nextAttemptAtEpoch: Double? = nil
}

/// 행의 `five_hour_limit.state` — 계정에 5시간 한도가 있는지의 판정. `unknown` 은 발행기가 아직 판정하지 못했다는
/// 알려진 상태이고, 읽지 못한 값(`nil`)과 섞지 않는다.
enum FiveHourLimitReading: String, Equatable, Sendable {
    case unlimited
    case limited
    case unknown
}

/// 계정 하나의 사용량.
struct AccountUsage: Equatable, Sendable {
    let id: String
    let fiveHour: WindowReading
    let sevenDay: WindowReading
    let exhaustedUntilEpoch: Double?
    /// 판독하되 어떤 판정에도 쓰지 않는다 — 값 영역이 아직 정해지지 않았다.
    let status: String?
    /// 대여 결정. 행에 없거나 읽을 수 없으면 `nil` 이고, `nil` 은 닫힘이다.
    var lending: LendingReading? = nil
    /// 5시간 한도의 판정. 행에 없거나 읽을 수 없으면 `nil` 이다.
    var fiveHourLimit: FiveHourLimitReading? = nil
    /// 사용량 수집의 마지막 결과. 행에 없거나 읽을 수 없으면 `nil` 이다.
    var collection: CollectionReading? = nil

    /// 5시간 한도가 없는 계정이다. 판정이 정확히 `unlimited` 일 때만 참이고, `limited`·`unknown`·`nil` 은 모두
    /// 거짓이라 5시간 창을 보인다.
    var fiveHourUnlimited: Bool { fiveHourLimit == .unlimited }

    static func unknown(id: String, reason: UsageUnknownReason) -> AccountUsage {
        AccountUsage(id: id, fiveHour: .unknown(reason), sevenDay: .unknown(reason),
                     exhaustedUntilEpoch: nil, status: nil)
    }
}

/// 파일 한 번 판독의 결과.
struct UsageSnapshot: Equatable, Sendable {
    /// 파일 전체가 쓸 수 없으면 그 이유. `nil` 이면 봉투는 유효하고 판정은 창 단위다.
    let fileFailure: UsageUnknownReason?
    /// 파일에 실린 계정. 파일 전체가 무효면 비어 있다.
    let accounts: [String: AccountUsage]

    static func unusable(_ reason: UsageUnknownReason) -> UsageSnapshot {
        UsageSnapshot(fileFailure: reason, accounts: [:])
    }

    /// 계정 하나의 사용량. 파일이 무효거나 계정이 없으면 두 창 모두 unknown 이다.
    func usage(for id: String) -> AccountUsage {
        if let fileFailure { return .unknown(id: id, reason: fileFailure) }
        return accounts[id] ?? .unknown(id: id, reason: .accountAbsent)
    }

    /// 파일이 실은 계정 id. 계정 집합의 한쪽 원천이다.
    var accountIDs: Set<String> { Set(accounts.keys) }
}

struct UsageSnapshotReader: Sendable {
    static let schema = "cc-lane-usage v1"
    /// 출처별 창 TTL(초). 계약이 정한 것은 `oauth-usage` 하나뿐이고, 여기 없는 출처는 unknown 이다.
    static let sourceTTL: [String: Double] = ["oauth-usage": 1800]
    /// 파일 신선도 배수 — `publish_interval_s` 의 이 배수를 넘으면 낡았다.
    static let staleMultiplier: Double = 3

    /// 판독할 파일. 환경이 경로를 주지 못하면 `nil` 이고 그때 판독은 전부 unknown 이다.
    let path: URL?

    init(path: URL?) {
        self.path = path
    }

    /// `${XDG_STATE_HOME:-$HOME/.local/state}/cc-lane/usage.json`.
    ///
    /// 셸의 `:-` 와 같이 **비어 있지 않을 때만** `XDG_STATE_HOME` 을 쓴다 — 빈 문자열을 경로로
    /// 받으면 현재 디렉터리 아래 `cc-lane/usage.json` 을 읽게 된다.
    static func defaultPath(environment: [String: String]) -> URL? {
        let base: URL
        if let xdg = environment["XDG_STATE_HOME"], !xdg.isEmpty {
            base = URL(fileURLWithPath: xdg, isDirectory: true)
        } else if let home = environment["HOME"], !home.isEmpty {
            base = URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent(".local", isDirectory: true)
                .appendingPathComponent("state", isDirectory: true)
        } else {
            return nil
        }
        return base.appendingPathComponent("cc-lane", isDirectory: true)
            .appendingPathComponent("usage.json")
    }

    func read(now: Date) -> UsageSnapshot {
        guard let path else { return .unusable(.pathUnresolved) }
        let data: Data
        do {
            data = try Data(contentsOf: path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .unusable(.fileMissing)
        } catch {
            return .unusable(.readFailed)
        }
        return Self.decode(data, now: now)
    }

    /// 바이트에서 판독 결과로. I/O 가 없어 픽스처로 그대로 시험된다.
    static func decode(_ data: Data, now: Date) -> UsageSnapshot {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .unusable(.parseFailed)
        }
        guard let schema = root["schema"] as? String, schema == Self.schema else {
            return .unusable(.schemaMismatch)
        }
        guard let writtenAt = number(root["written_at_epoch"]),
              let interval = number(root["publish_interval_s"]), interval > 0 else {
            return .unusable(.envelopeMalformed)
        }
        let nowEpoch = now.timeIntervalSince1970
        if nowEpoch - writtenAt > Self.staleMultiplier * interval {
            return .unusable(.fileStale)
        }
        guard let rawAccounts = root["accounts"] as? [Any] else {
            return .unusable(.envelopeMalformed)
        }
        var accounts: [String: AccountUsage] = [:]
        for case let raw as [String: Any] in rawAccounts {
            guard let id = raw["id"] as? String, !id.isEmpty else { continue }
            let windows = raw["windows"] as? [String: Any]
            accounts[id] = AccountUsage(
                id: id,
                fiveHour: window(windows?["five_hour"], nowEpoch: nowEpoch),
                sevenDay: window(windows?["seven_day"], nowEpoch: nowEpoch),
                exhaustedUntilEpoch: number(raw["exhausted_until_epoch"]),
                status: raw["status"] as? String,
                lending: lending(raw["lending"]),
                fiveHourLimit: fiveHourLimit(raw["five_hour_limit"]),
                collection: collection(raw["collection"]))
        }
        return UsageSnapshot(fileFailure: nil, accounts: accounts)
    }

    /// 행의 `collection` 객체. 객체가 아니거나 `state` 가 닫힌 목록 밖이면 수집 결과가 없는 것으로 읽는다.
    static func collection(_ value: Any?) -> CollectionReading? {
        guard let object = value as? [String: Any],
              let raw = object["state"] as? String, let state = CollectionReading.State(rawValue: raw)
        else { return nil }
        return CollectionReading(
            state: state,
            reason: object["reason"] as? String,
            attemptedAtEpoch: number(object["attempted_at_epoch"]),
            succeededAtEpoch: number(object["succeeded_at_epoch"]),
            stoppedAtEpoch: number(object["stopped_at_epoch"]).flatMap { $0 == $0.rounded() ? $0 : nil },
            failureKind: object["failure_kind"] as? String,
            nextAttemptAtEpoch: number(object["next_attempt_at_epoch"]))
    }

    /// 행의 `five_hour_limit` 객체. 객체가 아니거나 `state` 가 닫힌 목록 밖이면 `nil` 이다 — 모르는 값을 한도
    /// 없음으로 읽으면 한도가 있는 계정의 5시간 창을 숨기고, 판정 전으로 읽으면 깨진 값을 정상으로 안내한다.
    static func fiveHourLimit(_ value: Any?) -> FiveHourLimitReading? {
        guard let object = value as? [String: Any], let state = object["state"] as? String else { return nil }
        return FiveHourLimitReading(rawValue: state)
    }

    /// 행의 `lending` 객체. 객체가 아니거나 `state` 가 `open`·`closed` 밖이면 결정이 없는 것으로 읽는다.
    static func lending(_ value: Any?) -> LendingReading? {
        guard let object = value as? [String: Any],
              let raw = object["state"] as? String, let state = LendingReading.State(rawValue: raw)
        else { return nil }
        return LendingReading(
            state: state,
            reason: object["reason"] as? String,
            mode: object["mode"] as? String,
            untilEpoch: number(object["until_epoch"]),
            pWaived: bool(object["p_waived"]),
            evaluatedAtEpoch: number(object["evaluated_at_epoch"]),
            resetsAtEpoch: number(object["resets_at_epoch"]),
            keepBp: number(object["keep_bp"]),
            ceilingBp: number(object["ceiling_bp"]),
            lendableBp: number(object["lendable_bp"]),
            rateBpPerHour: number(object["rate_bp_per_h"]),
            rateSource: object["rate_source"] as? String,
            pBp: number(object["p_bp"]),
            mBp: number(object["m_bp"]),
            netArmed: bool(object["net_armed"]),
            donorReady: bool(object["donor_ready"]),
            lentLive: number(object["lent_live"]),
            tripUntilEpoch: number(object["trip_until_epoch"]))
    }

    /// 창 하나의 판정. 순서가 계약이다 — 리셋이 지났다는 사실은 창이 낡았어도 알려진 사실이므로
    /// TTL 보다 먼저 본다.
    static func window(_ value: Any?, nowEpoch: Double) -> WindowReading {
        guard let value, !(value is NSNull) else { return .unknown(.windowAbsent) }
        guard let window = value as? [String: Any],
              let utilization = number(window["utilization"]) else {
            return .unknown(.windowMalformed)
        }
        let resetsAt = number(window["resets_at_epoch"])
        if let resetsAt, nowEpoch >= resetsAt {
            return .resetElapsed
        }
        guard let source = window["source"] as? String, let ttl = sourceTTL[source] else {
            return .unknown(.sourceWithoutTTL)
        }
        guard let observedAt = number(window["observed_at_epoch"]) else {
            return .unknown(.windowMalformed)
        }
        if nowEpoch - observedAt > ttl {
            return .unknown(.windowStale)
        }
        return .known(utilization: utilization, resetsAtEpoch: resetsAt)
    }

    /// JSON 숫자. 불리언이 `NSNumber` 로 들어와 숫자로 읽히는 것을 막는다.
    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    /// JSON 불리언. 숫자 0·1 은 불리언으로 읽지 않는다.
    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}
