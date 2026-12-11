import Testing
import Foundation
import Darwin
@testable import CCLaneKit

/// 인벤토리 수명주기 — add·list·check·set·retire. 홈·XDG 루트·임대 표가 전부 임시 디렉터리다.
@Suite struct AccountLifecycleTests {
    private let trash = FixtureTrash()

    private func fixture() throws -> InventoryFixture { try InventoryFixture(trash: trash) }

    /// 거부된 변형이 파일을 바꾸지 않았는지 보려고, 던진 오류와 함께 전후 바이트를 돌려준다.
    private func refusal(_ fixture: InventoryFixture,
                         _ body: () throws(InventoryError) -> Void) throws -> InventoryError? {
        let before = try fixture.bytes()
        var caught: InventoryError?
        do throws(InventoryError) { try body() } catch { caught = error }
        #expect(try fixture.bytes() == before, "거부된 변형이 파일을 바꿨다")
        return caught
    }

    // MARK: - add

    @Test func addWritesOwnerOnlyInventoryWithEnvelopeAndFieldOrder() throws {
        let f = try fixture()
        let result = try f.lifecycle().add(AccountAddRequest(id: "work"))

        #expect(result.account.id == "work")
        #expect(result.account.configDir == f.home + "/.claude-work")
        #expect(result.account.label == "work")
        #expect(result.account.unattended == .disabled)
        #expect(!result.account.interactiveReserved)
        #expect(result.account.addedAt == "2026-09-26T10:00:00Z")
        #expect(result.provisioning?.status == .clean)

        #expect(try f.permissions(f.inventory.path) == 0o600)
        #expect(try f.permissions(f.environment.inventoryDirectory.path) == 0o700)
        let bytes = try #require(try f.bytes())
        #expect(bytes.last == 0x0A)
        guard case .object(let envelope) = try f.root(),
              case .present(.array(let accounts)) = envelope.get("accounts"),
              case .object(let object)? = accounts.first
        else { Issue.record("봉투가 아니다"); return }
        #expect(envelope.keys == ["schema", "accounts"])
        #expect(envelope.get("schema") == .present(.mint("cc-lane-accounts v1")))
        #expect(object.keys == ["id", "config_dir", "label", "interactive_reserved", "unattended", "added_at"])
        #expect(InventoryValidator.violations(of: try f.root(), prefix: f.prefix).isEmpty)

        // 원자적 기록의 임시 파일이 남지 않는다.
        let names = try FileManager.default.contentsOfDirectory(atPath: f.environment.inventoryDirectory.path).sorted()
        #expect(names == [".accounts.json.lock", "accounts.json"])

        // 계정 디렉터리는 소유자 전용이고 공유 링크 여섯이 원본의 절대 경로를 가리킨다.
        let layout = AccountHomeLayout(home: URL(fileURLWithPath: f.home))
        let dirID = try #require(AccountDirID("work"))
        #expect(try f.permissions(layout.accountDirectory(dirID).path) == 0o700)
        for item in SharedItem.allCases {
            let destination = try FileManager.default.destinationOfSymbolicLink(
                atPath: layout.linkLocation(item, in: dirID).path)
            #expect(destination == layout.source(item).path)
        }
    }

    @Test func addAppendsInDocumentOrderAndKeepsOptions() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        try FileManager.default.createDirectory(atPath: f.accountDirectory("cc"), withIntermediateDirectories: true)
        _ = try engine.add(AccountAddRequest(id: "work", label: "업무", unattended: .enabled))
        let human = try engine.add(AccountAddRequest(id: "cc", configDir: f.accountDirectory("cc"),
                                                     interactiveReserved: true))
        #expect(human.provisioning == nil)
        #expect(human.account.unattended == .disabled)
        let listing = try engine.list()
        #expect(listing.present)
        #expect(listing.violations.isEmpty)
        #expect(listing.accounts.map(\.id) == ["work", "cc"])
        #expect(listing.accounts[0].label == "업무")
        #expect(listing.accounts[0].unattended == .enabled)
    }

    // 쓰기 쪽에서 세 불변식 각각: 위반을 만드는 add 는 거부되고 파일 바이트는 그대로다.

    @Test func addRefusesInvariantOnePrefixTrailingSlashAndControl() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        _ = try engine.add(AccountAddRequest(id: "work"))
        let cases: [(String, InventoryReason)] = [
            ("/elsewhere/.claude-x", .configDirPrefix),
            (f.accountDirectory("x") + "/", .configDirTrailingSlash),
            (f.accountDirectory("x") + "\n", .configDirControl),
        ]
        for (configDir, reason) in cases {
            let error = try refusal(f) { () throws(InventoryError) in
                _ = try engine.add(AccountAddRequest(id: "x", configDir: configDir))
            }
            #expect(error == .wouldViolate([.init(reason: reason, account: "x")]), "\(reason)")
        }
    }

    @Test func addRefusesInvariantTwoDuplicates() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        _ = try engine.add(AccountAddRequest(id: "work"))
        let sameID = try refusal(f) { () throws(InventoryError) in
            _ = try engine.add(AccountAddRequest(id: "work", configDir: f.accountDirectory("work-2")))
        }
        #expect(sameID == .wouldViolate([.init(reason: .idDuplicate, account: "work")]))
        let sameDir = try refusal(f) { () throws(InventoryError) in
            _ = try engine.add(AccountAddRequest(id: "again", configDir: f.accountDirectory("work")))
        }
        #expect(sameDir == .wouldViolate([.init(reason: .configDirDuplicate, account: "again")]))
    }

    @Test func addRefusesInvariantThreeReservedMustBeDisabled() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        _ = try engine.add(AccountAddRequest(id: "work"))
        let error = try refusal(f) { () throws(InventoryError) in
            _ = try engine.add(AccountAddRequest(id: "solo", interactiveReserved: true, unattended: .enabled))
        }
        #expect(error == .wouldViolate([.init(reason: .reservedNotDisabled, account: "solo")]))
        // 거부는 디렉터리를 준비하기 전에 났다.
        #expect(!FileManager.default.fileExists(atPath: f.accountDirectory("solo")))
    }

    @Test func addRefusesUnsafeIDsBeforeTouchingDisk() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        let reserved = try refusal(f) { () throws(InventoryError) in _ = try engine.add(AccountAddRequest(id: "shared")) }
        #expect(reserved == .wouldViolate([.init(reason: .configDirReserved, account: "shared")]))
        let traversal = try refusal(f) { () throws(InventoryError) in _ = try engine.add(AccountAddRequest(id: "../x")) }
        #expect(traversal == .wouldViolate([.init(reason: .idCharset, account: "../x"),
                                            .init(reason: .configDirName, account: "../x")]))
        #expect(try f.bytes() == nil)
    }

    @Test func addWithConfigDirRequiresARealDirectory() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        let missing = try refusal(f) { () throws(InventoryError) in
            _ = try engine.add(AccountAddRequest(id: "cc", configDir: f.accountDirectory("cc"), interactiveReserved: true))
        }
        #expect(missing == .configDirNotADirectory(f.accountDirectory("cc")))
        try FileManager.default.createDirectory(atPath: f.accountDirectory("real"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: f.accountDirectory("cc"),
                                                   withDestinationPath: f.accountDirectory("real"))
        let link = try refusal(f) { () throws(InventoryError) in
            _ = try engine.add(AccountAddRequest(id: "cc", configDir: f.accountDirectory("cc"), interactiveReserved: true))
        }
        #expect(link == .configDirNotADirectory(f.accountDirectory("cc")))
    }

    // 사람의 대화형 디렉터리와 공유 원본은 이름으로 예약된다 — 예약 플래그 없이는 인벤토리에 오르지 않는다.

    @Test func humanDirectoryRequiresTheReservedFlag() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        try FileManager.default.createDirectory(atPath: f.accountDirectory("cc"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: f.accountDirectory("CC"), withIntermediateDirectories: true)
        for configDir in [f.accountDirectory("cc"), f.accountDirectory("CC")] {
            let plain = try refusal(f) { () throws(InventoryError) in
                _ = try engine.add(AccountAddRequest(id: "human", configDir: configDir))
            }
            #expect(plain == .wouldViolate([.init(reason: .configDirReserved, account: "human")]), "\(configDir)")
        }
        #expect(try f.bytes() == nil)

        let human = try engine.add(AccountAddRequest(id: "human", configDir: f.accountDirectory("cc"),
                                                     interactiveReserved: true))
        #expect(human.account.unattended == .disabled && human.account.interactiveReserved)
        #expect(human.provisioning == nil && !human.driftInspected)

        let unreserve = try refusal(f) { () throws(InventoryError) in
            _ = try engine.set(id: "human", interactiveReserved: false)
        }
        #expect(unreserve == .wouldViolate([.init(reason: .configDirReserved, account: "human")]))
    }

    @Test func sharedSourceAndEscapingNamesAreNeverAccounts() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        for reserved in [false, true] {
            let shared = try refusal(f) { () throws(InventoryError) in
                _ = try engine.add(AccountAddRequest(id: "s", configDir: f.accountDirectory("shared"),
                                                     interactiveReserved: reserved))
            }
            #expect(shared == .wouldViolate([.init(reason: .configDirReserved, account: "s")]), "\(reserved)")
        }
        let escaping = try refusal(f) { () throws(InventoryError) in
            _ = try engine.add(AccountAddRequest(id: "x", configDir: f.accountDirectory("x/../.claude-cc"),
                                                 interactiveReserved: true))
        }
        #expect(escaping == .wouldViolate([.init(reason: .configDirName, account: "x")]))
        #expect(try f.bytes() == nil)
    }

    /// 준비 경로(`--config-dir` 없음)의 `cc`: 예약 플래그가 없으면 불변식이, 있으면 디렉터리 이름 검사가 거부한다.
    @Test func provisionPathRefusesReservedNames() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        let plain = try refusal(f) { () throws(InventoryError) in _ = try engine.add(AccountAddRequest(id: "cc")) }
        #expect(plain == .wouldViolate([.init(reason: .configDirReserved, account: "cc")]))
        let flagged = try refusal(f) { () throws(InventoryError) in
            _ = try engine.add(AccountAddRequest(id: "cc", interactiveReserved: true))
        }
        #expect(flagged == .invalidAccountID("cc"))
        #expect(!FileManager.default.fileExists(atPath: f.accountDirectory("cc")))
    }

    /// 채택한 디렉터리에는 무인 사용 안내를 내지 않는다. 준비한 디렉터리에만 낸다.
    @Test func addGuidanceSeparatesAdoptedFromProvisioned() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        let provisioned = AccountGuidance.added(try engine.add(AccountAddRequest(id: "work")))
        #expect(provisioned.count == 1 && provisioned[0].contains("--unattended enabled"))

        try FileManager.default.createDirectory(atPath: f.accountDirectory("cc"), withIntermediateDirectories: true)
        let adopted = AccountGuidance.added(try engine.add(AccountAddRequest(id: "human", configDir: f.accountDirectory("cc"),
                                                                             interactiveReserved: true)))
        #expect(adopted.count == 1)
        #expect(adopted[0].hasPrefix("채택함:") && adopted[0].contains("드리프트 검사 대상이 아니다"))
        #expect(!adopted.joined().contains("--unattended enabled"))

        try FileManager.default.createDirectory(atPath: f.accountDirectory("team"), withIntermediateDirectories: true)
        let standard = AccountGuidance.added(try engine.add(AccountAddRequest(id: "team", configDir: f.accountDirectory("team"))))
        #expect(standard.count == 1 && standard[0].contains("드리프트를 본다"))
        #expect(!standard.joined().contains("--unattended enabled"))
    }

    // MARK: - set

    @Test func setMovesThroughStatesAndRefusesReservedEnable() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        _ = try engine.add(AccountAddRequest(id: "work"))
        #expect(try engine.set(id: "work", unattended: .enabled).unattended == .enabled)
        #expect(try engine.set(id: "work", unattended: .draining).unattended == .draining)
        #expect(try engine.set(id: "work", label: "옛 업무").label == "옛 업무")

        let reserve = try refusal(f) { () throws(InventoryError) in
            _ = try engine.set(id: "work", interactiveReserved: true)
        }
        #expect(reserve == .wouldViolate([.init(reason: .reservedNotDisabled, account: "work")]))
        let both = try engine.set(id: "work", unattended: .disabled, interactiveReserved: true)
        #expect(both.interactiveReserved && both.unattended == .disabled)
        let enable = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "work", unattended: .enabled) }
        #expect(enable == .wouldViolate([.init(reason: .reservedNotDisabled, account: "work")]))

        let unknown = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "nobody", label: "x") }
        #expect(unknown == .unknownAccount("nobody"))
        let nothing = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "work") }
        #expect(nothing == .nothingToSet)
    }

    /// 구조는 멀쩡하고 불변식만 어긴 문서는 그 위반을 고치는 set 으로 회복된다. 모르는 키는 남는다.
    @Test func setRecoversInvariantViolationAndKeepsUnknownKeys() throws {
        let f = try fixture()
        try f.write("""
            {"schema": "cc-lane-accounts v1", "note": "keep", "accounts": [{"id": "cc", "config_dir": "\(f.accountDirectory("cc"))", \
            "label": "cc", "interactive_reserved": true, "unattended": "enabled", "added_at": "x", "extra": [1, 2]}]}
            """)
        let engine = f.lifecycle()
        #expect(engine.check().state == .checked(violations: [.init(reason: .reservedNotDisabled, account: "cc")],
                                                 routerVerdict: "reserved-not-disabled"))
        // 다른 필드만 바꾸는 변형은 위반을 고치지 못하므로 쓰지 않는다.
        let label = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "cc", label: "사람") }
        #expect(label == .wouldViolate([.init(reason: .reservedNotDisabled, account: "cc")]))

        _ = try engine.set(id: "cc", unattended: .disabled)
        #expect(engine.check().isValid)
        guard case .object(let envelope) = try f.root(),
              case .present(.array(let accounts)) = envelope.get("accounts"),
              case .object(let object)? = accounts.first
        else { Issue.record("봉투가 아니다"); return }
        #expect(envelope.keys == ["schema", "note", "accounts"])
        #expect(object.keys.last == "extra")
    }

    // MARK: - set --interactive-lending

    /// 예약 cc 하나와 무인 허용 계정 하나를 둔 인벤토리.
    private func lendingFixture() throws -> (InventoryFixture, AccountLifecycle) {
        let f = try fixture()
        let engine = f.lifecycle()
        _ = try engine.add(AccountAddRequest(id: "work", unattended: .enabled))
        try FileManager.default.createDirectory(atPath: f.accountDirectory("cc"), withIntermediateDirectories: true)
        _ = try engine.add(AccountAddRequest(id: "cc", configDir: f.accountDirectory("cc"), interactiveReserved: true))
        return (f, engine)
    }

    /// 파일에 쓰인 `interactive_lending` 값. 키가 없으면 `nil`.
    private func storedLending(_ f: InventoryFixture, _ id: String) throws -> JSONValue? {
        try storedValue(f, id, "interactive_lending")
    }

    /// 파일에 쓰인 계정 `id` 의 `key` 값. 키가 없으면 `nil`.
    private func storedValue(_ f: InventoryFixture, _ id: String, _ key: String) throws -> JSONValue? {
        try storedAccount(f, id).flatMap { object in
            if case .present(let value) = object.get(key) { return value }
            return nil
        }
    }

    /// 파일에 쓰인 계정 `id` 의 객체.
    private func storedAccount(_ f: InventoryFixture, _ id: String) throws -> JSONObject? {
        guard case .object(let envelope) = try f.root(),
              case .present(.array(let accounts)) = envelope.get("accounts")
        else { return nil }
        for case .object(let object) in accounts {
            guard case .present(.string(let value)) = object.get("id"), value.value == id else { continue }
            return object
        }
        return nil
    }

    @Test func setInteractiveLendingWritesTheKeyOnReservedRow() throws {
        let (f, engine) = try lendingFixture()
        #expect(try storedLending(f, "cc") == nil)

        let on = try engine.set(id: "cc", interactiveLending: .auto)
        #expect(on.interactiveLending == .auto && on.isLendingEnrolled)
        #expect(try storedLending(f, "cc") == .mint("auto"))
        #expect(try engine.list().accounts.first { $0.id == "cc" }?.isLendingEnrolled == true)

        let off = try engine.set(id: "cc", interactiveLending: .off)
        #expect(off.interactiveLending == .off && !off.isLendingEnrolled)
        #expect(try storedLending(f, "cc") == .mint("off"))
        #expect(engine.check().isValid)
        #expect(InventoryValidator.violations(of: try f.root(), prefix: f.prefix).isEmpty)
    }

    @Test func setAutoOnUnreservedRowIsRefused() throws {
        let (f, engine) = try lendingFixture()
        let refused = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "work", interactiveLending: .auto) }
        #expect(refused == .wouldViolate([.init(reason: .lendingNotReserved, account: "work")]))
        #expect(try storedLending(f, "work") == nil)
        // off 는 예약이 아닌 행에도 쓸 수 있다.
        #expect(try engine.set(id: "work", interactiveLending: .off).interactiveLending == .off)
    }

    /// 손으로 넣은 연성 결함은 읽는 쪽을 닫지 않지만, 쓰는 쪽은 결함을 지우는 변경만 받는다.
    @Test func softFaultBlocksOtherWritesUntilCleared() throws {
        let (f, engine) = try lendingFixture()
        try f.write(InventoryFixture.document([
            InventoryFixture.account("work", f.accountDirectory("work"), unattended: "enabled"),
            InventoryFixture.account("cc", f.accountDirectory("cc"), reserved: true, lending: "\"on\""),
        ]))

        let report = engine.check()
        #expect(report.isValid)
        #expect(report.state == .checked(violations: [.init(reason: .interactiveLending, account: "cc")],
                                         routerVerdict: "ok"))
        let listing = try engine.list()
        #expect(listing.accounts.map(\.id) == ["work", "cc"])
        #expect(listing.accounts.last?.interactiveLending == .off)
        #expect(listing.violations == [.init(reason: .interactiveLending, account: "cc")])

        let label = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "work", label: "업무") }
        #expect(label == .wouldViolate([.init(reason: .interactiveLending, account: "cc")]))

        _ = try engine.set(id: "cc", interactiveLending: .off)
        #expect(try storedLending(f, "cc") == .mint("off"))
        #expect(engine.check().state == .checked(violations: [], routerVerdict: "ok"))
        #expect(try engine.set(id: "work", label: "업무").label == "업무")
    }

    /// 예약 해제와 예약 + 무인 허용 거부는 등록과 무관하게 그대로다.
    @Test func existingReservedRefusalsHoldWhenEnrolled() throws {
        let (f, engine) = try lendingFixture()
        _ = try engine.set(id: "cc", interactiveLending: .auto)
        let enable = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "cc", unattended: .enabled) }
        #expect(enable == .wouldViolate([.init(reason: .reservedNotDisabled, account: "cc")]))
        let release = try refusal(f) { () throws(InventoryError) in
            _ = try engine.set(id: "cc", interactiveReserved: false)
        }
        guard case .wouldViolate(let violations)? = release else { Issue.record("예약 해제는 거부돼야 한다"); return }
        #expect(violations.contains(.init(reason: .configDirReserved, account: "cc")))
        #expect(violations.contains(.init(reason: .lendingNotReserved, account: "cc")))
    }

    // MARK: - 발행 전용 행

    @Test func addPublishOnlyWritesSeventhKeyAndPlainAddDoesNot() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        let result = try engine.add(AccountAddRequest(id: "pub", publishOnly: true))
        #expect(result.account.publishOnly && result.account.isPublishOnly)
        #expect(result.account.unattended == .disabled && !result.account.interactiveReserved)
        let pub = try #require(try storedAccount(f, "pub"))
        #expect(pub.keys == ["id", "config_dir", "label", "interactive_reserved", "unattended", "added_at",
                             "publish_only"])
        #expect(pub.get("publish_only") == .present(.mint(true)))

        let plain = try engine.add(AccountAddRequest(id: "work"))
        #expect(!plain.account.publishOnly && !plain.account.isPublishOnly)
        let work = try #require(try storedAccount(f, "work"))
        #expect(work.keys == ["id", "config_dir", "label", "interactive_reserved", "unattended", "added_at"])
        #expect(InventoryValidator.violations(of: try f.root(), prefix: f.prefix).isEmpty)
        #expect(try engine.list().accounts.map(\.isPublishOnly) == [true, false])
    }

    /// 끄면 키를 지우지 않고 `false` 를 쓴다.
    @Test func setPublishOnlyTurnsOnAndOff() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        _ = try engine.add(AccountAddRequest(id: "pub"))
        #expect(try storedValue(f, "pub", "publish_only") == nil)

        let on = try engine.set(id: "pub", publishOnly: true)
        #expect(on.publishOnly && on.isPublishOnly)
        #expect(try storedValue(f, "pub", "publish_only") == .mint(true))

        let off = try engine.set(id: "pub", publishOnly: false)
        #expect(!off.publishOnly && !off.isPublishOnly)
        #expect(try storedValue(f, "pub", "publish_only") == .mint(false))
        #expect(engine.check().state == .checked(violations: [], routerVerdict: "ok"))
    }

    /// 발행 전용 행에 무인 사용·대여 auto·예약을 거는 변경은 거부되고 파일은 그대로다.
    @Test func setRefusesBreakingPublishOnlyIsolation() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        _ = try engine.add(AccountAddRequest(id: "pub", publishOnly: true))

        let enable = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "pub", unattended: .enabled) }
        #expect(enable == .wouldViolate([.init(reason: .publishNotIsolated, account: "pub")]))
        let reserve = try refusal(f) { () throws(InventoryError) in
            _ = try engine.set(id: "pub", interactiveReserved: true)
        }
        #expect(reserve == .wouldViolate([.init(reason: .publishNotIsolated, account: "pub")]))
        let lend = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "pub", interactiveLending: .auto) }
        #expect(lend == .wouldViolate([.init(reason: .lendingNotReserved, account: "pub"),
                                       .init(reason: .publishNotIsolated, account: "pub")]))
        // 표시를 켠 채 무인 행으로 올리는 변경도 같은 거부다.
        _ = try engine.add(AccountAddRequest(id: "work", unattended: .enabled))
        let mark = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "work", publishOnly: true) }
        #expect(mark == .wouldViolate([.init(reason: .publishNotIsolated, account: "work")]))
    }

    /// 발행 전용 행에는 두 갈래 모두 무인 사용 안내 대신 같은 계정으로 로그인하라는 안내를 낸다.
    @Test func addGuidanceForPublishOnlyRow() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        let provisioned = AccountGuidance.added(try engine.add(AccountAddRequest(id: "pub", publishOnly: true)))
        #expect(provisioned == ["다음: 사람이 \(f.accountDirectory("pub")) 안에서 같은 계정(cc)으로 로그인한다 — "
                                + "발행 전용 행이라 무인 사용은 켜지 않는다"])

        try FileManager.default.createDirectory(atPath: f.accountDirectory("pub2"), withIntermediateDirectories: true)
        let adopted = AccountGuidance.added(try engine.add(AccountAddRequest(id: "pub2", configDir: f.accountDirectory("pub2"),
                                                                             publishOnly: true)))
        #expect(adopted.count == 2)
        #expect(adopted[0].hasPrefix("채택함:") && adopted[0].contains("드리프트를 본다"))
        #expect(adopted[1] == "다음: 사람이 \(f.accountDirectory("pub2")) 안에서 같은 계정(cc)으로 로그인한다 — "
                + "발행 전용 행이라 무인 사용은 켜지 않는다")
        #expect(!(provisioned + adopted).joined().contains("--unattended enabled"))
    }

    /// 퇴역은 표시를 먼저 끈다 — 켠 채 `draining` 으로 바꾸는 변경은 거부된다.
    @Test func publishOnlyRowRetiresAfterTheMarkIsOff() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        _ = try engine.add(AccountAddRequest(id: "pub", publishOnly: true))
        let drain = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "pub", unattended: .draining) }
        #expect(drain == .wouldViolate([.init(reason: .publishNotIsolated, account: "pub")]))

        _ = try engine.set(id: "pub", publishOnly: false)
        #expect(try engine.set(id: "pub", unattended: .draining).unattended == .draining)
        #expect(try engine.retire(id: "pub").account.id == "pub")
        #expect(try engine.list().accounts.isEmpty)
    }

    // MARK: - 5시간 한도 지정

    /// `auto` 가 아닐 때만 `five_hour_limit` 를 맨 끝 키로 싣는다.
    @Test func addFiveHourLimitWritesTheKeyOnlyWhenNotAuto() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        let unlimited = try engine.add(AccountAddRequest(id: "free", fiveHourLimit: .unlimited))
        #expect(unlimited.account.fiveHourLimit == .unlimited)
        let free = try #require(try storedAccount(f, "free"))
        #expect(free.keys == ["id", "config_dir", "label", "interactive_reserved", "unattended", "added_at",
                              "five_hour_limit"])
        #expect(free.get("five_hour_limit") == .present(.mint("unlimited")))

        let limited = try engine.add(AccountAddRequest(id: "capped", publishOnly: true, fiveHourLimit: .limited))
        #expect(limited.account.fiveHourLimit == .limited)
        let capped = try #require(try storedAccount(f, "capped"))
        #expect(capped.keys == ["id", "config_dir", "label", "interactive_reserved", "unattended", "added_at",
                                "publish_only", "five_hour_limit"])
        #expect(capped.get("five_hour_limit") == .present(.mint("limited")))

        let auto = try engine.add(AccountAddRequest(id: "work", fiveHourLimit: .auto))
        #expect(auto.account.fiveHourLimit == .auto)
        let work = try #require(try storedAccount(f, "work"))
        #expect(work.keys == ["id", "config_dir", "label", "interactive_reserved", "unattended", "added_at"])
        #expect(InventoryValidator.violations(of: try f.root(), prefix: f.prefix).isEmpty)
        #expect(try engine.list().accounts.map(\.fiveHourLimit) == [.unlimited, .limited, .auto])
    }

    /// `auto` 까지 받은 값을 그대로 쓰고 키를 지우지 않으며, 다른 키는 그대로다.
    @Test func setFiveHourLimitWritesEveryValueAndKeepsOtherKeys() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        _ = try engine.add(AccountAddRequest(id: "pub", label: "발행", publishOnly: true))
        #expect(try storedValue(f, "pub", "five_hour_limit") == nil)
        let before = try #require(try storedAccount(f, "pub"))

        let on = try engine.set(id: "pub", fiveHourLimit: .unlimited)
        #expect(on.fiveHourLimit == .unlimited && on.isPublishOnly && on.label == "발행")
        #expect(try storedValue(f, "pub", "five_hour_limit") == .mint("unlimited"))
        #expect(try engine.set(id: "pub", fiveHourLimit: .limited).fiveHourLimit == .limited)
        #expect(try storedValue(f, "pub", "five_hour_limit") == .mint("limited"))

        let auto = try engine.set(id: "pub", fiveHourLimit: .auto)
        #expect(auto.fiveHourLimit == .auto)
        #expect(try storedValue(f, "pub", "five_hour_limit") == .mint("auto"))
        let after = try #require(try storedAccount(f, "pub"))
        #expect(after.keys == before.keys + ["five_hour_limit"])
        for key in before.keys { #expect(after.get(key) == before.get(key), "\(key)") }
        #expect(engine.check().state == .checked(violations: [], routerVerdict: "ok"))
    }

    /// 손으로 넣은 `five_hour_limit` 결함이 남은 인벤토리에서는 그 결함을 지우는 변경만 통과한다.
    @Test func fiveHourLimitFaultBlocksOtherWritesUntilCleared() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        try f.write(InventoryFixture.document([
            InventoryFixture.account("work", f.accountDirectory("work"), unattended: "enabled",
                                     fiveHourLimit: "\"none\""),
        ]))
        let listing = try engine.list()
        #expect(listing.accounts.first?.fiveHourLimit == .auto)
        #expect(listing.violations == [.init(reason: .fiveHourLimit, account: "work")])
        #expect(engine.check().isValid)

        let label = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "work", label: "업무") }
        #expect(label == .wouldViolate([.init(reason: .fiveHourLimit, account: "work")]))

        #expect(try engine.set(id: "work", fiveHourLimit: .unlimited).fiveHourLimit == .unlimited)
        #expect(engine.check().state == .checked(violations: [], routerVerdict: "ok"))
        #expect(try engine.set(id: "work", label: "업무").label == "업무")
    }

    @Test func mutationsRefuseBrokenOrUnreadableDocuments() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        try f.write("{\"schema\": \"cc-lane-accounts v2\", \"accounts\": []}\n")
        let schema = try refusal(f) { () throws(InventoryError) in _ = try engine.add(AccountAddRequest(id: "work")) }
        #expect(schema == .invalid(path: f.inventory.path, violations: [.init(reason: .schema, account: nil)]))
        #expect(!FileManager.default.fileExists(atPath: f.accountDirectory("work")))

        try f.write("{not json")
        let garbage = try refusal(f) { () throws(InventoryError) in _ = try engine.set(id: "work", label: "x") }
        guard case .unreadable(let path, _)? = garbage else { Issue.record("판독 불가로 거부돼야 한다"); return }
        #expect(path == f.inventory.path)
        #expect(throws: InventoryError.self) { try engine.list() }
    }

    @Test func heldLockTimesOutWithoutWriting() throws {
        let f = try fixture()
        let store = InventoryStore(file: f.inventory, prefix: f.prefix, lockBudget: .milliseconds(100))
        try FileManager.default.createDirectory(at: f.environment.inventoryDirectory, withIntermediateDirectories: true)
        let holder = open(store.lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        try #require(holder >= 0)
        defer { close(holder) }
        try #require(flock(holder, LOCK_EX | LOCK_NB) == 0)
        #expect(throws: InventoryError.lockTimedOut(path: store.lockFile.path)) {
            try store.mutate { (draft: inout InventoryDraft) throws(InventoryError) in draft.accounts = [] }
        }
        #expect(try f.bytes() == nil)
    }

    // MARK: - retire

    /// 은퇴할 수 있는 상태(`draining`, 준비된 디렉터리)의 계정 하나.
    private func drainingAccount(_ f: InventoryFixture, probe: FakeProcessProbe = FakeProcessProbe()) throws -> AccountLifecycle {
        let engine = f.lifecycle(probe)
        _ = try engine.add(AccountAddRequest(id: "work"))
        _ = try engine.add(AccountAddRequest(id: "other"))
        _ = try engine.set(id: "work", unattended: .draining)
        return engine
    }

    @Test func retireRefusesDirectoryHeldByLiveLease() throws {
        let f = try fixture()
        let start = try #require(ProcessFingerprint.wallClockSeconds(InventoryFixture.fingerprint))
        let engine = try drainingAccount(f, probe: FakeProcessProbe(alive: [501], starts: [501: start]))
        try f.writeLease(run: "20260926-0e084ae8", lineage: "S2#implement", configDir: f.accountDirectory("work"),
                         holders: [(501, InventoryFixture.fingerprint)])
        let error = try refusal(f) { () throws(InventoryError) in _ = try engine.retire(id: "work") }
        #expect(error == .retireLiveLease(id: "work", configDir: f.accountDirectory("work"),
                                          run: "20260926-0e084ae8", lineage: "S2#implement"))
        #expect(try engine.list().accounts.map(\.id) == ["work", "other"])
    }

    @Test func retireRefusesWhenLeaseTableIsUndecidable() throws {
        let f = try fixture()
        let engine = try drainingAccount(f)
        try FileManager.default.createDirectory(at: f.environment.leasesDirectory, withIntermediateDirectories: true)
        let broken = f.environment.leasesDirectory.appendingPathComponent("run-1+s2.lease")
        try Data("{not json".utf8).write(to: broken)
        let error = try refusal(f) { () throws(InventoryError) in _ = try engine.retire(id: "work") }
        guard case .retireUndecidable(let id, let configDir, let reason)? = error else {
            Issue.record("판정 불가로 거부돼야 한다: \(String(describing: error))"); return
        }
        #expect(id == "work" && configDir == f.accountDirectory("work"))
        #expect(reason.contains(broken.path + ".quarantine"))
    }

    /// 산 cc-lane 실행 임대가 디렉터리를 쥐고 있으면 라우터 임대가 없어도 은퇴하지 않는다.
    @Test func retireRefusesDirectoryHeldByLiveRunnerLease() throws {
        let f = try fixture()
        let start = InventoryFixture.bootEpoch + 100
        let engine = try drainingAccount(f, probe: FakeProcessProbe(alive: [601], starts: [601: start]))
        try f.writeRunnerLease(id: "0123456789abcdef0123456789abcdef", account: "renamed",
                               configDir: f.accountDirectory("work"), holders: [(601, start)], label: "nightly")
        let error = try refusal(f) { () throws(InventoryError) in _ = try engine.retire(id: "work") }
        #expect(error == .retireLiveRunnerLease(id: "work", configDir: f.accountDirectory("work"),
                                                lease: "0123456789abcdef0123456789abcdef", label: "nightly"))
        #expect(try engine.list().accounts.map(\.id) == ["work", "other"])
    }

    /// 깨진 실행 임대 표는 그 파일의 격리 명령을 담은 판정 불가 거부다.
    @Test func retireRefusesWhenRunnerTableIsUndecidable() throws {
        let f = try fixture()
        let engine = try drainingAccount(f)
        let broken = try f.writeRunnerFile("0123456789abcdef0123456789abcdef.json", "{not json", modified: Date(
            timeIntervalSince1970: TimeInterval(InventoryFixture.bootEpoch + 60)))
        let error = try refusal(f) { () throws(InventoryError) in _ = try engine.retire(id: "work") }
        #expect(error == .retireUndecidable(id: "work", configDir: f.accountDirectory("work"),
                                            reason: RunnerLeaseFault.entryUnreadable(path: broken.path).describe))
        #expect(try engine.list().accounts.map(\.id) == ["work", "other"])
    }

    @Test func retireRefusesReservedNonDrainingAndUnknown() throws {
        let f = try fixture()
        let engine = try drainingAccount(f)
        try FileManager.default.createDirectory(atPath: f.accountDirectory("cc"), withIntermediateDirectories: true)
        _ = try engine.add(AccountAddRequest(id: "cc", configDir: f.accountDirectory("cc"), interactiveReserved: true))
        let reserved = try refusal(f) { () throws(InventoryError) in _ = try engine.retire(id: "cc") }
        #expect(reserved == .retireReserved("cc"))
        let notDraining = try refusal(f) { () throws(InventoryError) in _ = try engine.retire(id: "other") }
        #expect(notDraining == .retireNotDraining(id: "other", state: "disabled"))
        let unknown = try refusal(f) { () throws(InventoryError) in _ = try engine.retire(id: "nobody") }
        #expect(unknown == .unknownAccount("nobody"))
    }

    /// 보유자가 모두 죽은 임대만 남았으면 은퇴한다. 인벤토리 항목만 빠지고 디렉터리는 남는다.
    @Test func retireRemovesEntryButKeepsDirectoryWhenHoldersAreDead() throws {
        let f = try fixture()
        let engine = try drainingAccount(f, probe: FakeProcessProbe(alive: []))
        try f.writeLease(run: "run-0", lineage: "S1", configDir: f.accountDirectory("work"),
                         holders: [(501, InventoryFixture.fingerprint), (502, InventoryFixture.fingerprint)])
        let result = try engine.retire(id: "work")
        #expect(result.account.id == "work")
        #expect(try engine.list().accounts.map(\.id) == ["other"])
        #expect(FileManager.default.fileExists(atPath: f.accountDirectory("work")))
        #expect(try f.permissions(f.inventory.path) == 0o600)
    }

    /// 은퇴 뒤 안내는 되돌릴 수 없는 정리를 「draining 전에 시작한 런이 모두 끝난 뒤」로 조건 짓는다.
    @Test func retireGuidanceConditionsCleanupOnEarlierRunsFinishing() throws {
        let f = try fixture()
        let engine = try drainingAccount(f)
        let lines = AccountGuidance.retired(try engine.retire(id: "work"))
        let text = lines.joined(separator: "\n")
        #expect(text.contains("draining 으로 바뀌기 전에 시작한"))
        #expect(text.contains("그런 런이 모두 끝난 뒤에"))
        #expect(text.contains(f.accountDirectory("work")))
        #expect(!text.contains("바로") && !text.contains("지금 "))
    }

    // MARK: - list · check

    @Test func listAndCheckReportAbsentInventory() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        let listing = try engine.list()
        #expect(!listing.present && listing.accounts.isEmpty)
        #expect(engine.check() == InventoryCheckReport(path: f.inventory.path, state: .absent, drift: []))
    }

    @Test func checkReportsUnreadableAndInvalid() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        try f.write("{not json")
        guard case .unreadable = engine.check().state else { Issue.record("판독 불가여야 한다"); return }
        try f.write(InventoryFixture.document([InventoryFixture.account("work", f.accountDirectory("work") + "/")]))
        let report = engine.check()
        #expect(report.state == .checked(violations: [.init(reason: .configDirTrailingSlash, account: "work")],
                                         routerVerdict: "config_dir-trailing-slash"))
        #expect(!report.isValid)
    }

    @Test func checkReportsDriftPerAccount() throws {
        let f = try fixture()
        let engine = f.lifecycle()
        _ = try engine.add(AccountAddRequest(id: "work"))
        _ = try engine.add(AccountAddRequest(id: "spare"))
        try FileManager.default.createDirectory(atPath: f.accountDirectory("cc"), withIntermediateDirectories: true)
        _ = try engine.add(AccountAddRequest(id: "cc", configDir: f.accountDirectory("cc"), interactiveReserved: true))

        let clean = engine.check()
        #expect(clean.isValid && !clean.hasDrift)
        #expect(clean.drift.map(\.status.isClean) == [true, true, false])
        guard case .notInspected = clean.drift[2].status else { Issue.record("사람 디렉터리는 검사 대상이 아니다"); return }

        // 설정 쓰기가 링크를 실물로 치환한 상태를 흉내 낸다.
        let settings = f.accountDirectory("spare") + "/settings.json"
        try FileManager.default.removeItem(atPath: settings)
        try Data("{}\n".utf8).write(to: URL(fileURLWithPath: settings))
        let drifted = engine.check()
        #expect(drifted.isValid && drifted.hasDrift)
        #expect(drifted.drift[1] == AccountDriftSummary(id: "spare", configDir: f.accountDirectory("spare"),
                                                         status: .drifted(findings: ["settings.json=replaced-file"])))
        #expect(drifted.drift[0].status == .clean)
    }
}

private extension AccountDriftStatus {
    var isClean: Bool { self == .clean }
}
