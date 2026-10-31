import Testing
import Foundation
@testable import CCLaneKit

/// 라우터 관측 로그 계약. 같은 바이트의 픽스처가 cc-cmds 에도 있고, cc-cmds 시험은 실제 `lease-txn` 이 쓴 줄의
/// 키 집합·순서가 이 줄들과 같은지 본다. 여기서는 판독기가 그 줄들을 계약대로 읽는지 본다.
@Suite struct RouteObserveContractTests {
    private static let lineKeys = ["schema", "at", "run_id", "lineage", "event", "kind", "verdict", "basis", "op",
                                   "account", "group", "groups"]
    private static let groupKeys = ["group", "w7_bp", "u7_bp", "sigma7_bp", "resets_at", "rho7_bp_d"]

    @Test func fixtureIsTwoLinesWithOneTrailingNewline() throws {
        let bytes = try UsageFixture.routeObserveContract()
        #expect(bytes.last == 0x0A)
        #expect(bytes.dropLast().last != 0x0A)
        #expect(bytes.split(separator: 0x0A, omittingEmptySubsequences: false).count == 3)
    }

    @Test func fixtureKeysAreInContractOrder() throws {
        let bytes = try UsageFixture.routeObserveContract()
        for line in bytes.split(separator: 0x0A) {
            guard case .object(let object) = try CanonJSON.parse(Data(line)),
                  case .present(.array(let groups)) = object.get("groups")
            else { Issue.record("줄 모양이 다르다"); return }
            #expect(object.keys == Self.lineKeys)
            for case .object(let group) in groups {
                #expect(group.keys == Self.groupKeys)
            }
        }
    }

    @Test func readerParsesBothLines() throws {
        let lines = RouteObserveLog.parse(try UsageFixture.routeObserveContract())
        #expect(lines.count == 2)
        let grant = try #require(lines.first)
        #expect(grant.at == 1_792_108_800)
        #expect(grant.verdict == "GRANT" && grant.op == "write" && grant.basis == "first")
        #expect(grant.account == "u1" && grant.group == "org:5f3c" && grant.kind == "implement")
        #expect(grant.groups == [
            RouteObserveGroup(group: "acct:u3", w7Bp: 0, u7Bp: nil, sigma7Bp: 0, resetsAt: nil, rho7BpD: 5120),
            RouteObserveGroup(group: "org:5f3c", w7Bp: 1250, u7Bp: 5400, sigma7Bp: 300, resetsAt: 1_792_497_600,
                              rho7BpD: 678),
        ])
        let wait = try #require(lines.last)
        #expect(wait.at == 1_792_109_400)
        #expect(wait.verdict == "WAIT" && wait.op == "none" && wait.basis == nil && wait.account == nil)
        #expect(wait.groups.last?.w7Bp == 1180)
        #expect(wait.groups.map(\.rho7BpD) == [5120, 650])
    }

    /// `rho7_bp_d` 키가 없는 지난 줄과 null 인 줄은 모두 `nil` 로 읽는다.
    @Test func missingAndNullRho7ReadAsNil() {
        let text = "{\"schema\":\"cc-cmds-route-observe v1\",\"at\":1,\"verdict\":\"GRANT\",\"op\":\"write\",\"groups\":["
            + "{\"group\":\"acct:a\",\"w7_bp\":0,\"u7_bp\":100,\"sigma7_bp\":0,\"resets_at\":2},"
            + "{\"group\":\"acct:b\",\"w7_bp\":0,\"u7_bp\":100,\"sigma7_bp\":0,\"resets_at\":2,\"rho7_bp_d\":null}]}\n"
        let lines = RouteObserveLog.parse(Data(text.utf8))
        #expect(lines.count == 1)
        #expect(lines.first?.groups.map(\.group) == ["acct:a", "acct:b"])
        #expect(lines.first?.groups.map(\.rho7BpD) == [nil, nil])
    }

    @Test func queriesReadTheFixture() throws {
        let lines = RouteObserveLog.parse(try UsageFixture.routeObserveContract())
        let w7 = try #require(RouteObserveLog.lastW7(lines, group: "org:5f3c", resetAt: 1_792_497_600))
        #expect(w7.w7Bp == 1180 && w7.at == 1_792_109_400 && w7.kind == "implement")
        #expect(RouteObserveLog.lastW7(lines, group: "acct:u3", resetAt: 1_792_497_600) == nil)
        #expect(RouteObserveLog.firstGrant(lines, group: "org:5f3c", notBefore: 1_792_108_800)?.at == 1_792_108_800)
        #expect(RouteObserveLog.firstGrant(lines, group: "org:5f3c", notBefore: 1_792_108_801) == nil)
        // 두 줄은 10분 간격이라 6시간 구간을 이루지 못한다.
        #expect(RouteObserveLog.burnJudgment(lines, group: "org:5f3c", resetAt: 1_792_497_600) == .noWindow)
    }

    @Test func otherSchemaAndBrokenLinesAreSkipped() {
        let text = "{\"schema\":\"cc-cmds-route-observe v2\",\"at\":1,\"verdict\":\"GRANT\",\"op\":\"write\",\"groups\":[]}\n"
            + "not json\n"
            + "{\"schema\":\"cc-cmds-route-observe v1\",\"at\":2,\"verdict\":\"WAIT\",\"op\":\"none\",\"groups\":[]}\n"
        #expect(RouteObserveLog.parse(Data(text.utf8)).map(\.at) == [2])
    }
}
