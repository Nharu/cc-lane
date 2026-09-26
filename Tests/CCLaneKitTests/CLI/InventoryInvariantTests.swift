import Testing
import Foundation
@testable import CCLaneKit

/// 인벤토리 불변식 검사. 문서는 전부 손으로 쓴 픽스처이고 파일 시스템에 닿지 않는다.
///
/// 세 불변식 각각을 따로 어기는 픽스처를 두고, 위반 목록 전체와 라우터 판정 토큰을 함께 단언한다.
@Suite struct InventoryInvariantTests {
    private static let home = "/fixture/home"
    private static let prefix = home + "/.claude-"

    private func violations(_ text: String) throws -> [InventoryViolation] {
        InventoryValidator.violations(of: try CanonJSON.parse(Data(text.utf8)), prefix: Self.prefix)
    }

    private func verdict(_ text: String) throws -> String {
        InventoryValidator.routerVerdict(try violations(text))
    }

    private func doc(_ accounts: String...) -> String { InventoryFixture.document(accounts) }
    private func account(_ id: String, _ configDir: String? = nil, reserved: Bool = false,
                         unattended: String = "disabled") -> String {
        InventoryFixture.account(id, configDir ?? Self.prefix + id, reserved: reserved, unattended: unattended)
    }

    @Test func validDocumentIsOK() throws {
        let text = doc(account("work", unattended: "enabled"), account("old", unattended: "draining"),
                       account("cc", reserved: true))
        #expect(try violations(text).isEmpty)
        #expect(try verdict(text) == "ok")
        #expect(try verdict(doc()) == "ok")
    }

    // MARK: - 불변식 (1) config_dir 접두·끝 슬래시·제어 문자

    @Test func configDirOutsideHomePrefixIsRefused() throws {
        for configDir in ["/elsewhere/.claude-work", Self.home + "/.claudework", Self.home + "/claude-work",
                          "/fixture/home2/.claude-work", ".claude-work"] {
            let text = doc(account("work", configDir))
            #expect(try violations(text) == [.init(reason: .configDirPrefix, account: "work")], "\(configDir)")
            #expect(try verdict(text) == "config_dir-prefix")
        }
    }

    @Test func configDirTrailingSlashIsRefused() throws {
        let text = doc(account("work", Self.prefix + "work/"))
        #expect(try violations(text) == [.init(reason: .configDirTrailingSlash, account: "work")])
        #expect(try verdict(text) == "config_dir-trailing-slash")
    }

    @Test func configDirControlCharacterIsRefused() throws {
        // C0, DEL, C1 — 셋 다 일반 범주 Cc 다. 개행이 섞인 경로는 원장 한 행을 둘로 쪼갠다.
        for escape in ["\\u0007", "\\n", "\\u007f", "\\u0085"] {
            let text = doc(account("work", Self.prefix + "work" + escape))
            #expect(try violations(text) == [.init(reason: .configDirControl, account: "work")], "\(escape)")
            #expect(try verdict(text) == "config_dir-control")
        }
    }

    // MARK: - 불변식 (2) id·config_dir 유일

    @Test func duplicateIDIsRefused() throws {
        let text = doc(account("work"), account("work", Self.prefix + "work-2"))
        #expect(try violations(text) == [.init(reason: .idDuplicate, account: "work")])
        #expect(try verdict(text) == "id-duplicate")
    }

    @Test func duplicateConfigDirIsRefused() throws {
        let text = doc(account("work"), account("again", Self.prefix + "work"))
        #expect(try violations(text) == [.init(reason: .configDirDuplicate, account: "again")])
        #expect(try verdict(text) == "config_dir-duplicate")
    }

    /// 켈빈 기호(U+212A)는 정준 동치로 `K` 와 같지만 라우터는 코드 포인트로 비교한다. 여기서 중복으로
    /// 판정하면 두 검사의 답이 갈린다. 켈빈 기호는 id 문자 집합 밖이라 기록자 쪽 검사에만 걸린다.
    @Test func uniquenessComparesUnicodeScalars() throws {
        let text = doc(account("K", Self.prefix + "K"), account("\u{212A}", Self.prefix + "\u{212A}"))
        #expect(try violations(text) == [.init(reason: .idCharset, account: "\u{212A}")])
        #expect(try verdict(text) == "ok")
    }

    // MARK: - 불변식 (3) 예약 ⇒ disabled

    @Test func reservedAccountMustBeDisabled() throws {
        for state in ["enabled", "draining"] {
            let text = doc(account("cc", reserved: true, unattended: state))
            #expect(try violations(text) == [.init(reason: .reservedNotDisabled, account: "cc")], "\(state)")
            #expect(try verdict(text) == "reserved-not-disabled")
        }
    }

    // MARK: - 기록자 쪽 디렉터리 이름·예약

    /// 라우터는 예약을 플래그로만 보므로 이 두 토큰이 있어도 라우터 판정은 `ok` 다.
    @Test func humanDirectoryNeedsTheReservedFlag() throws {
        for name in ["cc", "CC", "Cc"] {
            let text = doc(account("human", Self.prefix + name))
            #expect(try violations(text) == [.init(reason: .configDirReserved, account: "human")], "\(name)")
            #expect(try verdict(text) == "ok")
            #expect(try violations(doc(account("human", Self.prefix + name, reserved: true))).isEmpty, "\(name)")
        }
    }

    @Test func sharedSourceIsNeverAnAccount() throws {
        for reserved in [false, true] {
            let text = doc(account("s", Self.prefix + "shared", reserved: reserved))
            #expect(try violations(text) == [.init(reason: .configDirReserved, account: "s")], "\(reserved)")
            #expect(try verdict(text) == "ok")
        }
        #expect(try violations(doc(account("s", Self.prefix + "SHARED", reserved: true)))
                == [.init(reason: .configDirReserved, account: "s")])
    }

    @Test func directoryNameMustBeOneComponent() throws {
        for tail in ["", "x/../.claude-cc", "x/y", ".", ".."] {
            let text = doc(account("x", Self.prefix + tail, reserved: true))
            #expect(try violations(text) == [.init(reason: .configDirName, account: "x")], "\(tail)")
            #expect(try verdict(text) == "ok")
        }
        // 끝 슬래시는 라우터 토큰 하나로만 보고한다.
        #expect(try violations(doc(account("x", Self.prefix + "x/"))) == [.init(reason: .configDirTrailingSlash, account: "x")])
    }

    // MARK: - 타입·구조

    @Test func structuralFaultsStopBeforeAccountRules() throws {
        #expect(try violations("[]") == [.init(reason: .notObject, account: nil)])
        #expect(try violations("{\"schema\": \"cc-lane-accounts v2\", \"accounts\": []}")
                == [.init(reason: .schema, account: nil)])
        #expect(try violations("{\"accounts\": []}") == [.init(reason: .schema, account: nil)])
        #expect(try violations("{\"schema\": \"cc-lane-accounts v1\", \"accounts\": {}}")
                == [.init(reason: .accounts, account: nil)])
        #expect(try violations(doc("1", account("work", "/elsewhere")))
                == [.init(reason: .accountNotObject, account: "#0")])
    }

    @Test func fieldTypesAreChecked() throws {
        #expect(try violations(doc(account("", Self.prefix + "x"))) == [.init(reason: .id, account: "#0")])
        #expect(try violations(doc(account("work", unattended: "paused")))
                == [.init(reason: .unattended, account: "work")])
        let reservedAsString = """
            {"id": "work", "config_dir": "\(Self.prefix)work", "label": "work", "interactive_reserved": "yes", \
            "unattended": "disabled", "added_at": "x"}
            """
        #expect(try verdict(doc(reservedAsString)) == "interactive_reserved")
        let noDir = "{\"id\": \"work\", \"label\": \"work\", \"interactive_reserved\": false, \"unattended\": \"disabled\", \"added_at\": \"x\"}"
        #expect(try verdict(doc(noDir)) == "config_dir")
        let noLabel = "{\"id\": \"work\", \"config_dir\": \"\(Self.prefix)work\", \"interactive_reserved\": false, \"unattended\": \"disabled\"}"
        #expect(try violations(doc(noLabel)) == [.init(reason: .label, account: "work"),
                                                 .init(reason: .addedAt, account: "work")])
        #expect(try verdict(doc(noLabel)) == "ok")
    }

    /// 여러 위반이 섞인 문서에서 라우터 판정은 계정 순서가 아니라 규칙 순서의 첫 위반이다.
    @Test func verdictFollowsRuleOrderNotAccountOrder() throws {
        let text = doc(account("cc", reserved: true, unattended: "enabled"), account("work", "/elsewhere/.claude-work"))
        #expect(try violations(text) == [.init(reason: .configDirPrefix, account: "work"),
                                         .init(reason: .reservedNotDisabled, account: "cc")])
        #expect(try verdict(text) == "config_dir-prefix")
    }

    @Test func reasonDeclarationOrderMatchesRouterOrder() {
        let router = ["not-object", "schema", "accounts", "account-not-object", "id", "id-duplicate", "config_dir",
                      "config_dir-control", "config_dir-prefix", "config_dir-trailing-slash", "config_dir-duplicate",
                      "unattended", "interactive_reserved", "reserved-not-disabled"]
        let all = InventoryReason.allCases
        #expect(all.filter(\.isRouterChecked).map(\.rawValue) == router)
        // 기록자 쪽 검사는 라우터 토큰을 전부 지난 뒤에만 첫 위반이 된다.
        let leading = all.prefix(router.count).allSatisfy { $0.isRouterChecked }
        #expect(leading)
        let writerOnly = all.dropFirst(router.count)
        #expect(writerOnly.contains(.configDirName) && writerOnly.contains(.configDirReserved))
        #expect(!writerOnly.contains { $0.isRouterChecked || $0.isStructural })
    }

    // MARK: - 경로 주입

    @Test func environmentResolvesDefaultsAndOverrides() throws {
        let plain = try InventoryEnvironment.resolve(home: "/h", xdgConfigHome: nil, xdgStateHome: nil)
        #expect(plain.inventoryFile.path == "/h/.config/cc-lane/accounts.json")
        #expect(plain.leasesDirectory.path == "/h/.local/state/cc-cmds/pace/leases")
        #expect(plain.configDirPrefix == "/h/.claude-")
        let empty = try InventoryEnvironment.resolve(home: "/h", xdgConfigHome: "", xdgStateHome: "")
        #expect(empty == plain)
        let custom = try InventoryEnvironment.resolve(home: "/h", xdgConfigHome: "/c", xdgStateHome: "/s")
        #expect(custom.inventoryFile.path == "/c/cc-lane/accounts.json")
        #expect(custom.leasesDirectory.path == "/s/cc-cmds/pace/leases")
    }

    @Test func environmentRefusesAmbiguousHome() {
        #expect(throws: InventoryEnvironmentError.homeMissing) {
            try InventoryEnvironment.resolve(home: nil, xdgConfigHome: nil, xdgStateHome: nil)
        }
        #expect(throws: InventoryEnvironmentError.homeMissing) {
            try InventoryEnvironment.resolve(home: "", xdgConfigHome: nil, xdgStateHome: nil)
        }
        #expect(throws: InventoryEnvironmentError.homeNotAbsolute("h")) {
            try InventoryEnvironment.resolve(home: "h", xdgConfigHome: nil, xdgStateHome: nil)
        }
        #expect(throws: InventoryEnvironmentError.homeTrailingSlash("/h/")) {
            try InventoryEnvironment.resolve(home: "/h/", xdgConfigHome: nil, xdgStateHome: nil)
        }
        #expect(throws: InventoryEnvironmentError.xdgNotAbsolute(name: "XDG_STATE_HOME", value: "s")) {
            try InventoryEnvironment.resolve(home: "/h", xdgConfigHome: nil, xdgStateHome: "s")
        }
    }
}
