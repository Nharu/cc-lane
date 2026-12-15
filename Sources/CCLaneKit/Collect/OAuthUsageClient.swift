import Foundation

// 계정별 사용량 주소 클라이언트. 액세스 토큰으로 사용량을 한 번 GET 하고 두 창(5시간·주간)만 읽는다.
// 세션은 로그인 판정의 profile 원격 확인과 같은 꼴이다 — 임시 세션, 쿠키·캐시·자격 저장소 없음,
// 리디렉션 따르지 않음, 시간 상한 10초. 응답 본문은 해석만 하고 저장하거나 로그에 남기지 않는다.

/// 수집기가 HTTP 를 보내는 이음매. 시험은 이 형의 대역으로 URL 로딩을 대신한다.
protocol OAuthHTTPTransport: Sendable {
    func send(_ request: URLRequest) async -> OAuthHTTPReply
}

/// 전송 한 번의 결과. 본문은 해석하는 쪽만 읽는다.
enum OAuthHTTPReply: Sendable {
    case response(status: Int, retryAfter: String?, body: Data)
    /// 응답 본문이 ``OAuthURLSessionTransport/bodyLimit`` 를 넘었다. 넘는 바이트는 읽지 않았고, 본문은 해석하지 않는다.
    case oversizedBody(status: Int)
    /// 연결·시간 초과·취소 등 응답을 받지 못한 모든 경우.
    case transportFailed
}

/// 프로덕션 전송 계층. 세션 구성과 리디렉션·인증 요구 처리는 profile 원격 확인의 것을 그대로 쓴다.
struct OAuthURLSessionTransport: OAuthHTTPTransport {
    static let timeout: Duration = .seconds(10)
    /// 응답 본문을 읽는 상한(64 KiB). 이보다 길면 더 읽지 않는다.
    static let bodyLimit = 65_536

    private let session: URLSession
    private let delegate: OAuthURLSessionDelegate

    init(timeout: Duration = Self.timeout) {
        let delegate = OAuthURLSessionDelegate()
        self.delegate = delegate
        self.session = URLSession(configuration: LoginHTTPSProbe.makeConfiguration(timeout: timeout),
                                  delegate: delegate, delegateQueue: nil)
    }

    func send(_ request: URLRequest) async -> OAuthHTTPReply {
        do {
            let (stream, response) = try await session.bytes(for: request, delegate: delegate)
            guard let http = response as? HTTPURLResponse else {
                stream.task.cancel()
                return .transportFailed
            }
            var body = Data()
            for try await byte in stream {
                guard body.count < Self.bodyLimit else {
                    stream.task.cancel()
                    return .oversizedBody(status: http.statusCode)
                }
                body.append(byte)
            }
            return .response(status: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                             body: body)
        } catch {
            return .transportFailed
        }
    }
}

private final class OAuthURLSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        LoginHTTPSProbe.redirectDecision()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        (LoginHTTPSProbe.challengeDisposition(method: challenge.protectionSpace.authenticationMethod), nil)
    }
}

/// 사용량 창 하나. `utilization` 은 백분율을 100 으로 나눈 분율이다.
struct OAuthUsageWindow: Sendable, Equatable {
    let utilization: Double
    let resetsAtEpoch: Int64?
}

/// 성공한 응답의 두 창. 응답이 그 창을 `null` 로 주었거나 키가 없으면 `nil` 이다.
struct OAuthUsageObservation: Sendable, Equatable {
    let fiveHour: OAuthUsageWindow?
    let sevenDay: OAuthUsageWindow?
    /// 응답을 받은 시각(epoch 초).
    let observedAtEpoch: Int64
}

/// 조회 한 번의 결과.
enum OAuthUsageResult: Sendable, Equatable {
    case success(OAuthUsageObservation)
    /// `retryAfterSeconds` 는 429 의 `Retry-After` 를 읽을 수 있었을 때만 있다.
    case failure(UsageCollectionReason, retryAfterSeconds: Int64?)
}

struct OAuthUsageClient: Sendable {
    static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let betaHeader = "oauth-2025-04-20"

    let transport: any OAuthHTTPTransport
    /// 응답을 받은 시각을 찍는 시계.
    let now: @Sendable () -> Date

    init(transport: any OAuthHTTPTransport, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport
        self.now = now
    }

    /// 머리글은 정확히 셋이고 본문은 없다.
    static func makeRequest(_ bearer: LoginBearerToken) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue(bearer.authorizationHeaderValue, forHTTPHeaderField: "Authorization")
        request.setValue(betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    func fetch(_ bearer: LoginBearerToken) async -> OAuthUsageResult {
        let reply = await transport.send(Self.makeRequest(bearer))
        return Self.classify(reply, receivedAt: now())
    }

    /// 상태 코드로 결과를 가른다. 200 만 본문을 해석한다.
    static func classify(_ reply: OAuthHTTPReply, receivedAt: Date) -> OAuthUsageResult {
        let status: Int, retryAfter: String?, body: Data
        switch reply {
        case .transportFailed:
            return .failure(.networkError, retryAfterSeconds: nil)
        case .oversizedBody:
            // 상한을 넘은 본문은 상태 코드와 상관없이 해석하지 않는다.
            return .failure(.parseError, retryAfterSeconds: nil)
        case .response(let code, let header, let data):
            (status, retryAfter, body) = (code, header, data)
        }
        if status == 200 {
            guard let observation = parse(body, observedAtEpoch: epochSeconds(receivedAt)) else {
                return .failure(.parseError, retryAfterSeconds: nil)
            }
            return .success(observation)
        }
        if status == 401 || status == 403 { return .failure(.unauthorized, retryAfterSeconds: nil) }
        if status == 429 { return .failure(.rateLimited, retryAfterSeconds: retryAfterSeconds(retryAfter)) }
        return .failure(.httpError, retryAfterSeconds: nil)
    }

    /// `Retry-After` 의 초 값. 음이 아닌 정수가 아니면(HTTP 날짜 꼴 포함) 읽지 않는다.
    static func retryAfterSeconds(_ value: String?) -> Int64? {
        guard let text = value?.trimmingCharacters(in: .whitespaces), !text.isEmpty,
              text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int64(text)
    }

    /// 응답 본문을 두 창으로 읽는다. 최상위가 객체가 아니거나, 두 창 키가 모두 없거나, 창이 객체도 `null` 도
    /// 아니거나, 창 안의 값 모양이 어긋나면 `nil`.
    static func parse(_ body: Data, observedAtEpoch: Int64) -> OAuthUsageObservation? {
        guard let top = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        guard top["five_hour"] != nil || top["seven_day"] != nil else { return nil }
        guard let fiveHour = window(top["five_hour"]), let sevenDay = window(top["seven_day"]) else { return nil }
        return OAuthUsageObservation(fiveHour: fiveHour, sevenDay: sevenDay,
                                     observedAtEpoch: observedAtEpoch)
    }

    /// 창 하나. 키가 없거나 `null` 이면 값이 없는 창(`.some(nil)`), 모양이 어긋나면 `nil`.
    private static func window(_ value: Any?) -> OAuthUsageWindow?? {
        guard let value, !(value is NSNull) else { return .some(nil) }
        guard let object = value as? [String: Any],
              let number = object["utilization"] as? NSNumber, !isBoolean(number) else { return nil }
        let percent = number.doubleValue
        guard percent.isFinite, percent >= 0 else { return nil }
        var resetsAt: Int64?
        if let raw = object["resets_at"], !(raw is NSNull) {
            guard let text = raw as? String, let epoch = isoEpochSeconds(text) else { return nil }
            resetsAt = epoch
        }
        return .some(OAuthUsageWindow(utilization: percent / 100, resetsAtEpoch: resetsAt))
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// ISO 8601 시각을 epoch 초로. 소수 초는 떼고 읽는다(자릿수가 응답마다 다르다).
    static func isoEpochSeconds(_ text: String) -> Int64? {
        var trimmed = text
        if let dot = trimmed.firstIndex(of: ".") {
            var end = trimmed.index(after: dot)
            while end < trimmed.endIndex, trimmed[end].isASCII, trimmed[end].isNumber {
                end = trimmed.index(after: end)
            }
            guard end > trimmed.index(after: dot) else { return nil }
            trimmed.removeSubrange(dot..<end)
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: trimmed) else { return nil }
        return epochSeconds(date)
    }

    static func epochSeconds(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970.rounded(.down))
    }
}
