import Testing
import Foundation
@testable import CCLaneKit

/// 실행기 통로의 계정 판정 고정물. 사용량 문서와 인벤토리 계정을 짧게 만든다.
enum RunnerPickFixture {
    static let now: Int64 = 1_800_000_000

    /// 발행된 사용량 행 하나. 두 창은 `now` 10초 전에 관측했고 리셋은 아직 오지 않았다. 창 값이 `nil` 이면
    /// 그 창을 `null` 로 싣는다.
    static func row(_ id: String, configDir: String? = nil, org: String? = nil, login: String? = "ok",
                    five: Double?, seven: Double?, fiveUnlimited: Bool = false) -> String {
        func window(_ utilization: Double?, resets: Int64) -> String {
            guard let utilization else { return "null" }
            return "{\"utilization\": \(utilization), \"resets_at_epoch\": \(resets), "
                + "\"observed_at_epoch\": \(now - 10), \"source\": \"tracker\"}"
        }
        let orgField = org.map { "\"\($0)\"" } ?? "null"
        let loginField = login.map { "\"\($0)\"" } ?? "null"
        let limit = fiveUnlimited ? ", \"five_hour_limit\": {\"state\": \"unlimited\", \"source\": \"manual\"}" : ""
        return "{\"id\": \"\(id)\", \"config_dir\": \"\(configDir ?? "/acct/\(id)")\", \"org_hash\": \(orgField), "
            + "\"login\": \(loginField), \"windows\": {\"five_hour\": \(window(five, resets: now + 3600)), "
            + "\"seven_day\": \(window(seven, resets: now + 86_400))}\(limit)}"
    }

    /// `usage.json` 의 바이트. 기본은 10초 전에 쓴 신선한 문서다.
    static func usage(writtenAt: Int64 = now - 10, _ rows: [String]) -> Data {
        Data(("{\"schema\": \"cc-lane-usage v1\", \"written_at_epoch\": \(writtenAt), \"publish_interval_s\": 60, "
              + "\"accounts\": [\(rows.joined(separator: ", "))]}\n").utf8)
    }

    /// 인벤토리 계정 하나. 인벤토리 판독과 같은 해석을 거친다. 발행 전용 행은 인벤토리 규칙대로 무인 꺼짐이다.
    static func account(_ id: String, configDir: String? = nil, reserved: Bool = false,
                        unattended: String = "enabled", publishOnly: Bool = false) -> InventoryAccount {
        let text = InventoryFixture.account(id, configDir ?? "/acct/\(id)", reserved: reserved,
                                            unattended: publishOnly ? "disabled" : unattended,
                                            publishOnly: publishOnly ? "true" : nil)
        guard case .object(let object) = try! CanonJSON.parse(Data(text.utf8)) else { fatalError("not an object") }
        return InventoryAccount(object)!
    }

    /// 기증자와 그 그룹을 실은 차용 기록.
    static func record(_ phase: BorrowPhase, donor: BorrowGroupMember,
                       group: [BorrowGroupMember]) -> BorrowRecord {
        BorrowRecord(phase: phase, laneConfigDir: "/acct/cc",
                     donor: phase == .none ? nil : BorrowRecordDonor(id: donor.id, configDir: donor.configDir,
                                                                     group: group),
                     triggerWindow: phase == .none ? nil : .fiveHour, homeWindows: .unknown,
                     home: phase == .none ? nil : "cc", sinceEpoch: phase == .none ? 0 : now - 600,
                     nonce: "0123456789abcdef0123456789abcdef", writtenAtEpoch: now - 600, notBeforeEpoch: nil,
                     attempt: 0)
    }
}

/// 실행기에게 줄 계정의 판정 — 지정 계정의 거부, cc-lane 이 고르는 풀과 순서, 기증자 그룹.
@Suite(.offPool) struct AccountPickerTests {
    private typealias F = RunnerPickFixture

    private func choose(_ accounts: [InventoryAccount], _ rows: [String], donors: Set<String> = [],
                        occupancy: [String: Int] = [:], excluded: Set<String> = []) -> AccountPicker.Outcome {
        AccountPicker.choose(accounts: accounts, usage: F.usage(rows), donors: donors, occupancy: occupancy,
                             excluded: excluded, now: F.now)
    }

    // MARK: 풀

    /// 무인 켜짐·예약 아님·두 창을 앎·두 하한 미만·로그인 ok 인 계정만 풀에 든다.
    @Test func poolKeepsOnlyScreenedLoggedInAccounts() {
        let accounts = [
            F.account("disabled", unattended: "disabled"),
            F.account("draining", unattended: "draining"),
            F.account("reserved", reserved: true),
            F.account("five-full"),
            F.account("seven-full"),
            F.account("logged-out"),
            F.account("no-login"),
            F.account("no-row"),
            F.account("no-five"),
            F.account("ok"),
        ]
        let rows = [
            F.row("disabled", five: 0.0, seven: 0.0),
            F.row("draining", five: 0.0, seven: 0.0),
            F.row("reserved", five: 0.0, seven: 0.0),
            F.row("five-full", five: 0.7, seven: 0.0),
            F.row("seven-full", five: 0.0, seven: 0.95),
            F.row("logged-out", login: "logged-out", five: 0.0, seven: 0.0),
            F.row("no-login", login: nil, five: 0.0, seven: 0.0),
            F.row("no-five", five: nil, seven: 0.0),
            F.row("ok", five: 0.5, seven: 0.5),
        ]
        #expect(choose(accounts, rows) == .account(F.account("ok")))
        #expect(choose(accounts, rows, excluded: ["ok"]) == .refused(.noCandidate))
    }

    /// 5시간 한도 없는 행은 5시간 창 없이도 주간 창만으로 풀에 든다.
    @Test func fiveHourUnlimitedRowNeedsOnlyTheWeeklyWindow() {
        let accounts = [F.account("unlimited")]
        #expect(choose(accounts, [F.row("unlimited", five: nil, seven: 0.2, fiveUnlimited: true)])
                == .account(F.account("unlimited")))
        #expect(choose(accounts, [F.row("unlimited", five: nil, seven: 0.2)]) == .refused(.noCandidate))
    }

    /// 사용량이 없거나 해독되지 않거나 낡았으면 고르지 않고 `usage-unknown` 이다.
    @Test func unusableUsageIsUsageUnknown() {
        let accounts = [F.account("ok")]
        let stale = F.usage(writtenAt: F.now - 1000, [F.row("ok", five: 0.1, seven: 0.1)])
        for usage in [nil, Data("{".utf8), stale] {
            #expect(AccountPicker.choose(accounts: accounts, usage: usage, donors: [], occupancy: [:], now: F.now)
                    == .refused(.usageUnknown))
        }
    }

    // MARK: 순서

    /// 산 점유가 적은 계정이 먼저이고, 같으면 여유가 큰 계정, 그것도 같으면 id 순이다.
    @Test func occupancyThenHeadroomThenID() {
        let accounts = [F.account("b"), F.account("a"), F.account("roomy")]
        let rows = [F.row("a", five: 0.5, seven: 0.5), F.row("b", five: 0.5, seven: 0.5),
                    F.row("roomy", five: 0.1, seven: 0.1)]
        #expect(choose(accounts, rows) == .account(F.account("roomy")))
        #expect(choose(accounts, rows, occupancy: ["roomy": 1]) == .account(F.account("a")))
        #expect(choose(accounts, rows, occupancy: ["roomy": 1, "a": 1]) == .account(F.account("b")))
        #expect(choose(accounts, rows, occupancy: ["roomy": 2, "a": 1, "b": 1]) == .account(F.account("a")))
    }

    // MARK: 기증자 그룹

    /// `intent`·`borrowed`·`returning` 기록의 기증자와 그룹 구성원은 id 나 디렉터리가 같은 인벤토리 계정으로
    /// 잡힌다. 조직 해시가 없는 구성원과 디렉터리만 같은 구성원도 빠지지 않는다. `none` 기록과 기록 없음은 비어 있다.
    @Test func donorGroupCoversRecordedMembers() {
        let accounts = [F.account("donor"), F.account("member"), F.account("renamed", configDir: "/acct/old-name"),
                        F.account("other")]
        let donor = BorrowGroupMember(id: "donor", configDir: "/acct/donor")
        let group = [donor, BorrowGroupMember(id: "member", configDir: "/acct/member"),
                     BorrowGroupMember(id: "gone", configDir: "/acct/old-name")]
        let phases: [BorrowPhase] = [.intent(.admit), .borrowed(.steady), .borrowed(.shared), .returning(.settle)]
        for phase in phases {
            #expect(AccountPicker.donorGroup(F.record(phase, donor: donor, group: group), accounts: accounts)
                    == ["donor", "member", "renamed"], "\(phase)")
        }
        #expect(AccountPicker.donorGroup(F.record(.none, donor: donor, group: group), accounts: accounts) == [])
        #expect(AccountPicker.donorGroup(nil, accounts: accounts) == [])
    }

    /// 기증자 그룹의 계정은 고르지 않는다.
    @Test func donorGroupIsNotChosen() {
        let accounts = [F.account("donor"), F.account("spare")]
        let rows = [F.row("donor", five: 0.0, seven: 0.0), F.row("spare", five: 0.6, seven: 0.6)]
        #expect(choose(accounts, rows, donors: ["donor"]) == .account(F.account("spare")))
        #expect(choose(accounts, rows, donors: ["donor", "spare"]) == .refused(.noCandidate))
    }

    // MARK: 지정 계정

    /// 지정 계정은 다섯 경우만 거부하고, 무인 꺼짐이어도 따른다.
    @Test func namedAccountRefusalsAndAcceptance() {
        let accounts = [F.account("reserved", reserved: true), F.account("publish", publishOnly: true),
                        F.account("draining", unattended: "draining"), F.account("donor"),
                        F.account("off", unattended: "disabled"), F.account("on")]
        let donors: Set<String> = ["donor"]
        #expect(AccountPicker.judge("missing", accounts: accounts, donors: donors) == .refused(.unknownAccount))
        #expect(AccountPicker.judge("reserved", accounts: accounts, donors: donors) == .refused(.reserved))
        #expect(AccountPicker.judge("publish", accounts: accounts, donors: donors) == .refused(.publishOnly))
        #expect(AccountPicker.judge("draining", accounts: accounts, donors: donors) == .refused(.draining))
        #expect(AccountPicker.judge("donor", accounts: accounts, donors: donors) == .refused(.donorBorrowed))
        #expect(AccountPicker.judge("off", accounts: accounts, donors: donors)
                == .account(F.account("off", unattended: "disabled")))
        #expect(AccountPicker.judge("on", accounts: accounts, donors: donors) == .account(F.account("on")))
    }

    // MARK: 거부 줄과 종료 코드

    /// 토큰과 두 종료 코드. 기다리면 풀릴 수 있는 거부는 둘 다 75 다.
    @Test func refusalTokensAndCodes() {
        let cases: [(RunnerRefusal, String, Int32, Int32)] = [
            (.unknownAccount, "unknown-account", 1, 125), (.reserved, "reserved", 1, 125),
            (.publishOnly, "publish-only", 1, 125), (.draining, "draining", 1, 125),
            (.tableUndecidable(path: "/t", detail: nil), "table-undecidable", 1, 125),
            (.inventoryUnreadable(path: "/i"), "inventory-unreadable", 1, 125),
            (.recordUnreadable(path: "/r"), "record-unreadable", 1, 125),
            (.controlCharacter, "control-character", 1, 125), (.environmentMismatch, "environment-mismatch", 1, 125),
            (.badHolder, "bad-holder", 1, 125),
            (.noCandidate, "no-candidate", 75, 75), (.usageUnknown, "usage-unknown", 75, 75),
            (.donorBorrowed, "donor-borrowed", 75, 75), (.lockTimeout(path: "/l"), "lock-timeout", 75, 75),
            (.notExecutable, "not-executable", 1, 126), (.notFound, "not-found", 1, 127),
        ]
        for (refusal, token, lease, run) in cases {
            #expect(refusal.token == token)
            #expect(refusal.leaseCode == lease, "\(token)")
            #expect(refusal.runCode == run, "\(token)")
        }
        #expect(RunnerRefusal.lockTimeout(path: "/l").lines == ["cc-lane: 거부: lock-timeout /l"])
        #expect(RunnerRefusal.tableUndecidable(path: "/t", detail: "고친다").lines
                == ["cc-lane: 거부: table-undecidable /t", "cc-lane: 고친다"])
    }
}
