import Foundation
import Testing
@testable import CCLaneKit

// 갱신 전용 판독과 토큰 칸 치환. 판독은 판정 투영과 같은 기준으로 살아 있는 자격·죽은 표시·알아보지 못한
// 모양을 가르고, 치환은 토큰 칸의 값 구간만 바꿔 나머지 바이트를 그대로 둔다.

@Suite struct LoginRefreshCredentialTests {
    private typealias F = LoginFixtures

    private static let otherObject = "\"mcpOAuth\":{\"srv\":{\"accessToken\":\"keep-me\",\"n\":[1,2.5e3,null,true]}}"

    /// 다른 객체·공백·키 순서가 섞인 원 블롭.
    private static func blob(access: String = F.accessCanary(1), refresh: String = F.refreshCanary(1),
                             expiresAt: String = "1700000000000", refreshExpiry: String? = "1800000000000",
                             extra: String = "") -> Data {
        let refreshExpiryMember = refreshExpiry.map { ", \"refreshTokenExpiresAt\" : \($0)" } ?? ""
        return Data(("{ \"organizationUuid\": \"org\",\n  \"claudeAiOauth\" : {\"scopes\":[\"user:inference\"],"
            + " \"accessToken\": \"\(access)\", \"refreshToken\":\"\(refresh)\",\n \"expiresAt\": \(expiresAt)"
            + "\(refreshExpiryMember)\(extra) },\n  \(otherObject) }\n").utf8)
    }

    private static func credential(_ data: Data) -> LoginRefreshCredential? {
        guard case .credential(let credential) = LoginRefreshCredential.read(data) else { return nil }
        return credential
    }

    private static func oauth(_ data: Data) -> [String: Any]? {
        let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return top?["claudeAiOauth"] as? [String: Any]
    }

    @Test func readsLiveCredential() throws {
        let data = Self.blob()
        let credential = try #require(Self.credential(data))
        #expect(credential.expiresAt == 1_700_000_000_000)
        #expect(credential.refreshTokenExpiresAt == 1_800_000_000_000)
        #expect(credential.refresh.revealedRefreshToken == F.refreshCanary(1))
        #expect(credential.blob.isSameBytes(as: data))
    }

    @Test func readsDeadTriple() {
        guard case .dead = LoginRefreshCredential.read(Self.blob(access: "", refresh: "", expiresAt: "0")) else {
            Issue.record("죽은 표시 3중이 dead 로 읽히지 않았다")
            return
        }
    }

    @Test(arguments: [
        "{}",
        "[]",
        "{\"claudeAiOauth\":\"x\"}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"r\"}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAt\":1.5}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAt\":\"1\"}}",
        "{\"claudeAiOauth\":{\"accessToken\":1,\"refreshToken\":\"r\",\"expiresAt\":1}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"\",\"expiresAt\":1}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAt\":1,\"idpRefreshToken\":\"i\"}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"accessToken\":\"b\",\"refreshToken\":\"r\",\"expiresAt\":1}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAt\":1},\"claudeAiOauth\":{}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAt\":1}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAt\":1}} x",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\\q\",\"refreshToken\":\"r\",\"expiresAt\":1}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"r\",\"expiresAt\":1,}}",
    ])
    func rejectsUnrecognizedShapes(_ text: String) {
        guard case .unrecognized = LoginRefreshCredential.read(Data(text.utf8)) else {
            Issue.record("알아보지 못할 모양이 unrecognized 로 읽히지 않았다: \(text)")
            return
        }
    }

    @Test func decodesEscapesInTokens() throws {
        let data = Data("{\"claudeAiOauth\":{\"accessToken\":\"a\",\"refreshToken\":\"r\\u00e9\\ud83d\\ude00\\\"\\/\",\"expiresAt\":-5}}".utf8)
        let credential = try #require(Self.credential(data))
        #expect(credential.refresh.revealedRefreshToken == "r\u{e9}\u{1F600}\"/")
        #expect(credential.expiresAt == -5)
        #expect(credential.refreshTokenExpiresAt == nil)
    }

    @Test func replacesAllTokenFieldsAndKeepsOtherBytes() throws {
        let data = Self.blob()
        let credential = try #require(Self.credential(data))
        let replaced = try #require(LoginRefreshCredential.replacingTokens(
            in: credential.blob, accessToken: F.accessCanary(2), expiresAt: 1_700_000_360_000,
            refreshToken: F.refreshCanary(2)))
        let expected = Self.blob(access: F.accessCanary(2), refresh: F.refreshCanary(2), expiresAt: "1700000360000")
        #expect(replaced.isSameBytes(as: expected))
        let next = try #require(Self.credential(replaced.revealedBytes))
        #expect(next.refresh.revealedRefreshToken == F.refreshCanary(2))
        #expect(next.expiresAt == 1_700_000_360_000)
    }

    @Test func keepsRefreshBytesWhenResponseHasNone() throws {
        let data = Self.blob()
        let credential = try #require(Self.credential(data))
        let replaced = try #require(LoginRefreshCredential.replacingTokens(
            in: credential.blob, accessToken: F.accessCanary(3), expiresAt: 42, refreshToken: nil))
        let expected = Self.blob(access: F.accessCanary(3), expiresAt: "42")
        #expect(replaced.isSameBytes(as: expected))
    }

    @Test func escapesNewTokenValues() throws {
        let credential = try #require(Self.credential(Self.blob()))
        let tricky = "a\"b\\c\nd\u{01}\u{e9}"
        let replaced = try #require(LoginRefreshCredential.replacingTokens(
            in: credential.blob, accessToken: tricky, expiresAt: 7, refreshToken: tricky))
        let oauth = try #require(Self.oauth(replaced.revealedBytes))
        #expect(oauth["accessToken"] as? String == tricky)
        #expect(oauth["refreshToken"] as? String == tricky)
        #expect((oauth["expiresAt"] as? NSNumber)?.int64Value == 7)
        let other = try #require(try JSONSerialization.jsonObject(with: replaced.revealedBytes) as? [String: Any])
        let mcp = try #require(other["mcpOAuth"] as? [String: Any])
        #expect((mcp["srv"] as? [String: Any])?["accessToken"] as? String == "keep-me")
    }

    @Test func refusesEmptyReplacementValues() throws {
        let credential = try #require(Self.credential(Self.blob()))
        #expect(LoginRefreshCredential.replacingTokens(in: credential.blob, accessToken: "", expiresAt: 1,
                                                       refreshToken: nil) == nil)
        #expect(LoginRefreshCredential.replacingTokens(in: credential.blob, accessToken: "a", expiresAt: 1,
                                                       refreshToken: "") == nil)
    }

    @Test func refusesBlobThatChangedShape() {
        let broken = LoginRefreshBlob(Data("{\"claudeAiOauth\":{\"accessToken\":\"a\",\"expiresAt\":1}}".utf8))
        #expect(LoginRefreshCredential.replacingTokens(in: broken, accessToken: "b", expiresAt: 2,
                                                       refreshToken: nil) != nil)
        #expect(LoginRefreshCredential.replacingTokens(in: broken, accessToken: "b", expiresAt: 2,
                                                       refreshToken: "r") == nil)
        let duplicated = LoginRefreshBlob(Data(
            "{\"claudeAiOauth\":{\"accessToken\":\"a\",\"expiresAt\":1,\"expiresAt\":2}}".utf8))
        #expect(LoginRefreshCredential.replacingTokens(in: duplicated, accessToken: "b", expiresAt: 2,
                                                       refreshToken: nil) == nil)
    }

    // MARK: - 보류한 토큰을 다른 블롭으로 옮기기

    /// 요청에 쓴 리프레시 토큰(카나리 1)을 그대로 들고 있는 블롭에는 토큰 칸 셋만 옮기고 나머지 바이트는 둔다.
    @Test func transplantMovesTokensIntoABlobHoldingTheUsedToken() throws {
        let pending = LoginRefreshBlob(Self.blob(access: F.accessCanary(2), refresh: F.refreshCanary(2),
                                                 expiresAt: "1700000360000"))
        let current = Self.blob(access: F.accessCanary(3), expiresAt: "42", refreshExpiry: nil,
                                extra: ", \"kept\": [1, 2]")
        let result = LoginRefreshCredential.transplanting(pending, into: current,
                                                          used: LoginRefreshSecret(F.refreshCanary(1)))
        guard case .moved(let moved) = result else {
            Issue.record("같은 리프레시 토큰을 든 블롭에 옮기지 못했다")
            return
        }
        #expect(moved.isSameBytes(as: Self.blob(access: F.accessCanary(2), refresh: F.refreshCanary(2),
                                                expiresAt: "1700000360000", refreshExpiry: nil,
                                                extra: ", \"kept\": [1, 2]")))
    }

    @Test func transplantLeavesABlobHoldingAnotherToken() {
        let pending = LoginRefreshBlob(Self.blob(access: F.accessCanary(2), refresh: F.refreshCanary(2)))
        let result = LoginRefreshCredential.transplanting(pending, into: Self.blob(refresh: F.refreshCanary(3)),
                                                          used: LoginRefreshSecret(F.refreshCanary(1)))
        guard case .differentToken = result else {
            Issue.record("다른 리프레시 토큰을 든 블롭을 구별하지 못했다")
            return
        }
    }

    @Test func transplantReadsDeadAndUnrecognizedBlobsAsUnreadable() {
        let pending = LoginRefreshBlob(Self.blob(access: F.accessCanary(2), refresh: F.refreshCanary(2)))
        for current in [Self.blob(access: "", refresh: "", expiresAt: "0"), Data("{}".utf8), Data("{broken".utf8)] {
            let result = LoginRefreshCredential.transplanting(pending, into: current,
                                                              used: LoginRefreshSecret(F.refreshCanary(1)))
            guard case .unreadable = result else {
                Issue.record("읽지 못할 블롭을 unreadable 로 내지 않았다")
                return
            }
        }
    }

    // MARK: - 지문

    /// 지문은 두 토큰만 본다. 만료나 다른 객체가 바뀌어도 같고, 어느 토큰이든 바뀌면 다르다.
    @Test func fingerprintFollowsOnlyTheTwoTokens() {
        let base = LoginRefreshCredential.fingerprint(of: Self.blob())
        #expect(base.count == 16)
        #expect(base.allSatisfy { "0123456789abcdef".contains($0) })
        #expect(LoginRefreshCredential.fingerprint(of: Self.blob(expiresAt: "42", refreshExpiry: nil,
                                                                 extra: ", \"kept\": [1, 2]")) == base)
        #expect(LoginRefreshCredential.fingerprint(of: Self.blob(access: F.accessCanary(2))) != base)
        #expect(LoginRefreshCredential.fingerprint(of: Self.blob(refresh: F.refreshCanary(2))) != base)
        // 두 토큰의 경계가 옮겨 가도 다른 자격이다.
        #expect(LoginRefreshCredential.fingerprint(of: Self.blob(access: "ab", refresh: "c"))
                != LoginRefreshCredential.fingerprint(of: Self.blob(access: "a", refresh: "bc")))
    }

    /// 두 토큰을 읽지 못하는 블롭은 블롭 전체로 계산해 지문이 비지 않는다.
    @Test func fingerprintOfAnUnreadableBlobCoversTheWholeBlob() {
        let first = LoginRefreshCredential.fingerprint(of: Data("{\"claudeAiOauth\":7}".utf8))
        #expect(first.count == 16)
        #expect(LoginRefreshCredential.fingerprint(of: Data("{\"claudeAiOauth\":7}".utf8)) == first)
        #expect(LoginRefreshCredential.fingerprint(of: Data("{\"claudeAiOauth\":8}".utf8)) != first)
    }

    @Test func fingerprintCarriesNoSecret() {
        let fingerprint = LoginRefreshCredential.fingerprint(of: Self.blob())
        #expect(!loginContainsCanary(fingerprint, [F.accessCanary(1), F.refreshCanary(1)]))
    }

    @Test func renderingsCarryNoSecret() throws {
        let credential = try #require(Self.credential(Self.blob()))
        let values: [Any] = [credential, credential.refresh, credential.blob, LoginRefreshRead.credential(credential)]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for text in [String(describing: value), String(reflecting: value), dumped] {
                #expect(!text.contains(F.refreshCanary(1).prefix(12)))
                #expect(!text.contains(F.accessCanary(1).prefix(12)))
            }
        }
    }
}
