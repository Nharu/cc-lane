import Foundation

/// 사용량 파일(`usage.json`, 스키마 `cc-lane-usage v1`)을 정책의 날것 사실로 해독한다.
///
/// 신선도는 판정하지 않는다. `written_at_epoch`·`observed_at_epoch`·`resets_at_epoch` 를 그대로 넘기고,
/// 정책이 자기에게 주어진 `now` 와 마지막 깨어남으로 규칙을 다시 적용한다. 여기서 판정해 버리면 정책은
/// 이 판독기가 쓴 시계를 믿어야 하고, 그 시계가 잠을 건넌 것인지 알 길이 없다.
///
/// 구조 규칙은 앱 판독기와 같다 — 발행 주기는 양수여야 하고, 객체가 아니거나 id 가 빈 행은 건너뛰며,
/// 같은 id 가 둘이면 뒤의 것이 이긴다. 숫자 자리에 불리언이 오면 숫자가 아니다.
struct ReservedUsageReader: Sendable {
    /// 판독 상한. 넘으면 파일 전체를 쓸 수 없는 것으로 본다.
    static let readLimit = 4 * 1024 * 1024

    let usageFile: URL

    init(usageFile: URL) {
        self.usageFile = usageFile
    }

    func read() -> UsageFileFacts {
        switch BoundedFileRead.read(usageFile, limit: Self.readLimit) {
        case .unavailable: return .unusable(.fileUnavailable)
        case .oversize: return .unusable(.fileOversize)
        case .contents(let data): return Self.decode(data)
        }
    }

    static func decode(_ data: Data) -> UsageFileFacts {
        guard case .object(let root)? = try? CanonJSON.parse(data) else { return .unusable(.parseFailed) }
        guard case .present(.string(let schema)) = root.get("schema"), schema.value == UsageRules.schema else {
            return .unusable(.schemaMismatch)
        }
        guard let writtenAt = number(root.get("written_at_epoch")),
              let interval = number(root.get("publish_interval_s")), interval > 0,
              case .present(.array(let entries)) = root.get("accounts") else {
            return .unusable(.envelopeMalformed)
        }
        var accounts: [AccountUsageFacts] = []
        for entry in entries {
            guard case .object(let row) = entry,
                  case .present(.string(let id)) = row.get("id"), !id.value.isEmpty else { continue }
            var windows: JSONObject?
            if case .present(.object(let object)) = row.get("windows") { windows = object }
            var unlimited = false
            if case .present(.object(let limit)) = row.get("five_hour_limit") {
                unlimited = string(limit.get("state")) == "unlimited"
            }
            accounts.append(AccountUsageFacts(
                id: id.value,
                configDir: string(row.get("config_dir")),
                orgHash: string(row.get("org_hash")).flatMap { $0.isEmpty ? nil : $0 },
                login: string(row.get("login")),
                status: string(row.get("status")),
                exhaustedUntilEpoch: number(row.get("exhausted_until_epoch")),
                fiveHour: window(windows?.get(UsageWindowKind.fiveHour.rawValue) ?? .absent),
                sevenDay: window(windows?.get(UsageWindowKind.sevenDay.rawValue) ?? .absent),
                fiveHourUnlimited: unlimited))
        }
        return .present(writtenAtEpoch: writtenAt, publishIntervalSeconds: interval, accounts: accounts)
    }

    /// 창 자리 하나. 없거나 null 이면 없음, 객체가 아니거나 사용률이 숫자가 아니면 깨짐이다.
    static func window(_ slot: Slot) -> WindowFacts {
        switch slot {
        case .absent, .present(.null):
            return .absent
        case .present(.object(let window)):
            guard let utilization = number(window.get("utilization")) else { return .malformed }
            return .observed(WindowObservation(utilization: utilization,
                                               resetsAtEpoch: number(window.get("resets_at_epoch")),
                                               observedAtEpoch: number(window.get("observed_at_epoch")),
                                               source: string(window.get("source"))))
        case .present:
            return .malformed
        }
    }

    /// 유한한 JSON 숫자만 숫자다.
    static func number(_ slot: Slot) -> Double? {
        guard case .present(.number(let number)) = slot, let value = number.doubleValue, value.isFinite else {
            return nil
        }
        return value
    }

    static func string(_ slot: Slot) -> String? {
        guard case .present(.string(let string)) = slot else { return nil }
        return string.value
    }
}
