import Foundation

// 자격 블롭을 판정에 필요한 모양으로만 줄인다. 필요한 필드만 가진 private Decodable 로 디코드하고
// 오류는 이 파일 안에서 버린다. 판정 투영에서 리프레시 토큰은 「비어 있지 않음」 또는 죽은 3중으로
// 줄어들고, 액세스 토큰은 `LoginBearerToken` 으로만 나간다. 같은 grant 비교용 투영(`projectGrant`)은
// 두 토큰을 가린 형 `GrantCopy` 로만 내보내며, 값 비교는 이 파일 안의 메서드가 한다.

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
/// 값을 읽는 자리는 요청 헤더 생성, `isSameCredential(as:)`, `isEmpty` 셋뿐이다.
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

    /// 빈 문자열인지. 빈 토큰끼리의 같음은 같은 grant 의 근거가 아니므로 비교 쪽이 먼저 본다.
    var isEmpty: Bool { raw.isEmpty }

    var authorizationHeaderValue: String { "Bearer " + raw }
}

/// 리프레시 토큰을 담는 유일한 값. 액세스 토큰과 같이 문자열 변환·반사·dump 어디로도 값이 나가지 않는다.
/// 값을 읽는 자리는 `isSameHandle(as:)` 와 `isEmpty` 둘뿐이다.
struct LoginRefreshHandle: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let raw: String

    init(_ raw: String) {
        self.raw = raw
    }

    var description: String { "LoginRefreshHandle(<redacted>)" }
    var debugDescription: String { "LoginRefreshHandle(<redacted>)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    /// 메모리 안의 두 핸들이 같은지만 돌려준다. 다이제스트를 만들지 않는다.
    func isSameHandle(as other: LoginRefreshHandle) -> Bool {
        raw == other.raw
    }

    var isEmpty: Bool { raw.isEmpty }
}

/// 블롭 하나의 grant 를 가린 두 토큰으로 담는다. 같은 grant 비교의 재료이고 그 밖의 쓰임은 없다.
struct GrantCopy: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let bearer: LoginBearerToken
    let refresh: LoginRefreshHandle

    var description: String { "GrantCopy(<redacted>)" }
    var debugDescription: String { "GrantCopy(<redacted>)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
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

    /// 같은 grant 비교용 투영. `claudeAiOauth` 가 객체이고 두 토큰 필드가 문자열이면(빈 문자열도 받는다)
    /// 가린 사본을 내고, 키가 없는 빈 봉투·형 불일치·idp 토큰을 든 블롭은 `nil` 이다.
    static func projectGrant(_ blob: Data) -> GrantCopy? {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: blob),
              let oauth = envelope.claudeAiOauth,
              !oauth.carriesIdentityProviderToken,
              let access = oauth.accessToken, let refresh = oauth.refreshToken else {
            return nil
        }
        return GrantCopy(bearer: LoginBearerToken(access), refresh: LoginRefreshHandle(refresh))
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
