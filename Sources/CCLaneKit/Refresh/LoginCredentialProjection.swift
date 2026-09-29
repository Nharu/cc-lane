import Foundation

// 자격 블롭을 판정에 필요한 모양으로만 줄인다. 필요한 필드만 가진 private Decodable 로 디코드하고
// 오류는 이 파일 안에서 버린다. 리프레시 토큰은 「비어 있지 않음」 또는 죽은 3중으로 줄어들고,
// 액세스 토큰은 `LoginBearerToken` 으로만 나간다.

/// 투영된 블롭의 세 모양.
enum LoginProjection: Sendable {
    /// CC 가 쓰는 죽은 표시 3중(`refreshToken == ""` ∧ `accessToken == ""` ∧ `expiresAt == 0`).
    case dead
    /// 알아보지 못한 모든 모양. 판정은 존재로 내려간다.
    case unrecognized
    case live(LoginLiveCredential)
}

struct LoginLiveCredential: Sendable {
    let bearer: LoginBearerToken
    /// 저장된 액세스 토큰 만료(ms). 판정의 generation 이다.
    let expiresAt: Int64
    let scopes: [String]
    /// CC 가 30일로 추정해 넣었을 수 있는 참고값(ms).
    let refreshTokenExpiresAt: Int64?

    func horizonPassed(at now: Date) -> Bool {
        guard let refreshTokenExpiresAt else { return false }
        return refreshTokenExpiresAt <= loginMilliseconds(now)
    }
}

/// 액세스 토큰을 담는 유일한 값. 문자열 변환·반사·dump 어디로도 값이 나가지 않는다.
/// 값을 읽는 자리는 요청 헤더 생성과 `isSameCredential(as:)` 둘뿐이다.
struct LoginBearerToken: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let raw: String

    init(_ raw: String) {
        self.raw = raw
    }

    var description: String { "LoginBearerToken(<redacted>)" }
    var debugDescription: String { "LoginBearerToken(<redacted>)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    /// 메모리 안의 두 토큰이 같은지만 돌려준다. 다이제스트를 만들지 않는다.
    func isSameCredential(as other: LoginBearerToken) -> Bool {
        raw == other.raw
    }

    var authorizationHeaderValue: String { "Bearer " + raw }
}

enum LoginCredentialProjection {
    static func project(_ blob: Data) -> LoginProjection {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: blob),
              let oauth = envelope.claudeAiOauth,
              !oauth.carriesIdentityProviderToken,
              let access = oauth.accessToken, let refresh = oauth.refreshToken,
              let expiresAt = oauth.expiresAt else {
            return .unrecognized
        }
        if access.isEmpty, refresh.isEmpty, expiresAt == 0 { return .dead }
        guard !access.isEmpty, !refresh.isEmpty else { return .unrecognized }
        return .live(LoginLiveCredential(bearer: LoginBearerToken(access), expiresAt: expiresAt,
                                         scopes: oauth.scopes ?? [],
                                         refreshTokenExpiresAt: oauth.refreshTokenExpiresAt))
    }

    private struct Envelope: Decodable {
        let claudeAiOauth: OAuth?
    }

    private struct OAuth: Decodable {
        let accessToken: String?
        let refreshToken: String?
        let expiresAt: Int64?
        let scopes: [String]?
        let refreshTokenExpiresAt: Int64?
        let carriesIdentityProviderToken: Bool

        private enum CodingKeys: String, CodingKey {
            case accessToken, refreshToken, expiresAt, scopes, refreshTokenExpiresAt, idpRefreshToken
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            accessToken = try container.decodeIfPresent(String.self, forKey: .accessToken)
            refreshToken = try container.decodeIfPresent(String.self, forKey: .refreshToken)
            expiresAt = try container.decodeIfPresent(Int64.self, forKey: .expiresAt)
            scopes = try container.decodeIfPresent([String].self, forKey: .scopes)
            // 참고값은 판정 근거가 아니므로 모양이 어긋나도 블롭 전체를 버리지 않는다.
            refreshTokenExpiresAt = try? container.decodeIfPresent(Int64.self, forKey: .refreshTokenExpiresAt)
            carriesIdentityProviderToken = container.contains(.idpRefreshToken)
        }
    }
}
