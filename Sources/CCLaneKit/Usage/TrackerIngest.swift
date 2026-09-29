import Foundation

/// 트래커 판독의 상태. `ok` 가 아니면 살아 있는 행이 없다.
///
/// 네 실패를 두 이름으로 가른다. 부재(plist 없음, `profiles_v3` 를 꺼낼 수 없음)와 낡음(행은 읽히는데
/// 살아 있는 것이 없고 plist 자신도 오래됐다)은 `unavailable` — 트래커가 정당하게 돌지 않는 것이다.
/// 모양 변화(숫자 행 0)와 해독 결함(plist 는 방금 갱신됐는데 모든 행이 생존 판정에 떨어진다)은
/// `parseError` — 트래커는 도는데 우리가 읽지 못하는 것이고, 그것은 우리 결함이므로 결함처럼 보여야
/// 한다.
enum TrackerStatus: String, Sendable {
    case ok
    case unavailable
    case parseError = "parse-error"
}

/// 트래커 행 하나의 창 하나. 시각은 모두 유닉스 epoch 초이며 Cocoa 오프셋이 이미 적용돼 있다.
struct TrackerWindow: Equatable, Sendable {
    /// 퍼센트를 100 으로 나눈 분율. 클램프하지 않는다.
    let utilization: Decimal
    let resetsAtEpoch: Double?
}

/// 살아 있는 트래커 행 하나. 허용 목록의 필드만 남기고, 조직은 해시로만 든다.
struct TrackerRow: Equatable, Sendable {
    let orgHash: OrgHash?
    /// 세션(5시간) 창. 트래커가 세션 퍼센트를 숫자로 싣지 않았으면 없다.
    let session: TrackerWindow?
    /// 주간 창. 숫자 주간 퍼센트가 행의 존재 조건이므로 언제나 있다.
    let weekly: TrackerWindow
    let lastUpdatedEpoch: Double
}

struct TrackerReading: Equatable, Sendable {
    let status: TrackerStatus
    /// `status == .ok` 일 때만 비어 있지 않다. plist 안의 순서를 따른다.
    let rows: [TrackerRow]

    static let unavailable = TrackerReading(status: .unavailable, rows: [])
    static let parseError = TrackerReading(status: .parseError, rows: [])
}

/// 서드파티 사용량 트래커 plist 의 판독.
///
/// 이 기기에서 트래커 plist 를 파싱하는 구성요소는 이것 하나다. 절차는 `plutil -extract profiles_v3
/// raw` → base64 디코드 → 프로필 행 파싱과 같은 값을 낸다 — `profiles_v3` 가 데이터면 그 바이트를,
/// 문자열이면 base64 로 디코드한 바이트를 JSON 으로 읽는다. 배열이면 원소를, 객체면 값들을 행으로
/// 보고, `claudeUsage.weeklyPercentage` 가 숫자인 행만 남긴다.
///
/// 트래커의 시각은 2001-01-01 기준 초다. **오프셋을 모든 비교보다 먼저 적용한다** — 빠뜨리면 모든
/// 행이 약 31년 낡아 보이고, 해독 결함이 `unavailable` 로 찍혀 결함이 아닌 것처럼 보인다.
struct TrackerIngest: Sendable {
    let plist: URL

    /// 창이 살아 있다고 보는 최대 경과 초. 사용량 파일의 `tracker` 출처 TTL 과 같은 값이다.
    static let staleSeconds: Double = 1800
    /// 트래커 시각(2001-01-01 기준)을 유닉스 epoch 로 옮기는 오프셋.
    static let cocoaEpochOffset: Double = 978_307_200
    static let profilesKey = "profiles_v3"

    func read(now: Date) -> TrackerReading {
        let data: Data
        do {
            guard let read = try StoreIO.readData(at: plist) else { return .unavailable }
            data = read
        } catch {
            return .unavailable
        }
        guard let payload = Self.extractProfiles(data) else { return .unavailable }
        let rows = Self.rows(payload)
        if rows.isEmpty { return .parseError }
        let nowEpoch = now.timeIntervalSince1970
        let alive = rows.filter { nowEpoch - $0.lastUpdatedEpoch <= Self.staleSeconds }
        if alive.isEmpty {
            let age = nowEpoch - (Self.modificationEpoch(plist) ?? 0)
            return age <= Self.staleSeconds ? .parseError : .unavailable
        }
        return TrackerReading(status: .ok, rows: alive)
    }

    /// `plutil -extract profiles_v3 raw` 다음 base64 디코드와 같은 바이트. 꺼낼 수 없으면 `nil`.
    ///
    /// plist 가 아니거나 키가 없거나 값이 컨테이너면 `plutil` 이 실패하는 자리이므로 `nil` 이다. 디코드가
    /// 실패한 문자열은 빈 바이트가 된다 — 그 뒤의 행 파싱이 0행을 내고 `parseError` 로 간다.
    static func extractProfiles(_ data: Data) -> Data? {
        guard let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let value = root[profilesKey]
        else { return nil }
        switch value {
        case let bytes as Data:
            return bytes
        case let text as String:
            return Data(base64Encoded: text, options: .ignoreUnknownCharacters) ?? Data()
        case is [Any], is [String: Any]:
            return nil
        default:
            return Data()
        }
    }

    /// 숫자 주간 퍼센트를 가진 행. 생존 판정은 하지 않는다 — 판정 전 행 수가 모양 변화를 가른다.
    ///
    /// `lastUpdated` 가 숫자가 아닌 행도 여기서는 남기되 생존 판정에서 반드시 떨어지도록
    /// `-infinity` 로 둔다. 그런 행만 있는 파일은 모양 변화가 아니라 생존 실패다.
    static func rows(_ payload: Data) -> [TrackerRow] {
        guard let root = try? CanonJSON.parse(payload) else { return [] }
        let items: [JSONValue]
        switch root {
        case .array(let values): items = values
        case .object(let object): items = object.entries.map(\.value)
        default: return []
        }
        return items.compactMap(row)
    }

    private static func row(_ item: JSONValue) -> TrackerRow? {
        guard case .object(let profile) = item,
              case .present(.object(let usage)) = profile.get("claudeUsage"),
              let weeklyPercent = decimal(usage.get("weeklyPercentage"))
        else { return nil }
        let orgHash: OrgHash?
        if case .present(.string(let organization)) = profile.get("organizationId"), !organization.value.isEmpty {
            orgHash = OrgHash(organizationUUID: organization.value)
        } else {
            orgHash = nil
        }
        let session = decimal(usage.get("sessionPercentage")).map {
            TrackerWindow(utilization: fraction($0), resetsAtEpoch: epoch(usage.get("sessionResetTime")))
        }
        return TrackerRow(
            orgHash: orgHash,
            session: session,
            weekly: TrackerWindow(utilization: fraction(weeklyPercent),
                                  resetsAtEpoch: epoch(usage.get("weeklyResetTime"))),
            lastUpdatedEpoch: epoch(usage.get("lastUpdated")) ?? -.infinity)
    }

    /// 퍼센트 → 분율. 원 숫자 토큰에서 십진으로 나누므로 부동소수 표기가 흔들리지 않는다.
    private static func fraction(_ percent: Decimal) -> Decimal { percent / 100 }

    /// 숫자 토큰을 십진으로. 숫자가 아니면 `nil`.
    private static func decimal(_ slot: Slot) -> Decimal? {
        guard case .present(.number(let number)) = slot else { return nil }
        let token: String
        if let raw = number.rawTokenBytes {
            token = String(decoding: raw, as: UTF8.self)
        } else if let minted = number.mintedInt64 {
            token = String(minted)
        } else {
            return nil
        }
        return Decimal(string: token, locale: Locale(identifier: "en_US_POSIX"))
    }

    /// 트래커 시각을 유닉스 epoch 초로. 숫자가 아니면 `nil`.
    private static func epoch(_ slot: Slot) -> Double? {
        guard case .present(.number(let number)) = slot,
              let value = number.doubleValue, value.isFinite
        else { return nil }
        return value + cocoaEpochOffset
    }

    private static func modificationEpoch(_ url: URL) -> Double? {
        guard let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        else { return nil }
        return date.timeIntervalSince1970
    }
}
