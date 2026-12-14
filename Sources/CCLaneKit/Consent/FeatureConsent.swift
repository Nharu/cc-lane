import Foundation

/// 고지 하나에 대한 동의 기록.
package struct ConsentRecord: Equatable, Sendable {
    package let version: Int64
    /// 동의한 UTC 시각(ISO 8601).
    package let acceptedAt: String
}

/// 정책 설정 파일의 최상위 `consent` 객체 코덱.
///
/// 형태는 고지 id 마다 `{"version": <판>, "acceptedAt": "<UTC ISO 8601>"}` 이다. 기록된 판이 고지의 현재 판
/// 이상일 때만 동의가 있다. `consent` 나 항목이 객체가 아니거나 `version` 이 정수가 아니거나 `acceptedAt` 이
/// 문자열이 아니면 동의 없음으로 읽는다.
///
/// 쓰기는 디스크에서 새로 읽은 문서에서 `consent.<id>` 하나만 바꾸고 나머지 키를 모두 보존해 원자적으로
/// 되쓴다.
package struct FeatureConsent: Sendable {
    package let file: URL

    static let key = "consent"
    static let versionKey = "version"
    static let acceptedAtKey = "acceptedAt"

    package init(file: URL) {
        self.file = file
    }

    /// 매번 디스크에서 새로 읽는다. 읽지 못하면 동의 없음이다.
    package func hasCurrent(_ id: RiskNoticeID) -> Bool {
        guard let data = try? StoreIO.readData(at: file),
              let root = PolicyConfigFileIO.parsedRoot(data)
        else { return false }
        return Self.hasCurrent(id, in: root)
    }

    static func record(_ id: RiskNoticeID, in root: JSONObject) -> ConsentRecord? {
        guard case .present(.object(let consent)) = root.get(key),
              case .present(.object(let entry)) = consent.get(id.rawValue),
              case .present(.number(let number)) = entry.get(versionKey),
              let version = number.int64Value,
              case .present(.string(let acceptedAt)) = entry.get(acceptedAtKey)
        else { return nil }
        return ConsentRecord(version: version, acceptedAt: acceptedAt.value)
    }

    static func hasCurrent(_ id: RiskNoticeID, in root: JSONObject) -> Bool {
        guard let record = record(id, in: root) else { return false }
        return record.version >= RiskNotices.notice(id).version
    }

    /// 고지의 현재 판으로 동의를 기록한다. 파일이 없으면 만든다.
    package func record(_ id: RiskNoticeID, at date: Date) throws(FeatureConfigError) {
        var root = try PolicyConfigFileIO.readRoot(file)
        try Self.record(id, at: date, in: &root)
        try PolicyConfigFileIO.write(root, to: file)
    }

    /// 루트 문서에 동의를 기록한다. 스위치와 한 번의 쓰기로 묶을 때 쓴다. `consent` 나 항목이 객체가 아니면
    /// 문서를 바꾸지 않고 던진다.
    static func record(_ id: RiskNoticeID, at date: Date, in root: inout JSONObject) throws(FeatureConfigError) {
        var consent = JSONObject()
        switch root.get(key) {
        case .absent: break
        case .present(.object(let current)): consent = current
        case .present: throw .notAnObject(key)
        }
        var entry = JSONObject()
        switch consent.get(id.rawValue) {
        case .absent: break
        case .present(.object(let current)): entry = current
        case .present: throw .notAnObject("\(key).\(id.rawValue)")
        }
        entry.set(versionKey, .mint(RiskNotices.notice(id).version))
        entry.set(acceptedAtKey, .mint(timestamp(date)))
        consent.set(id.rawValue, .object(entry))
        root.set(key, .object(consent))
    }

    /// 동의 시각의 UTC ISO 8601 문자열.
    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }
}
