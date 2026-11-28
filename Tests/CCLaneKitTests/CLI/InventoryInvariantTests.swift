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
                         unattended: String = "disabled", lending: String? = nil,
                         publishOnly: String? = nil, fiveHourLimit: String? = nil) -> String {
        InventoryFixture.account(id, configDir ?? Self.prefix + id, reserved: reserved, unattended: unattended,
                                 lending: lending, publishOnly: publishOnly, fiveHourLimit: fiveHourLimit)
    }

    /// cc-cmds 라우터와 같은 바이트로 나눠 갖는 판정 말뭉치.
    private static let corpus = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/InventoryContract/inventory-verdicts.jsonl")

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

    // MARK: - 연성 토큰과 판정 말뭉치

    /// 줄마다 `@HOME@` 을 이 시험의 홈으로 바꿔 판정하고, 치명 판정(첫 치명 토큰)과 연성 판정(첫 연성
    /// 토큰)을 `fatal`·`soft` 칸에 맞춘다. 라우터 시험이 같은 파일로 두 칸을 맞추므로 두 검사기가 같은
    /// 판정을 낸다.
    @Test func verdictCorpusMatchesBothColumns() throws {
        let text = String(decoding: try Data(contentsOf: Self.corpus), as: UTF8.self)
        #expect(text.hasSuffix("}\n"))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        var ran = 0
        for line in lines {
            let row = try CanonJSON.parse(Data(line.replacingOccurrences(of: "@HOME@", with: Self.home).utf8))
            guard case .object(let object) = row,
                  case .present(.string(let name)) = object.get("case"),
                  case .present(let document) = object.get("document"),
                  case .present(.string(let fatal)) = object.get("fatal"),
                  case .present(.string(let soft)) = object.get("soft")
            else {
                Issue.record("말뭉치 줄의 모양이 틀렸다: \(line)")
                continue
            }
            let fatalVerdict = InventoryValidator.fatalViolations(of: document, prefix: Self.prefix)
                .first?.reason.rawValue ?? "ok"
            let softVerdict = InventoryValidator.softVerdict(InventoryValidator.violations(of: document,
                                                                                          prefix: Self.prefix))
            #expect(fatalVerdict == fatal.value, "\(name.value)")
            #expect(softVerdict == soft.value, "\(name.value)")
            ran += 1
        }
        #expect(ran == lines.count)
        #expect(ran == 28)
    }

    @Test func softReasonsAreTheLastFiveAndNeitherRouterNorStructural() {
        let all = InventoryReason.allCases
        let soft: [InventoryReason] = [.interactiveLending, .lendingNotReserved, .publishOnly, .publishNotIsolated,
                                       .fiveHourLimit]
        #expect(all.filter(\.isSoft) == soft)
        #expect(Array(all.suffix(5)) == soft)
        #expect(InventoryReason.interactiveLending.rawValue == "interactive-lending")
        #expect(InventoryReason.lendingNotReserved.rawValue == "lending-not-reserved")
        #expect(InventoryReason.publishOnly.rawValue == "publish-only")
        #expect(InventoryReason.publishNotIsolated.rawValue == "publish-not-isolated")
        #expect(InventoryReason.fiveHourLimit.rawValue == "five-hour-limit")
        for reason in [InventoryReason.publishOnly, .publishNotIsolated, .fiveHourLimit] {
            #expect(reason.isSoft && !reason.isRouterChecked && !reason.isStructural, "\(reason.rawValue)")
        }
        #expect(!all.contains { $0.isSoft && ($0.isRouterChecked || $0.isStructural) })
    }

    // MARK: - 발행 전용 행

    @Test func publishOnlyValueOutsideBooleanIsSoft() throws {
        for value in ["\"yes\"", "\"true\"", "1", "null", "{}", "[]"] {
            let text = doc(account("cc", reserved: true), account("p", publishOnly: value))
            #expect(try violations(text) == [.init(reason: .publishOnly, account: "p")], "\(value)")
            #expect(try verdict(text) == "ok", "\(value)")
            let root = try CanonJSON.parse(Data(text.utf8))
            #expect(InventoryValidator.fatalViolations(of: root, prefix: Self.prefix).isEmpty, "\(value)")
        }
        for value in ["true", "false"] {
            #expect(try violations(doc(account("cc", reserved: true), account("p", publishOnly: value))).isEmpty,
                    "\(value)")
        }
    }

    @Test func publishOnlyRowMustBeIsolated() throws {
        let enabled = doc(account("p", unattended: "enabled", publishOnly: "true"))
        #expect(try violations(enabled) == [.init(reason: .publishNotIsolated, account: "p")])
        let draining = doc(account("p", unattended: "draining", publishOnly: "true"))
        #expect(try violations(draining) == [.init(reason: .publishNotIsolated, account: "p")])
        let reserved = doc(account("p", reserved: true, publishOnly: "true"))
        #expect(try violations(reserved) == [.init(reason: .publishNotIsolated, account: "p")])
        // 예약 아닌 행의 대여 auto 는 대여 규칙이 먼저 잡는다.
        let lending = doc(account("p", lending: "\"auto\"", publishOnly: "true"))
        #expect(try violations(lending) == [.init(reason: .lendingNotReserved, account: "p"),
                                            .init(reason: .publishNotIsolated, account: "p")])
        #expect(InventoryValidator.softVerdict(try violations(lending)) == "lending-not-reserved")
        // 표시가 꺼진 행에는 격리 조건이 없다.
        #expect(try violations(doc(account("p", unattended: "enabled", publishOnly: "false"))).isEmpty)
    }

    /// 새 연성 토큰도 규칙 우선 순서다 — 계정 순서와 상관없이 대여 둘 뒤에 발행 전용 둘이 온다.
    @Test func publishSoftRulesFollowLendingRulesInRuleOrder() throws {
        let text = doc(account("q", unattended: "enabled", publishOnly: "true"),
                       account("p", publishOnly: "\"yes\""),
                       account("work", unattended: "enabled", lending: "\"auto\""))
        #expect(try violations(text) == [.init(reason: .lendingNotReserved, account: "work"),
                                         .init(reason: .publishOnly, account: "p"),
                                         .init(reason: .publishNotIsolated, account: "q")])
        #expect(InventoryValidator.softVerdict(try violations(text)) == "lending-not-reserved")
        let publishOnly = doc(account("q", unattended: "enabled", publishOnly: "true"),
                              account("p", publishOnly: "\"yes\""))
        #expect(InventoryValidator.softVerdict(try violations(publishOnly)) == "publish-only")
    }

    @Test func publishOnlyIsReadTotally() throws {
        func read(_ publishOnly: String?, reserved: Bool = false, unattended: String = "disabled",
                  lending: String? = nil) throws -> InventoryAccount {
            let root = try CanonJSON.parse(Data(InventoryFixture.account("p", Self.prefix + "p", reserved: reserved,
                                                                         unattended: unattended, lending: lending,
                                                                         publishOnly: publishOnly).utf8))
            guard case .object(let object) = root else { throw InventoryReadFailure() }
            return try #require(InventoryAccount(object))
        }
        // 정상 행.
        #expect(try read("true").publishOnly)
        #expect(try read("true").isPublishOnly)
        // 키 없음·거짓·결함 값은 모두 거짓이고, 결함 값도 항목을 만든다.
        for value: String? in [nil, "false", "\"yes\"", "\"true\"", "1", "null"] {
            #expect(try !read(value).publishOnly, "\(value ?? "없음")")
            #expect(try !read(value).isPublishOnly, "\(value ?? "없음")")
        }
        // 키가 참이어도 격리되지 않은 행은 발행 전용이 아니다.
        #expect(try !read("true", reserved: true).isPublishOnly)
        #expect(try !read("true", unattended: "enabled").isPublishOnly)
        #expect(try !read("true", unattended: "draining").isPublishOnly)
        #expect(try !read("true", lending: "\"auto\"").isPublishOnly)
        #expect(try read("true", lending: "\"off\"").isPublishOnly)
    }

    // MARK: - 5시간 한도 지정

    @Test func fiveHourLimitValueOutsideSetIsSoft() throws {
        for value in ["\"none\"", "\"AUTO\"", "\"\"", "true", "1", "null", "{}", "[]"] {
            let text = doc(account("cc", reserved: true), account("w", fiveHourLimit: value))
            #expect(try violations(text) == [.init(reason: .fiveHourLimit, account: "w")], "\(value)")
            #expect(try verdict(text) == "ok", "\(value)")
            let root = try CanonJSON.parse(Data(text.utf8))
            #expect(InventoryValidator.fatalViolations(of: root, prefix: Self.prefix).isEmpty, "\(value)")
            #expect(InventoryValidator.softVerdict(try violations(text)) == "five-hour-limit", "\(value)")
        }
        for value: String? in [nil, "\"auto\"", "\"unlimited\"", "\"limited\""] {
            #expect(try violations(doc(account("cc", reserved: true), account("w", fiveHourLimit: value))).isEmpty,
                    "\(value ?? "없음")")
        }
    }

    /// 새 토큰은 규칙 우선 순서의 맨 끝이라, 같은 문서에 다른 연성 결함이 있으면 연성 판정은 그 앞 토큰이다.
    @Test func fiveHourLimitIsTheLastSoftRule() throws {
        let text = doc(account("w", fiveHourLimit: "\"none\""),
                       account("p", publishOnly: "\"yes\""))
        #expect(try violations(text) == [.init(reason: .publishOnly, account: "p"),
                                         .init(reason: .fiveHourLimit, account: "w")])
        #expect(InventoryValidator.softVerdict(try violations(text)) == "publish-only")
        let same = doc(account("w", publishOnly: "\"yes\"", fiveHourLimit: "1"))
        #expect(try violations(same) == [.init(reason: .publishOnly, account: "w"),
                                         .init(reason: .fiveHourLimit, account: "w")])
        #expect(InventoryValidator.softVerdict(try violations(same)) == "publish-only")
    }

    @Test func fiveHourLimitIsReadTotally() throws {
        func read(_ value: String?) throws -> InventoryAccount {
            let root = try CanonJSON.parse(Data(InventoryFixture.account("w", Self.prefix + "w",
                                                                         fiveHourLimit: value).utf8))
            guard case .object(let object) = root else { throw InventoryReadFailure() }
            return try #require(InventoryAccount(object))
        }
        #expect(try read("\"unlimited\"").fiveHourLimit == .unlimited)
        #expect(try read("\"limited\"").fiveHourLimit == .limited)
        #expect(try read("\"auto\"").fiveHourLimit == .auto)
        // 키 없음·결함 값은 모두 자동이고, 결함 값도 항목을 만든다.
        for value: String? in [nil, "\"none\"", "\"UNLIMITED\"", "true", "1", "null", "{}"] {
            #expect(try read(value).fiveHourLimit == .auto, "\(value ?? "없음")")
        }
    }

    @Test func lendingValueOutsideAutoOffIsSoft() throws {
        for value in ["\"on\"", "\"AUTO\"", "\"\"", "true", "1", "null", "{}", "[]"] {
            let text = doc(account("cc", reserved: true, lending: value))
            #expect(try violations(text) == [.init(reason: .interactiveLending, account: "cc")], "\(value)")
            #expect(try verdict(text) == "ok", "\(value)")
            let root = try CanonJSON.parse(Data(text.utf8))
            #expect(InventoryValidator.fatalViolations(of: root, prefix: Self.prefix).isEmpty, "\(value)")
        }
        for value in ["\"auto\"", "\"off\""] {
            #expect(try violations(doc(account("cc", reserved: true, lending: value))).isEmpty, "\(value)")
        }
    }

    @Test func autoOnUnreservedRowIsSoftButOffIsNot() throws {
        let text = doc(account("work", unattended: "enabled", lending: "\"auto\""))
        #expect(try violations(text) == [.init(reason: .lendingNotReserved, account: "work")])
        #expect(InventoryValidator.softVerdict(try violations(text)) == "lending-not-reserved")
        #expect(try violations(doc(account("work", unattended: "enabled", lending: "\"off\""))).isEmpty)
    }

    /// 연성 토큰은 치명 토큰 뒤, 같은 규칙 우선 순서다. 구조가 깨진 문서에는 연성 판정이 없다.
    @Test func softRulesFollowFatalRulesInRuleOrder() throws {
        let text = doc(account("work", unattended: "enabled", lending: "\"auto\""),
                       account("cc", reserved: true, lending: "\"bogus\""),
                       account("bad", "/elsewhere/.claude-bad"))
        #expect(try violations(text) == [.init(reason: .configDirPrefix, account: "bad"),
                                         .init(reason: .interactiveLending, account: "cc"),
                                         .init(reason: .lendingNotReserved, account: "work")])
        #expect(InventoryValidator.softVerdict(try violations(text)) == "interactive-lending")
        #expect(try violations(doc("1", account("cc", reserved: true, lending: "true")))
                == [.init(reason: .accountNotObject, account: "#0")])
    }

    @Test func lendingIsReadTotally() throws {
        func read(_ lending: String?, reserved: Bool = true, unattended: String = "disabled") throws -> InventoryAccount {
            let root = try CanonJSON.parse(Data(InventoryFixture.account("cc", Self.prefix + "cc", reserved: reserved,
                                                                         unattended: unattended, lending: lending).utf8))
            guard case .object(let object) = root else { throw InventoryReadFailure() }
            return try #require(InventoryAccount(object))
        }
        #expect(try read("\"auto\"").interactiveLending == .auto)
        for value: String? in [nil, "\"off\"", "\"on\"", "\"AUTO\"", "true", "null", "7"] {
            #expect(try read(value).interactiveLending == .off, "\(value ?? "없음")")
            #expect(try !read(value).isLendingEnrolled, "\(value ?? "없음")")
        }
        #expect(try read("\"auto\"").isLendingEnrolled)
        #expect(try !read("\"auto\"", reserved: false).isLendingEnrolled)
        #expect(try !read("\"auto\"", unattended: "draining").isLendingEnrolled)
        #expect(try !read("\"auto\"", reserved: false, unattended: "enabled").isLendingEnrolled)
    }

    private struct InventoryReadFailure: Error {}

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

    /// 실행 임대 표는 cc-lane 의 상태 디렉터리에 있고 cc-cmds 의 상태 디렉터리 아래가 아니다.
    @Test func environmentResolvesRunnerLeasesOutsideCCCmds() throws {
        let plain = try InventoryEnvironment.resolve(home: "/h", xdgConfigHome: nil, xdgStateHome: nil)
        #expect(plain.runnerLeasesDirectory.path == "/h/.local/state/cc-lane/leases")
        let custom = try InventoryEnvironment.resolve(home: "/h", xdgConfigHome: "/c", xdgStateHome: "/s")
        #expect(custom.runnerLeasesDirectory.path == "/s/cc-lane/leases")
        for environment in [plain, custom] {
            let ccCmds = environment.ccCmdsStateDirectory.path + "/"
            #expect(!environment.runnerLeasesDirectory.path.hasPrefix(ccCmds))
            #expect(environment.runnerLeasesDirectory != environment.leasesDirectory)
        }
    }

    /// 넷째 인자를 주지 않으면 라우터 임대 표의 형제 `runner-leases` 다 — 시험이 넘긴 루트 밖으로 나가지 않는다.
    @Test func environmentDefaultsRunnerLeasesToRouterSibling() {
        let leases = URL(fileURLWithPath: "/t/state/pace/leases", isDirectory: true)
        let environment = InventoryEnvironment(home: "/h", inventoryFile: URL(fileURLWithPath: "/t/accounts.json"),
                                               leasesDirectory: leases)
        #expect(environment.runnerLeasesDirectory.path == "/t/state/pace/runner-leases")
        let explicit = URL(fileURLWithPath: "/t/elsewhere", isDirectory: true)
        let given = InventoryEnvironment(home: "/h", inventoryFile: URL(fileURLWithPath: "/t/accounts.json"),
                                         leasesDirectory: leases, runnerLeasesDirectory: explicit)
        #expect(given.runnerLeasesDirectory == explicit)
    }

    /// 운영 코드에서 환경을 직접 짓는 곳은 ``InventoryEnvironment/resolve(home:xdgConfigHome:xdgStateHome:)`` 하나다.
    /// 다른 곳이 넷째 인자 없이 지으면 실행 임대 표가 cc-lane 의 상태 디렉터리 대신 기본값의 형제 경로로 간다.
    @Test func onlyEnvironmentFileConstructsEnvironment() throws {
        let needle = "Inventory" + "Environment("
        let sources = packageRootDirectory().appendingPathComponent("Sources", isDirectory: true)
        let enumerator = try #require(FileManager.default.enumerator(atPath: sources.path))
        var scanned = 0
        var hits: [String] = []
        while let relative = enumerator.nextObject() as? String {
            guard relative.hasSuffix(".swift") else { continue }
            scanned += 1
            let text = try String(contentsOf: sources.appendingPathComponent(relative), encoding: .utf8)
            if text.contains(needle) { hits.append(URL(fileURLWithPath: relative).lastPathComponent) }
        }
        #expect(scanned > 100, "소스를 다 찾지 못했다: \(scanned)")
        #expect(hits == ["InventoryEnvironment.swift"])
    }
}
