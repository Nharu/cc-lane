import Foundation

/// 관측 줄 한 줄의 그룹 항목.
struct RouteObserveGroup: Equatable, Sendable {
    let group: String
    let w7Bp: Int64?
    let u7Bp: Int64?
    let sigma7Bp: Int64?
    /// 그 그룹의 주간 `resets_at`. usage.json 의 `resets_at_epoch` 가 그대로 실려 오므로 수로 대조한다.
    let resetsAt: Double?
    /// ρ7(하루당 bp). `m7` 이 있는 줄에서는 5시간 창을 쉬지 않고 채울 때의 하루당 주간 소진 상한
    /// k × 48000 의 반올림이고, `m7` 이 없는 지난 줄에서는 라우터가 그 항목의 W7 과 같은 비용으로 셈한 선형 속도다.
    /// 키가 없는 줄과 셈할 수 없던 줄은 `nil` 이다.
    let rho7BpD: Int64?
    /// 라우터가 W7 을 셈한 최대 소진량의 입력. 키가 없는 지난 줄, null 인 줄, 형이 틀린 줄은 `nil` 이다.
    let m7: RouteObserveM7?
    /// 그룹 5시간 창의 `state` 문자열(`unknown` · `known` · `unlimited` 등). 키가 없거나 문자열이 아니면 `nil` 이다.
    let fiveHourState: String?
}

/// 관측 줄 그룹 항목의 `m7`: 5시간 소진량 X5 에 곱할 비용비와 X5 를 셈할 5시간 창 값.
struct RouteObserveM7: Equatable, Sendable {
    /// 비용비 k × 1000000 의 올림 정수.
    let kPpm: Int64
    /// 5시간 창 사용률(bp). 창 상태를 모르면 `nil` 이다.
    let u5Bp: Int64?
    /// 5시간 창 리셋까지 남은 초. 창 상태를 모르면 `nil`, 지금 쓰는 창이 없으면 0 이하다.
    let t5S: Int64?
    /// 보유한 5시간 리셋권 수.
    let p5: Int64
}

/// 대조 행 하나의 6시간 소진 판정.
enum RouteBurnJudgment: Equatable, Sendable {
    /// 줄 모음에 판정할 수 있는 시작점(`m7` 이 있거나 양수 ρ7 을 가진, 5시간 한도 없음이 아닌 줄)이 하나도 없다.
    case noRho7
    /// 판정할 수 있는 시작점이 없고, 5시간 창 상태가 `unlimited` 인 줄이 있다.
    case unbounded
    /// 판정할 수 있는 시작점은 있지만 판정 가능한 구간이 없다.
    case noWindow
    /// 판정 가능한 구간 수, 그 가운데 초과 구간 수, 최대 소진비를 양의 무한대 쪽으로 올린 백분의 일 단위 정수.
    case judged(windows: Int, over: Int, maxRatioCenti: Int64)

    /// 초과 구간이 판정 가능한 구간의 비율 문턱 이하이면 참이다. 판정이 없으면 `nil` 이다.
    var withinRho7: Bool? {
        guard case .judged(let windows, let over, _) = self else { return nil }
        return over * 100 <= windows * RouteObserveLog.overRatioPercent
    }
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
                                            resetsAt: number(item.get("resets_at")),
                                            rho7BpD: integer(item.get("rho7_bp_d")),
                                            m7: m7(item.get("m7")),
                                            fiveHourState: string(item.get("five_hour_state"))))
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

    /// W7 을 고르는 앞섬(6시간). 6시간 소진 판정의 구간 길이도 이 값이다.
    static let w7LeadSeconds: Int64 = 21_600
    /// 사용률 한 칸(bp). 라우터는 `u7_bp` 를 이 단위로 싣는다.
    static let usageStepBp: Int64 = 100
    /// 행 판정의 비율 문턱(%). 초과 구간이 판정 가능한 구간의 이 비율을 넘으면 「아니오」다.
    static let overRatioPercent = 10

    /// 리셋 `R` 의 6시간 소진 판정.
    ///
    /// 줄 모음은 그 그룹 항목의 `resets_at` 이 `R` 과 같은 리셋이고 `u7_bp` 가 수이며 `at < R` 인 줄을 `at` 순으로
    /// (같은 `at` 은 파일 순서로) 늘어놓은 것이다. 시작 줄 i 마다 `at_j ≥ at_i + 6시간` 인 첫 줄 j 까지를 한 구간으로
    /// 잡고, 허용량은 시작 줄의 값으로 아래 순서에 따라 정한다.
    ///
    /// 1. 5시간 창 상태가 `unlimited` 이면 대조할 최대 속도가 없으므로 건너뛴다.
    /// 2. `m7` 이 있으면 창 경계를 반영한 허용량 A = k_ppm × X5(span) 을 bp × 10^6 단위로 셈한다. span 은
    ///    `at_j − at_i`, c(x) 는 ceil(x / 18000) 이다. X5 는 라우터와 같은 세 경우다 — `u5_bp` 나 `t5_s` 를 모르면
    ///    10000 × (1 + c(span)), `t5_s ≤ 0` 이면 10000 × c(span), 그 밖에는
    ///    max(0, 10000 − u5) + 10000 × c(max(0, span − t5)). 어느 경우든 10000 × p5 를 더한다.
    /// 3. `m7` 이 없고 ρ7 이 양수이면 선형 허용량 A = ρ·span/86400 을 쓰고, 비교는 양변에 86400 을 곱한 정수 셈으로 한다.
    /// 4. 그 밖에는 건너뛴다.
    ///
    /// 수로 실리는 `u7_bp` 는 9900 을 넘지 못하므로 `10000 − 2칸 − u_i > A` 인 구간만 판정 가능하고, 구간 안의 줄이
    /// 그때까지의 최댓값보다 하락 문턱 이상 낮으면 공급 변화가 낀 것이라 뺀다. 소진에서 한 칸을 뺀 값이 A 를
    /// 넘으면 초과다. 허용량이 0 이하이거나 깨진 줄의 값으로 셈이 넘치는 구간은 판정 가능에서 뺀다.
    /// 2번이나 3번에 해당하는 시작점이 하나도 없으면 `unlimited` 인 줄이 있을 때 `.unbounded`, 아니면 `.noRho7` 이다.
    static func burnJudgment(_ lines: [RouteObserveLine], group: String, resetAt: Double) -> RouteBurnJudgment {
        var points: [(at: Int64, u: Int64, rho: Int64?, m7: RouteObserveM7?, unlimited: Bool)] = []
        for line in lines where Double(line.at) < resetAt {
            guard let item = line.groups.first(where: { $0.group == group }), let itemReset = item.resetsAt,
                  WeeklyResetRecorder.sameReset(itemReset, resetAt), let u = item.u7Bp
            else { continue }
            points.append((line.at, u, item.rho7BpD, item.m7, item.fiveHourState == "unlimited"))
        }
        points = points.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }
            .map(\.element)
        guard points.contains(where: { !$0.unlimited && ($0.m7 != nil || ($0.rho ?? 0) > 0) }) else {
            return points.contains(where: \.unlimited) ? .unbounded : .noRho7
        }

        let ceiling = 10_000 - 2 * usageStepBp
        let dropBp = Int64((ObservationReportCore.dropThreshold * 10_000).rounded())
        var windows = 0, over = 0
        var maxRatioCenti: Int64?
        var end = 0
        for start in points.indices {
            end = max(end, start + 1)
            let (due, late) = points[start].at.addingReportingOverflow(w7LeadSeconds)
            if late { break }
            while end < points.count, points[end].at < due { end += 1 }
            guard end < points.count else { break }
            guard !points[start].unlimited,
                  let span = exact(points[end].at.subtractingReportingOverflow(points[start].at)),
                  let limit = startAllowance(m7: points[start].m7, rho: points[start].rho, span: span),
                  limit.value > 0,
                  let headroom = exact(ceiling.subtractingReportingOverflow(points[start].u)),
                  let room = exact(headroom.multipliedReportingOverflow(by: limit.scale)), room > limit.value,
                  let burn = exact(points[end].u.subtractingReportingOverflow(points[start].u)),
                  let excess = exact(burn.subtractingReportingOverflow(usageStepBp)),
                  let used = exact(excess.multipliedReportingOverflow(by: limit.scale)),
                  let scaled = exact(used.multipliedReportingOverflow(by: 100)),
                  !dropped(points[start...end].map(\.u), by: dropBp)
            else { continue }
            windows += 1
            if used > limit.value { over += 1 }
            var ratio = scaled / limit.value
            if scaled % limit.value > 0 { ratio += 1 }
            maxRatioCenti = max(maxRatioCenti ?? ratio, ratio)
        }
        guard let maxRatioCenti else { return .noWindow }
        return .judged(windows: windows, over: over, maxRatioCenti: maxRatioCenti)
    }

    /// 첫 값부터 따라가는 최댓값보다 `threshold` 이상 낮은 값이 뒤에 있는가.
    private static func dropped(_ values: [Int64], by threshold: Int64) -> Bool {
        guard var peak = values.first else { return false }
        for value in values.dropFirst() {
            let (floor, below) = peak.subtractingReportingOverflow(threshold)
            if !below, value <= floor { return true }
            peak = max(peak, value)
        }
        return false
    }

    /// 시작 줄의 허용량과 그 단위의 배율. `m7` 이 있으면 창 경계 허용량(bp × 10^6, 배율 10^6), 없고 ρ7 이 양수이면
    /// 선형 허용량(bp × 86400, 배율 86400)이다. 둘 다 아니거나 셈이 넘치면 `nil` 이다.
    private static func startAllowance(m7: RouteObserveM7?, rho: Int64?, span: Int64)
        -> (value: Int64, scale: Int64)? {
        if let m7 {
            guard let x5 = fiveHourBurn(m7, span: span),
                  let value = exact(m7.kPpm.multipliedReportingOverflow(by: x5))
            else { return nil }
            return (value, 1_000_000)
        }
        guard let rho, rho > 0, let value = exact(rho.multipliedReportingOverflow(by: span)) else { return nil }
        return (value, 86_400)
    }

    /// 5시간 창 길이(초)와 창 하나의 소진량(bp).
    private static let fiveHourSeconds: Int64 = 18_000
    private static let fiveHourFullBp: Int64 = 10_000

    /// 라우터와 같은 세 경우의 5시간 소진량 X5(span), bp. 셈이 넘치면 `nil` 이다.
    private static func fiveHourBurn(_ m7: RouteObserveM7, span: Int64) -> Int64? {
        func windows(_ seconds: Int64) -> Int64 { seconds <= 0 ? 0 : (seconds - 1) / fiveHourSeconds + 1 }
        let current: Int64, later: Int64
        if let u5 = m7.u5Bp, let t5 = m7.t5S {
            if t5 <= 0 {
                current = 0
                later = windows(span)
            } else {
                guard let left = exact(fiveHourFullBp.subtractingReportingOverflow(u5)),
                      let after = exact(span.subtractingReportingOverflow(t5))
                else { return nil }
                current = max(0, left)
                later = windows(after)
            }
        } else {
            current = 0
            guard let count = exact(windows(span).addingReportingOverflow(1)) else { return nil }
            later = count
        }
        guard let windowsAndPasses = exact(later.addingReportingOverflow(m7.p5)),
              let full = exact(fiveHourFullBp.multipliedReportingOverflow(by: windowsAndPasses))
        else { return nil }
        return exact(current.addingReportingOverflow(full))
    }

    private static func exact(_ result: (partialValue: Int64, overflow: Bool)) -> Int64? {
        result.overflow ? nil : result.partialValue
    }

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

    /// `m7` 객체. 객체가 아니거나, `k_ppm`·`p5` 가 정수가 아니거나, `u5_bp`·`t5_s` 가 정수도 null 도 아니면 `nil` 이다.
    private static func m7(_ slot: Slot) -> RouteObserveM7? {
        guard case .present(.object(let object)) = slot,
              let kPpm = integer(object.get("k_ppm")), let p5 = integer(object.get("p5")),
              let u5Bp = nullableInteger(object.get("u5_bp")), let t5S = nullableInteger(object.get("t5_s"))
        else { return nil }
        return RouteObserveM7(kPpm: kPpm, u5Bp: u5Bp, t5S: t5S, p5: p5)
    }

    /// 정수면 `.some(값)`, null 이면 `.some(nil)`, 그 밖(키 없음 포함)은 `nil` 이다.
    private static func nullableInteger(_ slot: Slot) -> Int64?? {
        if case .present(.null) = slot { return .some(nil) }
        guard let value = integer(slot) else { return nil }
        return .some(value)
    }

    private static func number(_ slot: Slot) -> Double? {
        guard case .present(.number(let value)) = slot, let double = value.doubleValue, double.isFinite else {
            return nil
        }
        return double
    }
}
