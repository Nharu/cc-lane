import Testing
import Foundation
@testable import CCLaneKit

/// 라우터 관측 로그 계약. 같은 바이트의 픽스처가 cc-cmds 에도 있고, cc-cmds 시험은 실제 `lease-txn` 이 쓴 줄의
/// 키 집합·순서가 이 줄들과 같은지 본다. 여기서는 판독기가 그 줄들을 계약대로 읽는지 본다.
@Suite struct RouteObserveContractTests {
    private static let lineKeys = ["schema", "at", "run_id", "lineage", "event", "kind", "verdict", "basis", "op",
                                   "account", "group", "groups"]
    private static let groupKeys = ["group", "w7_bp", "u7_bp", "sigma7_bp", "resets_at", "rho7_bp_d", "m7",
                                    "five_hour_state"]
    private static let m7Keys = ["k_ppm", "u5_bp", "t5_s", "p5"]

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
                if case .present(.object(let m7)) = group.get("m7") {
                    #expect(m7.keys == Self.m7Keys)
                }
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
        let unknown = RouteObserveM7(kPpm: 133_334, u5Bp: nil, t5S: nil, p5: 0)
        #expect(grant.groups == [
            RouteObserveGroup(group: "acct:u3", w7Bp: 0, u7Bp: nil, sigma7Bp: 0, resetsAt: nil, rho7BpD: 6400,
                              m7: unknown, fiveHourState: "unknown"),
            RouteObserveGroup(group: "org:5f3c", w7Bp: 1250, u7Bp: 5400, sigma7Bp: 300, resetsAt: 1_792_497_600,
                              rho7BpD: 6400, m7: RouteObserveM7(kPpm: 133_334, u5Bp: 2500, t5S: 7200, p5: 0),
                              fiveHourState: "known"),
        ])
        let wait = try #require(lines.last)
        #expect(wait.at == 1_792_109_400)
        #expect(wait.verdict == "WAIT" && wait.op == "none" && wait.basis == nil && wait.account == nil)
        #expect(wait.groups.last?.w7Bp == 1180)
        #expect(wait.groups.map(\.rho7BpD) == [6400, nil])
        #expect(wait.groups.map(\.m7) == [unknown, nil])
        #expect(wait.groups.map(\.fiveHourState) == ["unknown", "unlimited"])
    }

    /// `m7`·`five_hour_state` 키가 없는 지난 줄, null 인 줄, 형이 틀린 값은 모두 `nil` 로 읽는다.
    @Test func missingNullAndMistypedM7ReadAsNil() {
        let head = "{\"group\":\"acct:x\",\"w7_bp\":0,\"u7_bp\":100,\"sigma7_bp\":0,\"resets_at\":2,\"rho7_bp_d\":6400"
        let entries = [
            head + "}",
            head + ",\"m7\":null,\"five_hour_state\":null}",
            head + ",\"m7\":7,\"five_hour_state\":3}",
            head + ",\"m7\":{\"k_ppm\":1.5,\"u5_bp\":null,\"t5_s\":null,\"p5\":0}}",
            head + ",\"m7\":{\"k_ppm\":1,\"u5_bp\":\"0\",\"t5_s\":null,\"p5\":0}}",
            head + ",\"m7\":{\"k_ppm\":1,\"u5_bp\":0,\"p5\":0}}",
            head + ",\"m7\":{\"k_ppm\":1,\"u5_bp\":0,\"t5_s\":0,\"p5\":null}}",
            head + ",\"m7\":{\"k_ppm\":1,\"u5_bp\":0,\"t5_s\":-5,\"p5\":2},\"five_hour_state\":\"reset_elapsed\"}",
        ]
        let text = "{\"schema\":\"cc-cmds-route-observe v1\",\"at\":1,\"verdict\":\"GRANT\",\"op\":\"write\",\"groups\":["
            + entries.joined(separator: ",") + "]}\n"
        let groups = RouteObserveLog.parse(Data(text.utf8)).first?.groups ?? []
        #expect(groups.count == entries.count)
        #expect(groups.map(\.m7) == [nil, nil, nil, nil, nil, nil, nil,
                                     RouteObserveM7(kPpm: 1, u5Bp: 0, t5S: -5, p5: 2)])
        #expect(groups.map(\.fiveHourState) == [nil, nil, nil, nil, nil, nil, nil, "reset_elapsed"])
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
