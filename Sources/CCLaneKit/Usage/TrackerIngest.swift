import Darwin
import Foundation

/// 트래커 판독의 상태. `ok` 가 아니면 살아 있는 행이 없다.
///
/// 네 실패를 두 이름으로 가른다. 부재(plist 없음, `profiles_v3` 키 없음)와 낡음(행은 읽히는데
/// 살아 있는 것이 없고 plist 자신도 오래됐다)은 `unavailable` — 트래커가 정당하게 돌지 않는 것이다.
/// 모양 변화(수용된 행 0, 불량 원소, 읽을 수 없는 페이로드)와 해독 결함(plist 는 방금 갱신됐는데 모든
/// 행이 생존 판정에 떨어진다)은 `parseError` — 트래커는 도는데 우리가 읽지 못하는 것이고, 그것은
/// 우리 결함이므로 결함처럼 보여야 한다.
enum TrackerStatus: String, Sendable {
    case ok
    case unavailable
    case parseError = "parse-error"
}

/// 살아 있는 트래커 행 하나. 트래커가 적은 원시 값을 그대로 들고, 조직은 해시로만 든다.
///
/// 퍼센트와 Cocoa 시각(2001-01-01 기준 초)은 JSON 숫자 토큰이면 그 `Double` 이고, 숫자가 아니면 `nil`
/// 이다. 유한성으로 거르지 않는다 — 넘치는 토큰은 무한대로, 밑넘치는 토큰은 0 으로 실린다. 분율과
/// 유닉스 시각으로의 파생은 창을 만들 때 한 번만 한다.
struct TrackerRow: Equatable, Sendable {
    let orgHash: OrgHash?
    /// 숫자 주간 퍼센트가 행의 수용 조건이므로 수용된 행에서는 언제나 있다.
    let weeklyPercentRaw: Double?
    let sessionPercentRaw: Double?
    let weeklyResetCocoa: Double?
    let sessionResetCocoa: Double?
    let lastUpdatedCocoa: Double?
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
/// 이 기기에서 트래커 plist 를 파싱하는 구성요소는 이것 하나다. `fleet.sh` 의 트래커 판독과 같은 상태
/// 라벨과 같은 살아 있는 행 집합을 낸다 — `profiles_v3` 가 데이터면 그 바이트를, 문자열이면 base64 로
/// 푼 바이트를 JSON 으로 읽고, 배열이면 원소를, 객체면 값들을 행으로 본다.
///
/// 트래커의 시각은 2001-01-01 기준 초다. **오프셋을 생존 비교보다 먼저 `lastUpdated` 에 더한다** —
/// 빠뜨리면 모든 행이 약 31년 낡아 보이고, 해독 결함이 `unavailable` 로 찍혀 결함이 아닌 것처럼 보인다.
struct TrackerIngest: Sendable {
    let plist: URL

    /// 창이 살아 있다고 보는 최대 경과 초. 사용량 파일의 `tracker` 출처 TTL 과 같은 값이다.
    static let staleSeconds: Double = 1800
    /// 트래커 시각(2001-01-01 기준)을 유닉스 epoch 로 옮기는 오프셋.
    static let cocoaEpochOffset: Double = 978_307_200
    static let profilesKey = "profiles_v3"

    /// 한 번 판독한다. `nowSeconds` 는 호출자가 초 단위로 내린 시각이다 — 생존 판정과 mtime 나이가
    /// 같은 정수 시계를 쓴다.
    func read(nowSeconds: Int64) -> TrackerReading {
        let data: Data
        switch BoundedFileRead.read(plist, limit: BoundedFileRead.trackerPlistLimit) {
        case .unavailable: return .unavailable
        case .oversize: return .parseError
        case .contents(let contents): data = contents
        }
        let payload: Data
        switch Self.extractProfiles(data) {
        case .unavailable: return .unavailable
        case .parseError: return .parseError
        case .payload(let bytes): payload = bytes
        }
        guard let rows = Self.rows(payload), !rows.isEmpty else { return .parseError }
        let now = Double(nowSeconds)
        let alive = rows.filter { row in
            guard let lastUpdated = row.lastUpdatedCocoa else { return false }
            return now - (lastUpdated + Self.cocoaEpochOffset) <= Self.staleSeconds
        }
        if alive.isEmpty {
            let age = nowSeconds - (Self.modificationSeconds(plist) ?? 0)
            return Double(age) <= Self.staleSeconds ? .parseError : .unavailable
        }
        return TrackerReading(status: .ok, rows: alive)
    }

    enum Extraction: Equatable {
        case unavailable
        case parseError
        case payload(Data)
    }

    /// plist 바이트에서 `profiles_v3` 의 페이로드 바이트로.
    ///
    /// plist 가 아니거나 뿌리가 사전이 아니거나 키가 없으면 `unavailable` 이다. 값이 데이터면 그 바이트,
    /// 문자열이면 base64 로 푼 바이트다. 풀리지 않는 문자열과 그 밖의 모든 plist 형(정수·실수·불리언·
    /// 날짜·사전·배열)은 `parseError` 다 — `fleet.sh` 는 그런 값을 `plutil -extract … raw` 로 꺼낸 텍스트를
    /// base64 로 풀려다 행 0개에 이르므로 `parse-error` 를 낸다.
    static func extractProfiles(_ data: Data) -> Extraction {
        guard let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let value = root[profilesKey]
        else { return .unavailable }
        if let bytes = value as? Data { return .payload(bytes) }
        if let text = value as? String {
            guard let decoded = Data(base64Encoded: text, options: .ignoreUnknownCharacters) else {
                return .parseError
            }
            return .payload(decoded)
        }
        return .parseError
    }

    /// 페이로드에서 수용된 행(생존 판정 전). 페이로드 전체가 결함이면 `nil` 이다.
    ///
    /// 원소가 `null` 이거나, 객체인데 `claudeUsage` 가 없거나 `null` 이거나, `claudeUsage` 의
    /// `weeklyPercentage` 가 숫자가 아니면 그 원소만 건너뛴다. 원소가 그 밖의 값(숫자·문자열·불리언·
    /// 배열)이거나 `claudeUsage` 가 객체도 `null` 도 아니면 페이로드 전체가 결함이다 — `fleet.sh` 의 행
    /// 필터가 그런 원소에서 실패해 유효한 행까지 잃기 때문이다.
    static func rows(_ payload: Data) -> [TrackerRow]? {
        guard let root = try? CanonJSON.parse(payload) else { return nil }
        let items: [JSONValue]
        switch root {
        case .array(let values): items = values
        case .object(let object): items = object.entries.map(\.value)
        default: items = []
        }
        var rows: [TrackerRow] = []
        for item in items {
            switch item {
            case .null:
                continue
            case .object(let profile):
                switch profile.get("claudeUsage") {
                case .absent, .present(.null):
                    continue
                case .present(.object(let usage)):
                    guard case .present(.number) = usage.get("weeklyPercentage") else { continue }
                    rows.append(row(profile: profile, usage: usage))
                case .present:
                    return nil
                }
            default:
                return nil
            }
        }
        return rows
    }

    private static func row(profile: JSONObject, usage: JSONObject) -> TrackerRow {
        let orgHash: OrgHash?
        if case .present(.string(let organization)) = profile.get("organizationId"), !organization.value.isEmpty {
            orgHash = OrgHash(organizationUUID: organization.value)
        } else {
            orgHash = nil
        }
        return TrackerRow(
            orgHash: orgHash,
            weeklyPercentRaw: number(usage.get("weeklyPercentage")),
            sessionPercentRaw: number(usage.get("sessionPercentage")),
            weeklyResetCocoa: number(usage.get("weeklyResetTime")),
            sessionResetCocoa: number(usage.get("sessionResetTime")),
            lastUpdatedCocoa: number(usage.get("lastUpdated")))
    }

    /// JSON 숫자 토큰의 `Double`. 숫자가 아니면 `nil`.
    private static func number(_ slot: Slot) -> Double? {
        guard case .present(.number(let number)) = slot else { return nil }
        return number.doubleValue
    }

    /// plist mtime 을 초 단위로 내린 값. 읽지 못하면 `nil`.
    private static func modificationSeconds(_ url: URL) -> Int64? {
        var status = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return stat(path, &status)
        }
        guard result == 0 else { return nil }
        return Int64(status.st_mtimespec.tv_sec)
    }
}
