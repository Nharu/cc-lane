import Foundation
import Testing
@testable import CCLaneKit

@Suite struct LoginCredentialProjectionTests {
    private enum Shape: Equatable { case dead, unrecognized, live }

    private func shape(_ json: String) -> Shape {
        switch LoginCredentialProjection.project(Data(json.utf8)) {
        case .dead: return .dead
        case .unrecognized: return .unrecognized
        case .live: return .live
        }
    }

    private func oauth(_ fields: String) -> String {
        "{\"claudeAiOauth\":{\(fields)}}"
    }

    @Test func onlyTheExactTripleIsDead() {
        #expect(shape(oauth("\"accessToken\":\"\",\"refreshToken\":\"\",\"expiresAt\":0")) == .dead)
    }

    @Test(arguments: [
        "\"accessToken\":\"\",\"refreshToken\":\"r\",\"expiresAt\":0",
        "\"accessToken\":\"a\",\"refreshToken\":\"\",\"expiresAt\":0",
        "\"accessToken\":\"\",\"refreshToken\":\"\",\"expiresAt\":5",
        "\"accessToken\":\"a\",\"refreshToken\":\"\",\"expiresAt\":5",
        "\"accessToken\":\"\",\"refreshToken\":\"r\",\"expiresAt\":5",
    ])
    func partialBlanksAreUnrecognized(fields: String) {
        #expect(shape(oauth(fields)) == .unrecognized)
    }

    @Test(arguments: [
        "\"refreshToken\":\"r\",\"expiresAt\":5",
        "\"accessToken\":\"a\",\"expiresAt\":5",
        "\"accessToken\":\"a\",\"refreshToken\":\"r\"",
        "\"accessToken\":null,\"refreshToken\":\"r\",\"expiresAt\":5",
        "\"accessToken\":\"a\",\"refreshToken\":null,\"expiresAt\":5",
        "\"accessToken\":7,\"refreshToken\":\"r\",\"expiresAt\":5",
        "\"accessToken\":\"a\",\"refreshToken\":7,\"expiresAt\":5",
        "\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAt\":\"5\"",
        "\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAt\":5.5",
        "\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAt\":5,\"idpRefreshToken\":{\"x\":1}",
    ])
    func missingNullOrMistypedFieldsAreUnrecognized(fields: String) {
        #expect(shape(oauth(fields)) == .unrecognized)
    }

    @Test func unparsableOrMissingEnvelopeIsUnrecognized() {
        #expect(shape("not json") == .unrecognized)
        #expect(shape("{}") == .unrecognized)
        #expect(shape("{\"other\":{}}") == .unrecognized)
        #expect(shape("[]") == .unrecognized)
    }

    @Test func liveShapeCarriesGenerationScopesAndHorizon() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let past = loginMilliseconds(now) - 1
        let blob = LoginFixtures.liveBlob(access: LoginFixtures.accessCanary(1), refresh: LoginFixtures.refreshCanary(1),
                                          expiresAt: 42, refreshTokenExpiresAt: past)
        guard case .live(let credential) = LoginCredentialProjection.project(blob) else {
            Issue.record("살아 있는 모양을 알아보지 못했다")
            return
        }
        #expect(credential.expiresAt == 42)
        #expect(credential.scopes == LoginFixtures.profileScopes)
        #expect(credential.horizonPassed(at: now))
        #expect(credential.bearer.isSameCredential(as: LoginFixtures.bearer(1)))
        #expect(!credential.bearer.isSameCredential(as: LoginFixtures.bearer(2)))
    }

    // MARK: - 같은 grant 비교용 투영

    @Test func grantProjectionAcceptsStringTokensIncludingEmpty() {
        #expect(LoginCredentialProjection.projectGrant(LoginFixtures.liveBlob(access: "a", refresh: "r", expiresAt: 42)) != nil)
        #expect(LoginCredentialProjection.projectGrant(LoginFixtures.deadBlob) != nil)
        let blank = Data(oauth("\"accessToken\":\"\",\"refreshToken\":\"\"").utf8)
        let copy = LoginCredentialProjection.projectGrant(blank)
        #expect(copy?.bearer.isEmpty == true)
        #expect(copy?.refresh.isEmpty == true)
    }

    @Test(arguments: [
        "{}",
        "{\"mcpOAuth\":{\"srv\":{\"x\":1}}}",
        "not json",
        "[]",
        "{\"claudeAiOauth\":null}",
        "{\"claudeAiOauth\":\"x\"}",
        "{\"claudeAiOauth\":{\"refreshToken\":\"r\"}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\"}}",
        "{\"claudeAiOauth\":{\"accessToken\":7,\"refreshToken\":\"r\"}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":null}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"r\",\"idpRefreshToken\":{\"x\":1}}}",
    ])
    func grantProjectionRefusesEmptyEnvelopeMistypesAndIdp(json: String) {
        #expect(LoginCredentialProjection.projectGrant(Data(json.utf8)) == nil)
    }

    /// 회전 없는 갱신은 액세스 토큰과 만료만 바꾸고 리프레시 토큰을 둔다. 같은 grant 로 읽힌다.
    @Test func unrotatedRefreshKeepsTheSameGrant() throws {
        let before = LoginFixtures.liveBlob(access: LoginFixtures.accessCanary(1), refresh: LoginFixtures.refreshCanary(1),
                                            expiresAt: 42)
        let refreshed = LoginFixtures.liveBlob(access: LoginFixtures.accessCanary(2), refresh: LoginFixtures.refreshCanary(1),
                                               expiresAt: 99)
        let rotated = LoginFixtures.liveBlob(access: LoginFixtures.accessCanary(2), refresh: LoginFixtures.refreshCanary(2),
                                             expiresAt: 99)
        let a = try #require(LoginCredentialProjection.projectGrant(before))
        let b = try #require(LoginCredentialProjection.projectGrant(refreshed))
        let c = try #require(LoginCredentialProjection.projectGrant(rotated))
        #expect(GrantMatch.matches(a, b))
        #expect(GrantMatch.matches(blob: before, blob: refreshed))
        #expect(!GrantMatch.matches(a, c))
    }

    @Test func missingHorizonIsNotPassed() {
        let blob = LoginFixtures.liveBlob(access: "a", refresh: "r", expiresAt: 42)
        guard case .live(let credential) = LoginCredentialProjection.project(blob) else {
            Issue.record("살아 있는 모양을 알아보지 못했다")
            return
        }
        #expect(!credential.horizonPassed(at: Date(timeIntervalSince1970: 1_900_000_000)))
    }
}
