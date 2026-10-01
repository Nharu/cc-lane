import Foundation

/// `usage.json` 의 봉투 확인.
///
/// `register` 는 이 등록이 띄운 실행이 쓴 파일인지를, `status` 는 판독기가 그 파일을 신선하다고 볼지를
/// 같은 술어로 본다. 다른 것은 신선도 규칙뿐이다.
package enum UsageEnvelopeCheck {
    /// `status` 의 낡음 배수. 앱 판독기와 라우터가 쓰는 배수의 세 번째 사본이며, 시험이 앱 판독기의
    /// 값과 같게 고정한다.
    package static let statusStaleMultiplier: Int64 = 3

    package enum Mode: Equatable, Sendable {
        /// 등록 직후. 이 등록을 시작한 시각 뒤에 한 주기 안에 쓰였어야 한다.
        case register(notBefore: Int64)
        /// 판독기의 규칙. 주기의 세 배 안에 쓰였어야 한다.
        case status
    }

    package enum Failure: Equatable, Sendable {
        case missing(errno: Int32)
        case notRegularFile
        case ownerMismatch(actual: uid_t, expected: uid_t)
        case modeMismatch(actual: mode_t)
        case unreadable
        case notJSONObject
        case schemaMismatch(String?)
        case intervalMismatch(actual: Int64?, expected: Int64)
        case writtenAtMissing
        case writtenBeforeRegistration(writtenAt: Int64, notBefore: Int64)
        case writtenInFuture(writtenAt: Int64, now: Int64)
        case stale(age: Int64, limit: Int64)
        case accountsNotArray

        /// 신선도 실패인가. `status` 가 「파일 낡음」과 「봉투 틀림」을 가른다.
        package var isStale: Bool {
            switch self {
            case .stale, .writtenBeforeRegistration: return true
            default: return false
            }
        }

        /// 사람이 읽을 한 줄.
        package var message: String {
            switch self {
            case .missing(let errno): return "사용량 파일을 찾지 못함 (errno \(errno))"
            case .notRegularFile: return "사용량 파일이 일반 파일이 아님(심볼릭 링크 포함)"
            case .ownerMismatch(let actual, let expected):
                return "사용량 파일의 소유자가 다름 (uid \(actual), 기대 \(expected))"
            case .modeMismatch(let actual):
                return "사용량 파일의 모드가 600 이 아님 (\(String(actual & 0o7777, radix: 8)))"
            case .unreadable: return "사용량 파일을 읽지 못함"
            case .notJSONObject: return "사용량 파일이 JSON 객체가 아님"
            case .schemaMismatch(let schema):
                return "schema 가 다름 (\(schema ?? "없음"), 기대 \(UsageDocument.schema))"
            case .intervalMismatch(let actual, let expected):
                return "publish_interval_s 가 다름 (\(actual.map(String.init) ?? "없음"), 기대 \(expected))"
            case .writtenAtMissing: return "written_at_epoch 가 정수가 아님"
            case .writtenBeforeRegistration(let writtenAt, let notBefore):
                return "등록 전에 쓰인 파일 (written_at_epoch \(writtenAt) < \(notBefore))"
            case .writtenInFuture(let writtenAt, let now):
                return "미래 시각에 쓰인 파일 (written_at_epoch \(writtenAt) > \(now))"
            case .stale(let age, let limit): return "파일 낡음 (\(age)초 전, 한도 \(limit)초)"
            case .accountsNotArray: return "accounts 가 배열이 아님"
            }
        }
    }

    /// 빈 배열이면 통과. 앞의 실패가 뒤의 술어를 볼 수 없게 하면 거기서 멈춘다.
    package static func check(file: URL, expectedInterval: Int64, ownerUid: uid_t, now: Int64,
                              mode: Mode) -> [Failure] {
        var info = stat()
        if lstat(file.path, &info) != 0 { return [.missing(errno: errno)] }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return [.notRegularFile] }

        var failures: [Failure] = []
        if info.st_uid != ownerUid { failures.append(.ownerMismatch(actual: info.st_uid, expected: ownerUid)) }
        if (info.st_mode & 0o7777) != 0o600 { failures.append(.modeMismatch(actual: info.st_mode)) }

        guard let data = try? StoreIO.readData(at: file) else { return failures + [.unreadable] }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else {
            return failures + [.notJSONObject]
        }

        let schema = root["schema"] as? String
        if schema != UsageDocument.schema { failures.append(.schemaMismatch(schema)) }

        let interval = integer(root["publish_interval_s"])
        if interval != expectedInterval {
            failures.append(.intervalMismatch(actual: interval, expected: expectedInterval))
        }

        if let writtenAt = integer(root["written_at_epoch"]) {
            let age = now - writtenAt
            if age < 0 {
                failures.append(.writtenInFuture(writtenAt: writtenAt, now: now))
            } else {
                switch mode {
                case .register(let notBefore):
                    if writtenAt < notBefore {
                        failures.append(.writtenBeforeRegistration(writtenAt: writtenAt, notBefore: notBefore))
                    }
                    if age > expectedInterval { failures.append(.stale(age: age, limit: expectedInterval)) }
                case .status:
                    let limit = statusStaleMultiplier * expectedInterval
                    if age > limit { failures.append(.stale(age: age, limit: limit)) }
                }
            }
        } else {
            failures.append(.writtenAtMissing)
        }

        if !(root["accounts"] is [Any]) { failures.append(.accountsNotArray) }
        return failures
    }

    /// JSON 정수만 받는다. 참·거짓과 소수는 정수가 아니다.
    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let whole = number.int64Value
        return Double(whole) == number.doubleValue ? whole : nil
    }
}
