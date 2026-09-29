import Foundation

// 원격 확인 한 번의 닫힌 결과와 그 분류. 프로토콜은 URL 을 받지 않는다 — 어디로 무엇을 보내는지는
// 프로덕션 구현이 상수로 고정한다.

enum LoginRemoteResult: Sendable, Equatable {
    case confirmed
    case unauthorized
    case forbidden
    case throttled(retryAfterSeconds: Int?)
    case redirected
    case unavailable(status: Int)
    case transport(TransportKind)
    case cancelled

    /// 상태 코드와 Retry-After 머리글 값만으로 결과를 정한다. 본문은 보지 않는다.
    static func classify(status: Int, retryAfter: String?) -> LoginRemoteResult {
        switch status {
        case 200:
            return .confirmed
        case 401:
            return .unauthorized
        case 403:
            return .forbidden
        case 429:
            return .throttled(retryAfterSeconds: retryAfterSeconds(retryAfter))
        case 300...399:
            return .redirected
        default:
            return .unavailable(status: status)
        }
    }

    /// 전송 오류 코드를 닫힌 부류로 줄인다. 원 오류 값은 싣지 않는다.
    static func classify(transport code: URLError.Code) -> LoginRemoteResult {
        switch code {
        case .cancelled:
            return .cancelled
        case .timedOut:
            return .transport(.timedOut)
        case .cannotConnectToHost:
            return .transport(.cannotConnect)
        case .networkConnectionLost:
            return .transport(.connectionLost)
        case .cannotFindHost, .dnsLookupFailed:
            return .transport(.dnsFailure)
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            return .transport(.notConnected)
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
             .clientCertificateRequired:
            return .transport(.secureConnectionFailed)
        default:
            return .transport(.other)
        }
    }

    /// 초 단위 정수만 받는다. HTTP 날짜 형식이나 음수는 값이 없는 것으로 본다.
    private static func retryAfterSeconds(_ value: String?) -> Int? {
        guard let text = value?.trimmingCharacters(in: .whitespaces), let seconds = Int(text),
              seconds >= 0 else { return nil }
        return seconds
    }
}

protocol LoginRemoteProbe: Sendable {
    func probe(_ bearer: LoginBearerToken) async -> LoginRemoteResult
}
