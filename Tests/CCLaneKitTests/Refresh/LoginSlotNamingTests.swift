import Foundation
import Testing
@testable import CCLaneKit

@Suite struct LoginSlotNamingTests {
    private func suffix(_ configDir: String) -> String? {
        guard case .service(let service) = LoginSlotNaming.service(forConfigDir: configDir) else { return nil }
        #expect(service.hasPrefix(VaultSlotNaming.servicePrefix))
        return String(service.dropFirst(VaultSlotNaming.servicePrefix.count))
    }

    @Test func goldenSuffixesCompareByteForByte() {
        #expect(suffix("/nonexistent/lh-fixture/a").map { Array($0.utf8) } == Array("4642b4d8".utf8))
        #expect(suffix("/nonexistent/lh-fixture/a/").map { Array($0.utf8) } == Array("b1792dc4".utf8))
        #expect(suffix("/nonexistent/lh-fixture/\u{D55C}").map { Array($0.utf8) } == Array("7409df8d".utf8))
    }

    @Test func decomposedFormNormalizesBeforeHashing() {
        let decomposed = "/nonexistent/lh-fixture/\u{1112}\u{1161}\u{11AB}"
        #expect(Array(decomposed.utf8) != Array("/nonexistent/lh-fixture/\u{D55C}".utf8))
        #expect(suffix(decomposed).map { Array($0.utf8) } == Array("7409df8d".utf8))
        #expect(suffix(decomposed) != "99478a99")
    }

    @Test func invalidDirectoriesDeriveNoSlot() {
        #expect(LoginSlotNaming.service(forConfigDir: "") == .invalid(.empty))
        #expect(LoginSlotNaming.service(forConfigDir: "  ") == .invalid(.whitespaceOnly))
        #expect(LoginSlotNaming.service(forConfigDir: "a/b") == .invalid(.notAbsolute))
        #expect(LoginSlotNaming.service(forConfigDir: "~/x") == .invalid(.notAbsolute))
    }

    @Test func derivedSlotIsNeitherVaultManagedNorTheUnsuffixedDefault() throws {
        guard case .service(let service) = LoginSlotNaming.service(forConfigDir: "/nonexistent/lh-fixture/a") else {
            Issue.record("유도 실패")
            return
        }
        #expect(!VaultSlotNaming.isVaultManaged(service: service))
        #expect(service != "Claude Code-credentials")
        #expect(service != VaultSlotNaming.servicePrefix)
        #expect(service.count == VaultSlotNaming.servicePrefix.count + 8)
    }

    @Test(arguments: [
        (String?.some("lane-user"), String?.some("sys"), "lane-user"),
        (String?.some(""), String?.some("sys.user_1-a"), "sys.user_1-a"),
        (nil, nil, "claude-code-user"),
        (String?.some("bad user"), String?.some("sys"), "claude-code-user"),
        (nil, String?.some("sys/evil"), "claude-code-user"),
        (String?.some(""), String?.some(""), "claude-code-user"),
    ])
    func keychainAccountFollowsTheCliRule(environment: String?, system: String?, expected: String) {
        #expect(LoginKeychainAccount(environmentUser: environment, systemUserName: system).name == expected)
    }
}
