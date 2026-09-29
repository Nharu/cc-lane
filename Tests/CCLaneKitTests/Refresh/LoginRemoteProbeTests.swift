import Foundation
import Testing
@testable import CCLaneKit

@Suite struct LoginRemoteProbeTests {
    private static let profile = "https://api.anthropic.com/api/oauth/profile"

    @Test func configurationDisablesEveryStore() {
        let configuration = LoginHTTPSProbe.makeConfiguration(timeout: .seconds(7))
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        #expect(configuration.waitsForConnectivity == false)
        #expect(configuration.timeoutIntervalForRequest == 7)
        #expect(configuration.timeoutIntervalForResource == 7)
    }

    @Test func requestIsTheProfileGetWithExactlyThreeHeaders() {
        let request = LoginHTTPSProbe.makeRequest(LoginFixtures.bearer(1))
        #expect(request.url?.absoluteString == Self.profile)
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
        #expect(request.url?.query == nil)
        let headers = request.allHTTPHeaderFields ?? [:]
        #expect(Set(headers.keys) == ["Authorization", "Content-Type", "Cache-Control"])
        #expect(headers["Authorization"] == "Bearer " + LoginFixtures.accessCanary(1))
        #expect(headers["Content-Type"] == "application/json")
        #expect(headers["Cache-Control"] == "no-cache")
        #expect(headers.keys.allSatisfy { !$0.lowercased().contains("beta") })
    }

    @Test func preflightAcceptsOnlyTheBodylessProfileGet() {
        let good = LoginHTTPSProbe.makeRequest(LoginFixtures.bearer(1))
        #expect(LoginHTTPSProbe.preflightAccepts(good))

        var otherURL = good
        otherURL.url = URL(string: "https://api.anthropic.com/api/oauth/other")
        #expect(!LoginHTTPSProbe.preflightAccepts(otherURL))

        var otherMethod = good
        otherMethod.httpMethod = "HEAD"
        #expect(!LoginHTTPSProbe.preflightAccepts(otherMethod))

        var withBody = good
        withBody.httpBody = Data("x".utf8)
        #expect(!LoginHTTPSProbe.preflightAccepts(withBody))

        var withStream = good
        withStream.httpBodyStream = InputStream(data: Data("x".utf8))
        #expect(!LoginHTTPSProbe.preflightAccepts(withStream))
    }

    @Test func redirectsAreNotFollowed() {
        #expect(LoginHTTPSProbe.redirectDecision() == nil)
    }

    @Test func onlyServerTrustIsHandledByDefault() {
        #expect(LoginHTTPSProbe.challengeDisposition(method: NSURLAuthenticationMethodServerTrust) == .performDefaultHandling)
        for method in [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodClientCertificate,
                       NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodDefault] {
            #expect(LoginHTTPSProbe.challengeDisposition(method: method) == .cancelAuthenticationChallenge)
        }
    }

    @Test(arguments: [
        (200, String?.none, LoginRemoteResult.confirmed),
        (401, nil, .unauthorized),
        (403, nil, .forbidden),
        (429, "120", .throttled(retryAfterSeconds: 120)),
        (429, nil, .throttled(retryAfterSeconds: nil)),
        (429, "Wed, 21 Oct 2026 07:28:00 GMT", .throttled(retryAfterSeconds: nil)),
        (429, "-5", .throttled(retryAfterSeconds: nil)),
        (301, nil, .redirected),
        (307, nil, .redirected),
        (407, nil, .unavailable(status: 407)),
        (500, nil, .unavailable(status: 500)),
        (503, "30", .unavailable(status: 503)),
        (204, nil, .unavailable(status: 204)),
        (404, nil, .unavailable(status: 404)),
    ])
    func statusTable(status: Int, retryAfter: String?, expected: LoginRemoteResult) {
        #expect(LoginRemoteResult.classify(status: status, retryAfter: retryAfter) == expected)
    }

    @Test(arguments: [
        (URLError.Code.cancelled, LoginRemoteResult.cancelled),
        (.timedOut, .transport(.timedOut)),
        (.cannotConnectToHost, .transport(.cannotConnect)),
        (.networkConnectionLost, .transport(.connectionLost)),
        (.cannotFindHost, .transport(.dnsFailure)),
        (.dnsLookupFailed, .transport(.dnsFailure)),
        (.notConnectedToInternet, .transport(.notConnected)),
        (.secureConnectionFailed, .transport(.secureConnectionFailed)),
        (.serverCertificateUntrusted, .transport(.secureConnectionFailed)),
        (.badServerResponse, .transport(.other)),
    ])
    func transportTable(code: URLError.Code, expected: LoginRemoteResult) {
        #expect(LoginRemoteResult.classify(transport: code) == expected)
    }
}
