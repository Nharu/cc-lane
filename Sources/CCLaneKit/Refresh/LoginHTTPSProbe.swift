import Foundation

// 프로덕션 원격 확인: 액세스 토큰으로 profile 을 한 번 GET 하고 상태 코드와 Retry-After 만 읽는다.
// CC 가 profile 을 부를 때와 같은 모양이고, 저장소·쿠키·캐시·자격 저장소를 모두 끈 세션을 쓴다.
// 본문은 순회하지 않고 받자마자 작업을 취소한다.

struct LoginHTTPSProbe: LoginRemoteProbe {
    static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/profile")!

    private let session: URLSession
    private let delegate: LoginHTTPSProbeDelegate

    init(timeout: Duration) {
        let delegate = LoginHTTPSProbeDelegate()
        self.delegate = delegate
        self.session = URLSession(configuration: Self.makeConfiguration(timeout: timeout),
                                  delegate: delegate, delegateQueue: nil)
    }

    static func makeConfiguration(timeout: Duration) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = loginInterval(timeout)
        configuration.timeoutIntervalForResource = loginInterval(timeout)
        return configuration
    }

    /// 머리글은 정확히 셋이다. 베타 머리글은 CC 의 profile 호출에 없으므로 보내지 않는다.
    static func makeRequest(_ bearer: LoginBearerToken) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue(bearer.authorizationHeaderValue, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        return request
    }

    /// 송신 직전 점검: 고정된 주소로 가는 본문 없는 GET 만 내보낸다.
    static func preflightAccepts(_ request: URLRequest) -> Bool {
        request.url == endpoint && request.httpMethod == "GET"
            && request.httpBody == nil && request.httpBodyStream == nil
    }

    /// 리디렉션은 따르지 않는다. 3xx 는 그대로 결과가 된다.
    static func redirectDecision() -> URLRequest? {
        nil
    }

    /// 서버 신뢰는 시스템 기본 평가에 맡기고, 그 밖의 인증 요구는 모두 거절한다.
    static func challengeDisposition(method: String) -> URLSession.AuthChallengeDisposition {
        method == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge
    }

    func probe(_ bearer: LoginBearerToken) async -> LoginRemoteResult {
        let request = Self.makeRequest(bearer)
        guard Self.preflightAccepts(request) else { return .unavailable(status: 0) }
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
            bytes.task.cancel()
            guard let http = response as? HTTPURLResponse else { return .unavailable(status: 0) }
            return LoginRemoteResult.classify(status: http.statusCode,
                                              retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        } catch let failure as URLError {
            return LoginRemoteResult.classify(transport: failure.code)
        } catch {
            return Task.isCancelled ? .cancelled : .transport(.other)
        }
    }
}

private final class LoginHTTPSProbeDelegate: NSObject, URLSessionTaskDelegate, Sendable {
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
