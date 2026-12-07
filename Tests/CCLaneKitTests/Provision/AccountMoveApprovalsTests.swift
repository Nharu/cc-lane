import Foundation
import Testing
@testable import CCLaneKit

/// 계정 이동 승인의 열쇠 꼴과 병합 규칙.
@Suite(.offPool) struct AccountMoveApprovalsTests {
    private static func object(_ json: String) throws -> JSONObject {
        guard case .object(let object) = try CanonJSON.parse(Data(json.utf8)) else {
            Issue.record("객체가 아니다: \(json)")
            return JSONObject()
        }
        return object
    }

    private static func snapshot(_ account: String) throws -> AccountSnapshot {
        AccountSnapshot.capture(from: try object(#"{"oauthAccount":\#(account)}"#))
    }

    private static func approvals(_ document: JSONObject) -> [String: JSONValue] {
        guard case .present(.object(let object)) = document.get(AccountMoveApprovals.approvalsKey) else { return [:] }
        var result: [String: JSONValue] = [:]
        for key in object.keys {
            if case .present(let value) = object.get(key) { result[key] = value }
        }
        return result
    }

    private static func laneList(_ document: JSONObject) -> [String]? {
        guard case .present(.array(let items)) = document.get(AccountMoveApprovals.laneKey) else { return nil }
        return items.compactMap { item in
            if case .string(let value) = item { return value.value }
            return nil
        }
    }

    // MARK: - 열쇠 꼴

    @Test func accountKeyCarriesAccountAndOrganization() throws {
        #expect(AccountMoveApprovals.accountKey(of: try Self.snapshot(
            #"{"accountUuid":"acc-1","organizationUuid":"org-1","emailAddress":"a@example.com"}"#))
            == "login:acc-1:org-1")
        #expect(AccountMoveApprovals.accountKey(of: try Self.snapshot(#"{"accountUuid":"acc-2"}"#))
            == "login:acc-2:")
        #expect(AccountMoveApprovals.accountKey(of: try Self.snapshot(#"{"organizationUuid":"org-1"}"#)) == nil)
        #expect(AccountMoveApprovals.accountKey(of: try Self.snapshot(#"{"accountUuid":""}"#)) == nil)
        #expect(AccountMoveApprovals.accountKey(of: AccountSnapshot()) == nil)
    }

    @Test func pairKeysCoverEveryOrderedPairOnce() throws {
        let a = try Self.snapshot(#"{"accountUuid":"a","organizationUuid":"o"}"#)
        let aAgain = try Self.snapshot(#"{"accountUuid":"a","organizationUuid":"o","displayName":"x"}"#)
        let b = try Self.snapshot(#"{"accountUuid":"b"}"#)
        let c = try Self.snapshot(#"{"accountUuid":"c","organizationUuid":"o"}"#)
        let noAccount = try Self.snapshot(#"{"organizationUuid":"o"}"#)

        let pairs = AccountMoveApprovals.pairKeys([c, a, noAccount, b, aAgain])
        #expect(pairs.count == 3 * 2)
        #expect(pairs == pairs.sorted())
        #expect(Set(pairs).count == pairs.count)
        #expect(pairs.contains("login:a:o>login:b:"))
        #expect(pairs.contains("login:b:>login:a:o"))
        #expect(pairs.contains("login:c:o>login:a:o"))
        #expect(!pairs.contains { $0.hasPrefix("login:a:o>login:a:o") })

        #expect(AccountMoveApprovals.pairKeys([a, aAgain]).isEmpty)
        #expect(AccountMoveApprovals.pairKeys([]).isEmpty)
    }

    // MARK: - 병합

    @Test func mergeAddsKeysAndKeepsOtherEntries() throws {
        let document = try Self.object(
            #"{"theme":"dark","approvedAccountMoves":{"login:x:>login:y:":true,"other":false}}"#)
        let merged = AccountMoveApprovals.merge(into: document, keys: ["k2", "k1"])

        #expect(merged.missing == 0)
        let approvals = Self.approvals(merged.document)
        #expect(approvals["login:x:>login:y:"] == .bool(true))
        #expect(approvals["other"] == .bool(false))
        #expect(approvals["k1"] == .bool(true))
        #expect(approvals["k2"] == .bool(true))
        #expect(Self.laneList(merged.document) == ["k1", "k2"])
        #expect(merged.document.get("theme") == .present(.mint("dark")))
    }

    @Test func nonObjectApprovalsStartFresh() throws {
        let document = try Self.object(#"{"approvedAccountMoves":"broken"}"#)
        let merged = AccountMoveApprovals.merge(into: document, keys: ["k1"])
        #expect(Self.approvals(merged.document) == ["k1": .bool(true)])
    }

    /// 레인 목록은 이번 열쇠로 바뀐다. 볼트에서 빠진 열쇠는 목록에서만 빠지고 승인에는 남는다.
    @Test func laneListIsReplacedNotUnioned() throws {
        let document = try Self.object(
            #"{"approvedAccountMoves":{"old":true,"k1":true},"ccLaneAccountMoveApprovals":["k1","old"]}"#)
        let merged = AccountMoveApprovals.merge(into: document, keys: ["k1", "k2"])

        #expect(Self.laneList(merged.document) == ["k1", "k2"])
        #expect(Self.approvals(merged.document)["old"] == .bool(true))
        #expect(merged.missing == 0)
    }

    /// 지난번에 썼고 이번에도 쓸 열쇠 가운데 사라졌거나 `true` 가 아닌 것만 센다.
    @Test func missingCountsOnlyDroppedPreviousKeys() throws {
        let document = try Self.object(#"""
            {"approvedAccountMoves":{"kept":true,"flipped":false},
             "ccLaneAccountMoveApprovals":["kept","flipped","erased","notNow"]}
            """#)
        let merged = AccountMoveApprovals.merge(into: document, keys: ["kept", "flipped", "erased", "fresh"])

        // flipped(false)와 erased(지워짐)만. notNow 는 이번 열쇠가 아니고 fresh 는 지난 목록에 없다.
        #expect(merged.missing == 2)
        let approvals = Self.approvals(merged.document)
        for key in ["kept", "flipped", "erased", "fresh"] {
            #expect(approvals[key] == .bool(true), "\(key)")
        }
    }

    @Test func unchangedDocumentStaysIdentical() throws {
        let document = try Self.object(#"""
            {"a":1,"approvedAccountMoves":{"k1":true,"k2":true,"z":true},"ccLaneAccountMoveApprovals":["k1","k2"]}
            """#)
        let merged = AccountMoveApprovals.merge(into: document, keys: ["k2", "k1"])
        #expect(merged.document == document)
        #expect(merged.missing == 0)

        let bare = try Self.object(#"{"a":1}"#)
        #expect(AccountMoveApprovals.merge(into: bare, keys: []).document == bare)
    }

    @Test func emptyKeysClearTheLaneListOnly() throws {
        let document = try Self.object(#"{"approvedAccountMoves":{"k1":true},"ccLaneAccountMoveApprovals":["k1"]}"#)
        let merged = AccountMoveApprovals.merge(into: document, keys: [])
        #expect(Self.laneList(merged.document) == [])
        #expect(Self.approvals(merged.document) == ["k1": .bool(true)])
    }
}
