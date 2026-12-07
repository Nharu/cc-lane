import Foundation

/// 레인 문서의 계정 이동 승인.
///
/// Claude Code 는 떠 있는 세션의 계정이 바뀌면, 문서의 `approvedAccountMoves` 에 (이전 계정 → 새 계정) 열쇠가
/// `true` 로 있을 때만 확인 창 없이 새 계정을 받아들인다. 열쇠 꼴은 계정마다 `login:<accountUuid>:<organizationUuid>`
/// 이고 두 계정 열쇠를 `>` 로 잇는다. 볼트에 사본이 있는 계정 사이의 모든 순서쌍을 미리 써 두면 차용 교체가
/// 확인 창 없이 지나간다.
///
/// cc-lane 이 쓴 열쇠 목록은 `ccLaneAccountMoveApprovals` 에 따로 둔다. 다음 쓰기에서 그 목록에 있던 열쇠가
/// 승인에서 사라졌으면 Claude Code 가 지운 것이라 수를 센다. 이 목록은 승인을 지우는 데 쓰지 않는다 — 볼트에서
/// 빠진 계정의 열쇠도 승인에 남는다.
///
/// 입출력이 없는 순수 함수다.
enum AccountMoveApprovals {
    /// Claude Code 가 읽는 승인 객체의 이름.
    static let approvalsKey = "approvedAccountMoves"
    /// cc-lane 이 지난번에 쓴 열쇠 목록의 이름.
    static let laneKey = "ccLaneAccountMoveApprovals"

    /// 병합 결과.
    struct Merge: Equatable, Sendable {
        let document: JSONObject
        /// 지난번에 썼고 이번에도 쓸 열쇠 가운데 병합 전 승인이 `true` 가 아니던 수.
        let missing: Int
    }

    /// 사본 하나의 계정 열쇠. 계정 uuid 가 없으면 `nil`, 조직 uuid 가 없으면 빈 문자열로 채운다.
    static func accountKey(of snapshot: AccountSnapshot) -> String? {
        guard case .present(.object(let account)) = snapshot.slot("oauthAccount"),
              case .present(.string(let uuid)) = account.get("accountUuid"), !uuid.value.isEmpty
        else { return nil }
        var organization = ""
        if case .present(.string(let value)) = account.get("organizationUuid") { organization = value.value }
        return "login:\(uuid.value):\(organization)"
    }

    /// 사본들의 서로 다른 두 계정 사이의 모든 순서쌍 열쇠. 같은 계정 열쇠는 한 계정으로 본다. 정렬해서 돌려준다.
    static func pairKeys(_ snapshots: [AccountSnapshot]) -> [String] {
        let accounts = Set(snapshots.compactMap(accountKey(of:))).sorted()
        var pairs: [String] = []
        for from in accounts {
            for to in accounts where to != from {
                pairs.append("\(from)>\(to)")
            }
        }
        return pairs.sorted()
    }

    /// 승인 객체에 `keys` 를 `true` 로 병합하고 레인 목록을 `keys` 로 바꾼다.
    ///
    /// 승인 객체의 다른 열쇠와 값은 그대로 둔다. 승인 값이 객체가 아니면 새 객체로 시작한다. 이미 `true` 인 열쇠와
    /// 이미 같은 레인 목록은 다시 쓰지 않으므로, 바꿀 것이 없으면 돌려준 문서가 받은 문서와 같다.
    static func merge(into document: JSONObject, keys: [String]) -> Merge {
        let current = Set(keys).sorted()
        var approvals = JSONObject()
        if case .present(.object(let existing)) = document.get(approvalsKey) { approvals = existing }
        let previous = Set(laneList(of: document))

        var missing = 0
        var approvalsChanged = false
        for key in current where !isApproved(approvals, key) {
            if previous.contains(key) { missing += 1 }
            approvals.set(key, .bool(true))
            approvalsChanged = true
        }

        var out = document
        if approvalsChanged { out.set(approvalsKey, .object(approvals)) }
        // 목록이 없을 때 쓸 열쇠도 없으면 목록을 만들지 않는다.
        let laneUpToDate = document.contains(laneKey)
            ? laneListIsWellFormed(document) && laneList(of: document) == current
            : current.isEmpty
        if !laneUpToDate { out.set(laneKey, .array(current.map { .mint($0) })) }
        return Merge(document: out, missing: missing)
    }

    private static func isApproved(_ approvals: JSONObject, _ key: String) -> Bool {
        if case .present(.bool(true)) = approvals.get(key) { return true }
        return false
    }

    /// 레인 목록의 문자열들. 목록이 없거나 배열이 아니면 빈 목록, 문자열이 아닌 원소는 뺀다.
    private static func laneList(of document: JSONObject) -> [String] {
        guard case .present(.array(let items)) = document.get(laneKey) else { return [] }
        return items.compactMap { item in
            if case .string(let value) = item { return value.value }
            return nil
        }
    }

    /// 레인 목록이 문자열만 담은 배열인가.
    private static func laneListIsWellFormed(_ document: JSONObject) -> Bool {
        guard case .present(.array(let items)) = document.get(laneKey) else { return false }
        return items.allSatisfy { item in
            if case .string = item { return true }
            return false
        }
    }
}
