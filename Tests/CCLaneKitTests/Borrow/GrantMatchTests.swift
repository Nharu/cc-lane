import Foundation
import Testing
@testable import CCLaneKit

/// 같은 grant 비교의 네 갈래. 토큰은 메모리 블롭이고 키체인에 닿지 않는다.
@Suite struct GrantMatchTests {
    private static func blob(access: String, refresh: String) -> Data {
        Data("{\"claudeAiOauth\":{\"accessToken\":\"\(access)\",\"refreshToken\":\"\(refresh)\",\"expiresAt\":1}}".utf8)
    }

    private static func copy(access: String, refresh: String) throws -> GrantCopy {
        try #require(LoginCredentialProjection.projectGrant(blob(access: access, refresh: refresh)))
    }

    @Test func sameAccessTokenIsTheSameGrant() throws {
        #expect(GrantMatch.matches(try Self.copy(access: "acc-1", refresh: "ref-1"),
                                   try Self.copy(access: "acc-1", refresh: "ref-2")))
    }

    /// 회전 없는 갱신: 액세스 토큰은 바뀌고 리프레시 토큰은 그대로다.
    @Test func sameRefreshTokenIsTheSameGrant() throws {
        #expect(GrantMatch.matches(try Self.copy(access: "acc-1", refresh: "ref-1"),
                                   try Self.copy(access: "acc-2", refresh: "ref-1")))
    }

    /// 새 로그인이나 회전된 갱신: 두 값이 모두 다르다.
    @Test func bothDifferentIsNotTheSameGrant() throws {
        #expect(!GrantMatch.matches(try Self.copy(access: "acc-1", refresh: "ref-1"),
                                    try Self.copy(access: "acc-2", refresh: "ref-2")))
    }

    @Test func emptyRefreshOnBothSidesMatchesOnlyOnAccess() throws {
        #expect(GrantMatch.matches(try Self.copy(access: "acc-1", refresh: ""),
                                   try Self.copy(access: "acc-1", refresh: "")))
        #expect(!GrantMatch.matches(try Self.copy(access: "acc-1", refresh: ""),
                                    try Self.copy(access: "acc-2", refresh: "")))
    }

    @Test func emptyAccessTokensAreNotTheSameGrant() throws {
        #expect(!GrantMatch.matches(try Self.copy(access: "", refresh: ""),
                                    try Self.copy(access: "", refresh: "")))
        #expect(!GrantMatch.matches(try Self.copy(access: "", refresh: "ref-1"),
                                    try Self.copy(access: "", refresh: "ref-2")))
        #expect(GrantMatch.matches(try Self.copy(access: "", refresh: "ref-1"),
                                   try Self.copy(access: "", refresh: "ref-1")))
    }

    @Test func blobsThatAreNotGrantsNeverMatch() {
        let live = Self.blob(access: "acc-1", refresh: "ref-1")
        let emptyEnvelope = Data("{\"mcpOAuth\":{}}".utf8)
        #expect(GrantMatch.matches(blob: live, blob: live))
        #expect(!GrantMatch.matches(blob: live, blob: emptyEnvelope))
        #expect(!GrantMatch.matches(blob: emptyEnvelope, blob: emptyEnvelope))
        #expect(!GrantMatch.matches(blob: Data("x".utf8), blob: live))
    }
}
