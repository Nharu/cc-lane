import Foundation
import Testing
@testable import CCLaneKit

/// 사용량 주소 클라이언트. 실제 주소는 부르지 않고 전송 계층 대역으로 대신한다.
@Suite(.offPool) struct OAuthUsageClientTests {
    private static let receivedAt = Date(timeIntervalSince1970: 1_800_000_000)

    private static func reply(_ body: String, status: Int = 200, retryAfter: String? = nil) -> OAuthHTTPReply {
        .response(status: status, retryAfter: retryAfter, body: Data(body.utf8))
    }

    private static func classify(_ reply: OAuthHTTPReply) -> OAuthUsageResult {
        OAuthUsageClient.classify(reply, receivedAt: receivedAt)
    }

    // MARK: - 요청 꼴

    @Test func requestCarriesExactlyThreeHeadersAndNoBody() {
        let request = OAuthUsageClient.makeRequest(LoginFixtures.bearer(1))
        #expect(request.url?.absoluteString == "https://api.anthropic.com/api/oauth/usage")
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil && request.httpBodyStream == nil)
        let headers = request.allHTTPHeaderFields ?? [:]
        #expect(Set(headers.keys) == ["Authorization", "anthropic-beta", "Content-Type"])
        #expect(headers["Authorization"] == "Bearer " + LoginFixtures.accessCanary(1))
        #expect(headers["anthropic-beta"] == "oauth-2025-04-20")
        #expect(headers["Content-Type"] == "application/json")
    }

    @Test func sessionStoresNothingAndFollowsNoRedirect() {
        let configuration = LoginHTTPSProbe.makeConfiguration(timeout: OAuthURLSessionTransport.timeout)
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        #expect(!configuration.waitsForConnectivity)
        #expect(configuration.timeoutIntervalForRequest == 10)
        #expect(configuration.timeoutIntervalForResource == 10)
        #expect(LoginHTTPSProbe.redirectDecision() == nil)
    }

    @Test func fetchSendsTheRequestThroughTheTransport() async {
        let transport = ScriptedHTTPTransport(replies: [Self.reply("{\"five_hour\":null,\"seven_day\":null}")])
        let client = OAuthUsageClient(transport: transport, now: { Self.receivedAt })
        let result = await client.fetch(LoginFixtures.bearer(2))
        #expect(result == .success(OAuthUsageObservation(fiveHour: nil, sevenDay: nil,
                                                         observedAtEpoch: 1_800_000_000)))
        let sent = await transport.requests
        #expect(sent.count == 1)
        #expect(sent.first?.url == OAuthUsageClient.endpoint)
    }

    // MARK: - 응답 해석

    @Test func bothWindowsAreRead() {
        let body = "{\"five_hour\":{\"utilization\":42.5,\"resets_at\":\"2027-01-15T10:00:00.123456+00:00\"},"
            + "\"seven_day\":{\"utilization\":7,\"resets_at\":\"2027-01-20T00:00:00Z\"},"
            + "\"limits\":[{\"x\":1}],\"extra\":\"ignored\"}"
        guard case .success(let observation) = Self.classify(Self.reply(body)) else {
            Issue.record("두 창이 있는 응답이 성공으로 읽히지 않았다")
            return
        }
        #expect(observation.fiveHour == OAuthUsageWindow(utilization: 0.425, resetsAtEpoch: 1_800_007_200))
        #expect(observation.sevenDay == OAuthUsageWindow(utilization: 0.07, resetsAtEpoch: 1_800_403_200))
        #expect(observation.observedAtEpoch == 1_800_000_000)
    }

    @Test func nullWindowsAndNullResetAreAbsent() {
        let fiveNull = Self.classify(Self.reply("{\"five_hour\":null,\"seven_day\":{\"utilization\":10,\"resets_at\":null}}"))
        #expect(fiveNull == .success(OAuthUsageObservation(
            fiveHour: nil, sevenDay: OAuthUsageWindow(utilization: 0.1, resetsAtEpoch: nil),
            observedAtEpoch: 1_800_000_000)))
        let weekMissing = Self.classify(Self.reply("{\"five_hour\":{\"utilization\":0}}"))
        #expect(weekMissing == .success(OAuthUsageObservation(
            fiveHour: OAuthUsageWindow(utilization: 0, resetsAtEpoch: nil), sevenDay: nil,
            observedAtEpoch: 1_800_000_000)))
    }

    @Test func utilizationAboveOneHundredIsKept() {
        let result = Self.classify(Self.reply("{\"five_hour\":{\"utilization\":130},\"seven_day\":null}"))
        #expect(result == .success(OAuthUsageObservation(
            fiveHour: OAuthUsageWindow(utilization: 1.3, resetsAtEpoch: nil), sevenDay: nil,
            observedAtEpoch: 1_800_000_000)))
    }

    @Test(arguments: [
        "not json",
        "[]",
        "{}",
        "{\"other\":1}",
        "{\"five_hour\":{\"utilization\":\"42\"},\"seven_day\":null}",
        "{\"five_hour\":{\"utilization\":true},\"seven_day\":null}",
        "{\"five_hour\":{\"utilization\":-1},\"seven_day\":null}",
        "{\"five_hour\":{},\"seven_day\":null}",
        "{\"five_hour\":3,\"seven_day\":null}",
        "{\"five_hour\":{\"utilization\":1,\"resets_at\":12},\"seven_day\":null}",
        "{\"five_hour\":{\"utilization\":1,\"resets_at\":\"tomorrow\"},\"seven_day\":null}",
    ])
    func malformedBodiesAreParseErrors(_ body: String) {
        #expect(Self.classify(Self.reply(body)) == .failure(.parseError, retryAfterSeconds: nil))
    }

    // MARK: - 상태별 분류

    @Test func statusCodesAreClassified() {
        #expect(Self.classify(Self.reply("", status: 401)) == .failure(.unauthorized, retryAfterSeconds: nil))
        #expect(Self.classify(Self.reply("", status: 403)) == .failure(.unauthorized, retryAfterSeconds: nil))
        #expect(Self.classify(Self.reply("", status: 429, retryAfter: "120"))
                == .failure(.rateLimited, retryAfterSeconds: 120))
        #expect(Self.classify(Self.reply("", status: 429)) == .failure(.rateLimited, retryAfterSeconds: nil))
        #expect(Self.classify(Self.reply("", status: 500)) == .failure(.httpError, retryAfterSeconds: nil))
        #expect(Self.classify(Self.reply("", status: 302)) == .failure(.httpError, retryAfterSeconds: nil))
        #expect(Self.classify(.transportFailed) == .failure(.networkError, retryAfterSeconds: nil))
    }

    /// 상한(64 KiB)을 넘은 본문은 상태 코드와 상관없이 해석하지 않고 `parse-error` 다. 상한은 65536 바이트다.
    @Test func oversizedBodyIsAParseError() {
        #expect(OAuthURLSessionTransport.bodyLimit == 65_536)
        #expect(Self.classify(.oversizedBody(status: 200)) == .failure(.parseError, retryAfterSeconds: nil))
        #expect(Self.classify(.oversizedBody(status: 429)) == .failure(.parseError, retryAfterSeconds: nil))
    }

    @Test func retryAfterReadsOnlySeconds() {
        #expect(OAuthUsageClient.retryAfterSeconds("60") == 60)
        #expect(OAuthUsageClient.retryAfterSeconds(" 7 ") == 7)
        #expect(OAuthUsageClient.retryAfterSeconds("0") == 0)
        #expect(OAuthUsageClient.retryAfterSeconds(nil) == nil)
        #expect(OAuthUsageClient.retryAfterSeconds("") == nil)
        #expect(OAuthUsageClient.retryAfterSeconds("-5") == nil)
        #expect(OAuthUsageClient.retryAfterSeconds("1.5") == nil)
        #expect(OAuthUsageClient.retryAfterSeconds("Wed, 21 Oct 2026 07:28:00 GMT") == nil)
    }
}

/// 보낸 요청을 남기고 각본의 응답을 앞에서부터 돌려주는 전송 대역. 각본이 다하면 마지막 응답을 되풀이하고,
/// 각본이 비었으면 전송 실패다. `routes` 는 `Authorization` 머리글 값이 같은 요청에만 쓰는 각본이다.
/// `hold` 가 있으면 보낼 때마다 그만큼 붙들었다 돌려준다.
actor ScriptedHTTPTransport: OAuthHTTPTransport {
    private var replies: [OAuthHTTPReply]
    private var routes: [String: [OAuthHTTPReply]]
    private(set) var requests: [URLRequest] = []
    private(set) var inFlight = 0
    private(set) var maxInFlight = 0
    private let hold: Duration?

    init(replies: [OAuthHTTPReply] = [], routes: [String: [OAuthHTTPReply]] = [:], hold: Duration? = nil) {
        self.replies = replies
        self.routes = routes
        self.hold = hold
    }

    func requests(to url: URL) -> [URLRequest] {
        requests.filter { $0.url == url }
    }

    func send(_ request: URLRequest) async -> OAuthHTTPReply {
        requests.append(request)
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        if let hold { await OffPool.pause(hold) }
        inFlight -= 1
        let key = request.value(forHTTPHeaderField: "Authorization") ?? ""
        if var script = routes[key], let first = script.first {
            if script.count > 1 { script.removeFirst() }
            routes[key] = script
            return first
        }
        guard let first = replies.first else { return .transportFailed }
        if replies.count > 1 { replies.removeFirst() }
        return first
    }
}
