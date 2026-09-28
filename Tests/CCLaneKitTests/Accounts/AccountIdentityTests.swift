import Testing
import Foundation
@testable import CCLaneKit

/// 계정 디렉터리 신원 판독. 계정 디렉터리는 전부 임시 디렉터리다.
@Suite struct AccountIdentityTests {
    private let trash = FixtureTrash()

    private static let uuid = "00000000-0000-4000-8000-000000000001"

    private func directory() throws -> String {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-identity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        return root.path
    }

    // MARK: - 조직 해시

    /// 기대값은 구현이 아니라 `shasum -a 256` 으로 따로 계산했다.
    @Test func orgHashIsFirst16HexOfSHA256() {
        #expect(OrgHash(organizationUUID: Self.uuid).value == "11e594f481958c10")
    }

    /// 대소문자만 다른 두 문자열이 다른 해시가 되는지 보려면 hex 문자가 든 uuid 여야 한다 — 숫자뿐인
    /// `uuid` 는 대문자로 바꿔도 같은 문자열이다.
    @Test func orgHashHashesTheStringAsGiven() {
        let lower = "0000abcd-0000-4000-8000-00000000beef"
        #expect(OrgHash(organizationUUID: lower.uppercased()) != OrgHash(organizationUUID: lower))
        #expect(OrgHash(organizationUUID: " " + lower) != OrgHash(organizationUUID: lower))
        #expect(OrgHash(organizationUUID: Self.uuid).value.count == 16)
    }

    // MARK: - 로그인 상태

    @Test func loggedInAccountCarriesOnlyTheHash() {
        let data = Data("{\"oauthAccount\": {\"organizationUuid\": \"\(Self.uuid)\", \"emailAddress\": \"a@b.invalid\"}}".utf8)
        let identity = AccountIdentity.decode(data)
        #expect(identity == AccountIdentity(login: .ok, orgHash: OrgHash(organizationUUID: Self.uuid)))
        let surface = String(describing: identity)
        #expect(!surface.contains(Self.uuid))
        #expect(!surface.contains("a@b.invalid"))
    }

    @Test func accountWithoutOrganizationIsLoggedOut() {
        for text in ["{}", "{\"oauthAccount\": null}", "{\"oauthAccount\": {}}",
                     "{\"oauthAccount\": {\"organizationUuid\": \"\"}}",
                     "{\"oauthAccount\": {\"organizationUuid\": 7}}"] {
            #expect(AccountIdentity.decode(Data(text.utf8)) == AccountIdentity(login: .loggedOut, orgHash: nil), "\(text)")
        }
    }

    @Test func unparseableFileIsUnknown() {
        for text in ["", "{ not json", "[]", "\"text\""] {
            #expect(AccountIdentity.decode(Data(text.utf8)) == AccountIdentity(login: .unknown, orgHash: nil), "\(text)")
        }
    }

    @Test func readsFromTheDirectoryFile() throws {
        let configDir = try directory()
        #expect(AccountIdentity.read(configDir: configDir) == AccountIdentity(login: .unknown, orgHash: nil))
        try Data("{\"oauthAccount\": {\"organizationUuid\": \"\(Self.uuid)\"}}".utf8)
            .write(to: AccountIdentity.file(configDir: configDir))
        #expect(AccountIdentity.read(configDir: configDir).login == .ok)
    }

    @Test func missingDirectoryIsUnknown() throws {
        let configDir = try directory() + "/absent"
        #expect(AccountIdentity.read(configDir: configDir) == AccountIdentity(login: .unknown, orgHash: nil))
    }

    /// 파일 경로는 축자 결합이다 — 표준화하지 않는다.
    @Test func fileIsVerbatimJoin() {
        #expect(AccountIdentity.file(configDir: "/fixture/home/.claude-work").path
                == "/fixture/home/.claude-work/.claude.json")
    }
}
