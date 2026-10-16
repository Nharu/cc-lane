import Foundation

/// 관측 줄 한 줄의 그룹 항목.
struct RouteObserveGroup: Equatable, Sendable {
    let group: String
    let w7Bp: Int64?
    let u7Bp: Int64?
    let sigma7Bp: Int64?
    /// 그 그룹의 주간 `resets_at`. usage.json 의 `resets_at_epoch` 가 그대로 실려 오므로 수로 대조한다.
    let resetsAt: Double?
}

/// cc-cmds 라우터 관측 로그의 한 줄, 스키마 `cc-cmds-route-observe v1`.
struct RouteObserveLine: Equatable, Sendable {
    let at: Int64
    let kind: String?
    /// `GRANT` | `WAIT`.
    let verdict: String
    let basis: String?
    /// `write` · `hold` · `none`.
    let op: String
    let account: String?
    let group: String?
    let groups: [RouteObserveGroup]
}

/// 라우터 관측 로그(`observe/route.jsonl`)의 판독. 읽기만 한다.
///
/// 파일은 cc-cmds 가 쓰고 16 MiB 에서 정리한다. 여기서는 그보다 넉넉한 상한까지만 읽어, 커진 파일이 발행을
/// 무한정 붙잡지 못하게 한다. 스키마가 다르거나 깨진 줄은 건너뛴다. 파일이 없거나 상한을 넘으면 줄이 없다.
struct RouteObserveLog: Sendable {
    let file: URL

    static let schema = "cc-cmds-route-observe v1"
    /// 판독 상한(32 MiB). cc-cmds 정리 한도의 두 배다.
    static let readLimit = 32 * 1024 * 1024

    func read() -> [RouteObserveLine] {
        guard case .contents(let data) = BoundedFileRead.read(file, limit: Self.readLimit) else { return [] }
        return Self.parse(data)
    }

    static func parse(_ data: Data) -> [RouteObserveLine] {
        data.split(separator: 0x0A, omittingEmptySubsequences: true).compactMap { line(Data($0)) }
    }

    /// 한 줄. 스키마가 다르거나 필수 키(`at`·`verdict`·`op`·`groups`)가 맞지 않으면 `nil` 이다.
    static func line(_ bytes: Data) -> RouteObserveLine? {
        guard case .object(let object)? = try? CanonJSON.parse(bytes),
              string(object.get("schema")) == schema,
              let at = integer(object.get("at")),
              let verdict = string(object.get("verdict")),
              let op = string(object.get("op")),
              case .present(.array(let entries)) = object.get("groups")
        else { return nil }
        var groups: [RouteObserveGroup] = []
        for entry in entries {
            guard case .object(let item) = entry, let name = string(item.get("group")) else { continue }
            groups.append(RouteObserveGroup(group: name, w7Bp: integer(item.get("w7_bp")),
                                            u7Bp: integer(item.get("u7_bp")),
                                            sigma7Bp: integer(item.get("sigma7_bp")),
                                            resetsAt: number(item.get("resets_at"))))
        }
        return RouteObserveLine(at: at, kind: string(object.get("kind")), verdict: verdict,
                                basis: string(object.get("basis")), op: op, account: string(object.get("account")),
                                group: string(object.get("group")), groups: groups)
    }

    // MARK: - 질의

    /// 리셋 `R` 의 W7: 그 그룹 항목의 `resets_at` 이 `R` 과 같은 리셋이고 `u7_bp` 가 있으며 `at ≤ R − 6시간` 인
    /// 줄 가운데 가장 늦은 것. 라우터 줄의 `resets_at` 은 몇 시간 앞선 문서에서 온 값이라 비트 단위로 같지 않으므로,
    /// 같은 리셋인지는 `WeeklyResetRecorder.sameReset` 으로 가른다. `u7_bp` 가 null 인 항목은 주간 창이 `known` 이
    /// 아니어서 라우터가 W7 을 계산하지 않고 기본값 0 을 실은 것이라 예측이 아니다. `exhausted` 창의 0 은 참값이지만
    /// 줄만으로는 `unknown` 과 가를 수 없어 함께 건너뛴다. 그래서 더 앞선 줄로 물러날 수 있고 여기서는 그 나이를
    /// 제한하지 않는다 — 너무 앞선 W7 은 w7-report 가 「W7 낡음」으로 판정에서 뺀다.
    static func lastW7(_ lines: [RouteObserveLine], group: String, resetAt: Double)
        -> (w7Bp: Int64, at: Int64, kind: String?)? {
        var found: (w7Bp: Int64, at: Int64, kind: String?)?
        for line in lines where Double(line.at) <= resetAt - Double(w7LeadSeconds) {
            guard let item = line.groups.first(where: { $0.group == group }), let itemReset = item.resetsAt,
                  WeeklyResetRecorder.sameReset(itemReset, resetAt),
                  item.u7Bp != nil, let w7 = item.w7Bp
            else { continue }
            if found == nil || line.at >= found!.at { found = (w7, line.at, line.kind) }
        }
        return found
    }

    /// 그 그룹의 첫 GRANT: `verdict == GRANT`, `op == write`, `at ≥ notBefore` 인 줄 가운데 가장 이른 것.
    static func firstGrant(_ lines: [RouteObserveLine], group: String, notBefore: Int64) -> RouteObserveLine? {
        lines.filter { $0.verdict == "GRANT" && $0.op == "write" && $0.group == group && $0.at >= notBefore }
            .min { $0.at < $1.at }
    }

    /// W7 을 고르는 앞섬(6시간).
    static let w7LeadSeconds: Int64 = 21_600

    // MARK: - 판독 보조

    private static func string(_ slot: Slot) -> String? {
        guard case .present(.string(let value)) = slot else { return nil }
        return value.value
    }

    private static func integer(_ slot: Slot) -> Int64? {
        guard case .present(.number(let value)) = slot else { return nil }
        if let whole = value.int64Value { return whole }
        guard let double = value.doubleValue, double.isFinite, double == double.rounded() else { return nil }
        return Int64(exactly: double)
    }

    private static func number(_ slot: Slot) -> Double? {
        guard case .present(.number(let value)) = slot, let double = value.doubleValue, double.isFinite else {
            return nil
        }
        return double
    }
}
