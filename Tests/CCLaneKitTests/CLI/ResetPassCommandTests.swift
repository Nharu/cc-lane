import Foundation
import Testing
@testable import CCLaneKit

/// `cc-lane reset-pass` 동사. 코어를 직접 부르고, 기록·인벤토리는 임시 홈 아래에 있다.
///
/// 시간대는 UTC 가 아닌 고정 시간대(서울, 일광 절약 없음)를 주입한다 — 호스트 시간대와 무관하게 날짜만 준
/// 만료가 그 시간대의 00:00 인지 단언한다.
@Suite struct ResetPassCommandTests {
    private let trash = FixtureTrash()
    private static let now: Int64 = 1_800_000_000
    private static let seoul = TimeZone(identifier: "Asia/Seoul")!

    /// 부를 때마다 `rp-00000001` 부터 차례로 낸다.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var next = 0
        func id() -> String {
            lock.withLock {
                next += 1
                return "rp-" + String(format: "%08x", next)
            }
        }
    }

    private func setUp() throws -> (UsageFixture, ResetPassCommandCore) {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        let busy = try fixture.account("busy", org: UsageFixture.orgB)
        try fixture.writeInventory([("work", work), ("busy", busy)])
        let counter = Counter()
        let store = ResetPassStore(file: fixture.environment.resetPassFile, makeID: { counter.id() })
        return (fixture, ResetPassCommandCore(environment: fixture.environment, store: store,
                                              timeZone: Self.seoul, now: Self.now))
    }

    private func passes(_ fixture: UsageFixture) throws -> [ResetPass] {
        guard case .present(let record) = ResetPassStore(file: fixture.environment.resetPassFile).read() else {
            Issue.record("기록을 읽지 못했다"); return []
        }
        return record.passes
    }

    private func recordLine(_ fixture: UsageFixture) -> String {
        "기록: \(fixture.environment.resetPassFile.path)"
    }

    // MARK: - add

    @Test func addBothPrintsPassAndRecordPath() throws {
        let (fixture, core) = try setUp()
        let report = core.run(["add", "work", "--expires", "2027-02-01", "--kind", "both"])
        #expect(report == ResetPassCommandReport(exit: 0, out: [
            "추가: rp-00000001 work both 만료 2027-02-01 00:00",
            recordLine(fixture),
        ], err: []))
        // 서울의 2027-02-01 00:00 은 UTC 2027-01-31 15:00 이다.
        #expect(try passes(fixture) == [
            ResetPass(id: "rp-00000001", account: "work", kind: .both, expiresAtEpoch: 1_801_407_600,
                      addedAtEpoch: Self.now, usedAtEpoch: nil, note: nil),
        ])
        #expect(fixture.environment.resetPassFile.path.hasPrefix("/"))
    }

    @Test func addWithoutKindIsUsageError() throws {
        let (fixture, core) = try setUp()
        let report = core.run(["add", "work", "--expires", "2027-02-01"])
        #expect(report == ResetPassCommandReport(exit: 2, out: [], err: [
            "cc-lane: add 는 --kind 가 필요하다 (both 또는 five_hour)",
            ResetPassCommandCore.usage,
        ]))
        #expect(!FileManager.default.fileExists(atPath: fixture.environment.resetPassFile.path))
    }

    @Test func addWithFiveHourAndISOTime() throws {
        let (fixture, core) = try setUp()
        let report = core.run(["add", "busy", "--expires", "2027-02-01T12:00:00Z", "--kind", "five_hour",
                               "--note", "메일로 받음"])
        #expect(report.exit == 0)
        #expect(report.out == ["추가: rp-00000001 busy five_hour 만료 2027-02-01 21:00", recordLine(fixture)])
        #expect(try passes(fixture).first?.expiresAtEpoch == 1_801_483_200)
        #expect(try passes(fixture).first?.note == "메일로 받음")
    }

    @Test func expiryParsing() {
        #expect(ResetPassCommandCore.parseExpiry("2027-02-01", timeZone: Self.seoul) == 1_801_407_600)
        #expect(ResetPassCommandCore.parseExpiry("2027-02-01", timeZone: TimeZone(identifier: "UTC")!)
                == 1_801_440_000)
        #expect(ResetPassCommandCore.parseExpiry("2027-02-01T09:00:00+09:00", timeZone: Self.seoul)
                == 1_801_440_000)
        #expect(ResetPassCommandCore.parseExpiry("2027-02-01T00:00:00.750Z", timeZone: Self.seoul)
                == 1_801_440_000)
        for bad in ["2027-02-30", "2027-2-01", "27-02-01", "2027-02-01T00:00:00", "내일", ""] {
            #expect(ResetPassCommandCore.parseExpiry(bad, timeZone: Self.seoul) == nil, "\(bad)")
        }
    }

    // MARK: - use

    @Test func useChoosesTheEarliestHeldPassAndKindNarrows() throws {
        let (fixture, core) = try setUp()
        #expect(core.run(["add", "work", "--expires", "2027-03-01", "--kind", "both"]).exit == 0)
        #expect(core.run(["add", "work", "--expires", "2027-02-01", "--kind", "five_hour"]).exit == 0)
        #expect(core.run(["add", "work", "--expires", "2027-02-15", "--kind", "both"]).exit == 0)

        let narrowed = core.run(["use", "work", "--kind", "both"])
        #expect(narrowed.exit == 0)
        #expect(narrowed.out.first == "사용 표시: rp-00000003 work both 만료 2027-02-15 00:00")
        let earliest = core.run(["use", "work"])
        #expect(earliest.out.first == "사용 표시: rp-00000002 work five_hour 만료 2027-02-01 00:00")
        #expect(earliest.out.last == recordLine(fixture))

        let byID = core.run(["use", "work", "--pass", "rp-00000001"])
        #expect(byID.exit == 0)
        #expect(try passes(fixture).allSatisfy { $0.usedAtEpoch == Self.now })

        let none = core.run(["use", "work"])
        #expect(none == ResetPassCommandReport(exit: 1, out: [], err: ["cc-lane: 거부: no-held-pass work"]))
    }

    @Test func useRefusesAnotherAccountsPass() throws {
        let (_, core) = try setUp()
        #expect(core.run(["add", "work", "--expires", "2027-02-01", "--kind", "both"]).exit == 0)
        #expect(core.run(["use", "busy", "--pass", "rp-00000001"]) == ResetPassCommandReport(
            exit: 1, out: [], err: ["cc-lane: 거부: pass-account-mismatch rp-00000001 busy"]))
    }

    /// 입력에서 빠진 종류는 세 자리 모두에서 같은 문면으로 거부되고, 기록은 바뀌지 않는다.
    @Test func retiredKindsAreRefusedEverywhere() throws {
        let (fixture, core) = try setUp()
        #expect(core.run(["add", "work", "--expires", "2027-02-01", "--kind", "five_hour"]).exit == 0)
        let before = try Data(contentsOf: fixture.environment.resetPassFile)
        let cases: [([String], String)] = [
            (["use", "work", "--kind", "seven_day"], "seven_day"),
            (["set-kind", "rp-00000001", "unknown"], "unknown"),
            (["add", "work", "--expires", "2027-02-01", "--kind", "seven_day"], "seven_day"),
        ]
        for (arguments, value) in cases {
            #expect(core.run(arguments) == ResetPassCommandReport(exit: 2, out: [], err: [
                "cc-lane: 종류는 both·five_hour 가운데 하나다: \(value)",
                ResetPassCommandCore.usage,
            ]), "\(arguments)")
        }
        #expect(try Data(contentsOf: fixture.environment.resetPassFile) == before)
    }

    /// 옛 바이너리가 적은 `unknown` 리셋권도 두 종류 가운데 하나로 고칠 수 있다.
    @Test func setKindFixesARecordedUnknownPass() throws {
        let (fixture, core) = try setUp()
        try Data("""
            {
              "schema": "cc-lane-reset-passes v1",
              "passes": [
                {
                  "id": "rp-0000000a",
                  "account": "work",
                  "kind": "unknown",
                  "expires_at_epoch": 1801407600,
                  "added_at_epoch": 1799900000,
                  "used_at_epoch": null,
                  "note": null
                }
              ]
            }

            """.utf8).write(to: fixture.environment.resetPassFile)
        #expect(core.run(["set-kind", "rp-0000000a", "both"]) == ResetPassCommandReport(
            exit: 0, out: ["종류 지정: rp-0000000a work both", recordLine(fixture)], err: []))
        #expect(try passes(fixture).map(\.kind) == [.both])
    }

    // MARK: - set-kind · remove · list

    @Test func setKindRemoveAndList() throws {
        let (fixture, core) = try setUp()
        #expect(core.run(["add", "work", "--expires", "2027-02-01", "--kind", "five_hour"]).exit == 0)
        #expect(core.run(["add", "busy", "--expires", "2027-01-20", "--kind", "both"]).exit == 0)

        #expect(core.run(["set-kind", "rp-00000001", "both"]) == ResetPassCommandReport(
            exit: 0, out: ["종류 지정: rp-00000001 work both", recordLine(fixture)], err: []))

        #expect(core.run(["list"]) == ResetPassCommandReport(exit: 0, out: [
            "rp-00000002 busy both 만료 2027-01-20 00:00 보유",
            "rp-00000001 work both 만료 2027-02-01 00:00 보유",
            recordLine(fixture),
        ], err: []))
        #expect(core.run(["list", "work"]).out == [
            "rp-00000001 work both 만료 2027-02-01 00:00 보유",
            recordLine(fixture),
        ])

        #expect(core.run(["remove", "rp-00000002"]) == ResetPassCommandReport(
            exit: 0, out: ["삭제: rp-00000002 busy", recordLine(fixture)], err: []))
        #expect(core.run(["list", "busy"]).out == ["리셋권 없음", recordLine(fixture)])
        #expect(core.run(["remove", "rp-00000002"]) == ResetPassCommandReport(
            exit: 1, out: [], err: ["cc-lane: 거부: unknown-pass rp-00000002"]))
    }

    @Test func listWithoutRecordIsEmpty() throws {
        let (fixture, core) = try setUp()
        #expect(core.run(["list"]) == ResetPassCommandReport(
            exit: 0, out: ["리셋권 없음", recordLine(fixture)], err: []))
    }

    @Test func corruptRecordIsRefused() throws {
        let (fixture, core) = try setUp()
        try Data("{".utf8).write(to: fixture.environment.resetPassFile)
        let listed = core.run(["list"])
        #expect(listed.exit == 1)
        #expect(listed.err == ["cc-lane: 거부: record-unreadable \(fixture.environment.resetPassFile.path)"])
        #expect(core.run(["add", "work", "--expires", "2027-02-01", "--kind", "both"]).exit == 1)
        #expect(try Data(contentsOf: fixture.environment.resetPassFile) == Data("{".utf8))
    }

    // MARK: - 인벤토리 판독

    /// `interactive_lending` 의 연성 결함(값 밖·문자열 아님·예약 아닌 auto)은 계정 확인을 막지 않는다.
    /// 세 동사 모두 거부 없이 기록을 쓰거나 읽는다.
    @Test func softLendingFaultsDoNotRefuseTheInventory() throws {
        let inventories: [(String, (String, String) -> [String])] = [
            ("문자열 값 밖", { cc, work in
                [InventoryFixture.account("cc", cc, reserved: true, lending: "\"maybe\""),
                 InventoryFixture.account("work", work, unattended: "enabled")]
            }),
            ("문자열 아님", { cc, work in
                [InventoryFixture.account("cc", cc, reserved: true, lending: "3"),
                 InventoryFixture.account("work", work, unattended: "enabled")]
            }),
            ("예약 아닌 auto", { cc, work in
                [InventoryFixture.account("cc", cc, reserved: true),
                 InventoryFixture.account("work", work, unattended: "enabled", lending: "\"auto\"")]
            }),
        ]
        for (name, accounts) in inventories {
            let fixture = try UsageFixture(trash: trash)
            let cc = try fixture.account("cc", org: UsageFixture.orgA)
            let work = try fixture.account("work", org: UsageFixture.orgB)
            try fixture.inventory.write(InventoryFixture.document(accounts(cc, work)))
            let root = try fixture.inventory.root()
            #expect(!InventoryValidator.violations(of: root, prefix: fixture.inventory.prefix).isEmpty, "\(name)")
            #expect(InventoryValidator.fatalViolations(of: root, prefix: fixture.inventory.prefix).isEmpty, "\(name)")

            let counter = Counter()
            let core = ResetPassCommandCore(
                environment: fixture.environment,
                store: ResetPassStore(file: fixture.environment.resetPassFile, makeID: { counter.id() }),
                timeZone: Self.seoul, now: Self.now)
            #expect(core.run(["add", "cc", "--expires", "2027-02-01", "--kind", "both"]) == ResetPassCommandReport(
                exit: 0, out: ["추가: rp-00000001 cc both 만료 2027-02-01 00:00", recordLine(fixture)], err: []),
                    "\(name)")
            #expect(core.run(["list", "cc"]) == ResetPassCommandReport(exit: 0, out: [
                "rp-00000001 cc both 만료 2027-02-01 00:00 보유",
                recordLine(fixture),
            ], err: []), "\(name)")
            #expect(core.run(["use", "work", "--pass", "rp-00000001"]) == ResetPassCommandReport(
                exit: 1, out: [], err: ["cc-lane: 거부: pass-account-mismatch rp-00000001 work"]), "\(name)")
            #expect(core.run(["use", "cc"]).out.first == "사용 표시: rp-00000001 cc both 만료 2027-02-01 00:00",
                    "\(name)")
            #expect(try passes(fixture).map(\.usedAtEpoch) == [Self.now], "\(name)")
        }
    }

    /// 치명 위반이 있는 인벤토리는 여전히 `inventory-invalid` 로 거부되고 기록은 생기지 않는다.
    @Test func fatalInventoryViolationsAreStillRefused() throws {
        let inventories: [(String, (String, String) -> [String])] = [
            ("중복 id", { cc, work in
                [InventoryFixture.account("work", cc, unattended: "enabled"),
                 InventoryFixture.account("work", work, unattended: "enabled")]
            }),
            ("예약인데 무인 허용", { cc, work in
                [InventoryFixture.account("cc", cc, reserved: true, unattended: "enabled", lending: "\"auto\""),
                 InventoryFixture.account("work", work, unattended: "enabled")]
            }),
        ]
        for (name, accounts) in inventories {
            let fixture = try UsageFixture(trash: trash)
            let cc = try fixture.account("cc", org: UsageFixture.orgA)
            let work = try fixture.account("work", org: UsageFixture.orgB)
            try fixture.inventory.write(InventoryFixture.document(accounts(cc, work)))
            #expect(!InventoryValidator.fatalViolations(of: try fixture.inventory.root(),
                                                         prefix: fixture.inventory.prefix).isEmpty, "\(name)")

            let core = ResetPassCommandCore(environment: fixture.environment, timeZone: Self.seoul, now: Self.now)
            let refused = ResetPassCommandReport(exit: 1, out: [], err: [
                "cc-lane: 거부: inventory-invalid \(fixture.environment.inventory.inventoryFile.path)",
            ])
            #expect(core.run(["add", "work", "--expires", "2027-02-01", "--kind", "both"]) == refused, "\(name)")
            #expect(core.run(["use", "work"]) == refused, "\(name)")
            #expect(core.run(["list", "work"]) == refused, "\(name)")
            #expect(!FileManager.default.fileExists(atPath: fixture.environment.resetPassFile.path), "\(name)")
        }
    }

    // MARK: - 사용법

    @Test func usageErrorsExitTwoAndWriteNothing() throws {
        let (fixture, core) = try setUp()
        let cases: [[String]] = [
            [],
            ["bogus"],
            ["add", "work"],
            ["add", "work", "--expires", "2027-02-01"],
            ["add", "--expires", "2027-02-01", "--kind", "both"],
            ["add", "work", "--expires", "2027-02-30", "--kind", "both"],
            ["add", "work", "--expires", "2027-02-01", "--kind", "unknown"],
            ["add", "work", "--expires", "2027-02-01", "--kind", "both", "--kind", "five_hour"],
            ["add", "work", "--expires", "2027-02-01", "--kind", "both", "--colour", "red"],
            ["add", "work", "--expires"],
            ["add", "nobody", "--expires", "2027-02-01", "--kind", "both"],
            ["add", "work", "--expires", "2027-01-01", "--kind", "both"],
            ["use"],
            ["use", "work", "busy"],
            ["use", "work", "--kind", "bogus"],
            ["set-kind", "rp-00000001"],
            ["set-kind", "rp-00000001", "seven_day"],
            ["remove"],
            ["list", "work", "busy"],
            ["list", "nobody"],
            ["help", "extra"],
        ]
        for arguments in cases {
            let report = core.run(arguments)
            #expect(report.exit == 2, "\(arguments)")
            #expect(report.out.isEmpty, "\(arguments)")
            #expect(report.err.last == ResetPassCommandCore.usage, "\(arguments)")
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.environment.resetPassFile.path))
    }

    @Test func helpPrintsUsage() throws {
        let (_, core) = try setUp()
        #expect(core.run(["help"]) == ResetPassCommandReport(exit: 0, out: [ResetPassCommandCore.usage], err: []))
    }
}
