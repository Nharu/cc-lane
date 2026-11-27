import Foundation

/// 대조 명령 한 번의 결과. 종료 코드는 0 성공, 1 읽기 거부, 2 사용법 오류다.
package struct ObservationReport: Equatable, Sendable {
    package let exitCode: Int32
    package let out: [String]
    package let err: [String]
}

/// `cc-lane usage w7-report` 와 `cc-lane usage pass-trace` 의 코어. 읽기만 하고 아무것도 쓰지 않는다.
///
/// 출력에는 계정 id 와 시각만 싣는다 — 그룹은 구성 계정 id 로 보이고, 조직 식별자와 설정 디렉터리는 싣지
/// 않는다. 파일이 없으면 빈 자료로 보고 「기록 없음」을 보인다. 마지막에 원자료 경로를 한 줄씩 보인다.
///
/// w7-report 는 한 그룹의 이웃 두 행이 1.5주 넘게 벌어진 곳마다 「주차 빈칸」 줄을 행 줄들 뒤에 싣고, 빈칸이 하나라도
/// 있으면 놓친 리셋 기록의 경로와 보충 명령을 담은 요약 한 줄을 원자료 줄 앞에 싣는다. 빈칸이 없으면 두 줄 모두
/// 없다. 놓친 리셋 기록 파일은 읽지 않는다.
///
/// cc-cmds 판정이 ``CCCmdsPresence/absent`` 이면 라우터 관측 로그를 읽지 않고, 그 로그에서 오는 줄을 싣지 않는다 —
/// w7-report 행의 W7·W7 이상·6시간 소진 토막과 두 요약 줄(「6시간 소진 판정 불가」 포함), pass-trace 의 「첫 GRANT」
/// 줄, 원자료의 「라우터 관측 로그」 줄이다. 주차 빈칸 줄과 그 요약, 「기록 없음」, 종료 코드는 판정과 무관하다.
/// ``CCCmdsPresence/present`` 이면 판정이 없던 때와 바이트로 같다.
package struct ObservationReportCore: Sendable {
    let environment: UsageEnvironment
    let timeZone: TimeZone
    let ccCmds: CCCmdsPresence

    package init(environment: UsageEnvironment, timeZone: TimeZone, ccCmds: CCCmdsPresence) {
        self.environment = environment
        self.timeZone = timeZone
        self.ccCmds = ccCmds
    }

    /// 리셋 직전 관측이 이보다 낡으면 판정에서 뺀다(초).
    static let staleSeconds: Double = 1800
    /// W7 산출이 리셋보다 이만큼 넘게 앞서면 판정에서 뺀다(초). W7 은 리셋 6시간 전의 예측이고, 그 경계에서
    /// 6시간 넘게 물러난 예측은 남은 시간을 길게 잡아 작게 나오므로 리셋 6시간 전 예측과 섞어 셀 수 없다.
    static let w7StaleSeconds: Double = 43_200
    /// 「처음 낮아진 발행」을 찾는 범위(사용 표시 기준, 초).
    static let dropLookBehind: Int64 = 1800
    static let dropLookAhead: Int64 = 3600
    /// 사용률이 이만큼 이상 낮아져야 하락으로 본다.
    static let dropThreshold = 0.05
    /// 대조 행·이력 날짜 파일의 판독 상한.
    static let readLimit = 64 * 1024 * 1024

    // MARK: - w7-report

    package func w7Report() -> ObservationReport {
        let rows: [WeeklyResetRow]
        let file = environment.weeklyResetsFile
        switch BoundedFileRead.read(file, limit: Self.readLimit) {
        case .contents(let data):
            rows = WeeklyResetRow.parse(data)
        case .unavailable where !FileManager.default.fileExists(atPath: file.path):
            rows = []
        case .unavailable, .oversize:
            return ObservationReport(exitCode: 1, out: [], err: ["cc-lane: 거부: 주간 리셋 대조 행을 읽지 못했다(\(file.path))"])
        }
        // 관측 로그를 읽지 못해도 거부하지 않는다 — 거부하면 6시간 소진 판정과 무관한 「W7 이상」 판정까지 끊긴다.
        let observe: [RouteObserveLine]?
        let observeFile = environment.routeObserveFile
        if rows.isEmpty || ccCmds == .absent {
            observe = []
        } else {
            switch BoundedFileRead.read(observeFile, limit: RouteObserveLog.readLimit) {
            case .contents(let data):
                observe = RouteObserveLog.parse(data)
            case .unavailable where !FileManager.default.fileExists(atPath: observeFile.path):
                observe = []
            case .unavailable, .oversize:
                observe = nil
            }
        }
        var out: [String] = []
        var judged = 0, atLeast = 0, missingW7 = 0, zeroW7 = 0, staleW7 = 0, stale = 0
        var burnJudged = 0, burnWithin = 0, noRho7 = 0, unbounded = 0, noWindow = 0
        for row in rows {
            let members = row.members.isEmpty ? "(구성 계정 없음)" : row.members.joined(separator: ", ")
            var parts = ["구성 계정 \(members)", "리셋 \(time(row.resetAt))"]
            guard ccCmds == .present else {
                // 라우터 관측에서 오는 토막 없이 cc-lane 자신의 관측(리셋과 리셋 직전 잔여)만 싣는다.
                parts.append(leftoverText(row))
                out.append(parts.joined(separator: " · "))
                continue
            }
            if let w7 = row.w7Bp {
                parts.append("W7 \(percent(bp: w7))" + (row.w7At.map { " (\(time(Double($0))) 산출)" } ?? ""))
            } else {
                parts.append("W7 기록 없음")
            }
            parts.append(leftoverText(row))
            if row.w7Bp == nil {
                missingW7 += 1
                parts.append("W7 이상 판정 제외(W7 기록 없음)")
            } else if row.w7Bp == 0 {
                // 여기의 0 은 5시간 한도 없음 그룹에 라우터가 싣는 0 이거나, 남은 양보다 최대 소진량이 커서 0 으로
                // 잘린 계산값이다. 어느 쪽이든 `leftover_bp ≥ 0` 이 늘 참이라 판정력이 없다.
                zeroW7 += 1
                parts.append("W7 이상 판정 제외(W7 0)")
            } else if row.resetAt - Double(row.w7At ?? Int64.min) > Self.w7StaleSeconds {
                // 경계 직전 줄의 주간 창이 `known` 이 아니면 관측 로그 판독은 더 앞선 예측으로 물러나고, 그 나이를
                // 제한하지 않는다. 산출 시각이 없는 W7 도 나이를 알 수 없으므로 여기서 뺀다.
                staleW7 += 1
                parts.append("W7 이상 판정 제외(W7 낡음)")
            } else if let observed = row.leftoverObservedAt, row.leftoverBp != nil,
                      row.resetAt - observed <= Self.staleSeconds {
                judged += 1
                let verdict = row.leftoverBp! >= row.w7Bp!
                if verdict { atLeast += 1 }
                parts.append("W7 이상 \(verdict ? "예" : "아니오")")
            } else {
                stale += 1
                parts.append("W7 이상 판정 제외(관측 낡음)")
            }
            if let observe {
                let burn = RouteObserveLog.burnJudgment(observe, group: row.group, resetAt: row.resetAt)
                switch burn {
                case .noRho7:
                    noRho7 += 1
                    parts.append("6시간 소진 판정 제외(ρ7 기록 없음)")
                case .unbounded:
                    unbounded += 1
                    parts.append("6시간 소진 판정 제외(5시간 한도 없음)")
                case .noWindow:
                    noWindow += 1
                    parts.append("6시간 소진 판정 제외(대조 구간 없음)")
                case .judged(let windows, let over, let maxRatioCenti):
                    burnJudged += 1
                    let within = burn.withinRho7 == true
                    if within { burnWithin += 1 }
                    parts.append("6시간 소진 ρ7 이하 \(within ? "예" : "아니오") (구간 \(windows) · 초과 \(over) · "
                                 + "최대 소진비 \(centi(maxRatioCenti)))")
                }
            } else {
                parts.append("6시간 소진 판정 제외(관측 로그 판독 불가)")
            }
            out.append(parts.joined(separator: " · "))
        }
        let gaps = Self.weeklyGaps(rows)
        for gap in gaps {
            let members = gap.next.members.isEmpty ? "(구성 계정 없음)" : gap.next.members.joined(separator: ", ")
            out.append("주차 빈칸 · 구성 계정 \(members) · 리셋 \(time(gap.previous.resetAt)) ~ \(time(gap.next.resetAt)) "
                       + "사이 대조 행 없음")
        }
        if rows.isEmpty {
            out.append("기록 없음")
        } else if ccCmds == .present {
            out.append("판정 가능한 \(judged)번 중 \(atLeast)번이 W7 이상 (W7 기록 없음 \(missingW7), W7 0 \(zeroW7), W7 낡음 \(staleW7), 관측 낡음 \(stale))")
            if observe == nil {
                out.append("6시간 소진 판정 불가 — 관측 로그를 읽지 못했다(\(observeFile.path))")
            } else {
                out.append("6시간 소진 판정 가능한 \(burnJudged)번 중 \(burnWithin)번이 ρ7 이하 (ρ7 기록 없음 \(noRho7), 5시간 한도 없음 \(unbounded), 대조 구간 없음 \(noWindow))")
            }
        }
        if !gaps.isEmpty {
            out.append("주차 빈칸 \(gaps.count)곳 — 놓친 리셋 기록 \(environment.weeklyResetMissesFile.path), "
                       + "이력이 남아 있으면 cc-lane usage backfill-resets 로 보충한다")
        }
        return ObservationReport(exitCode: 0, out: out + sources(), err: [])
    }

    /// 그룹마다 행을 리셋 시각 순으로 놓았을 때 이웃 두 행의 리셋 시각 차가 놓친 리셋 문턱(1.5주)을 넘는 곳.
    /// 순서는 그룹이 행 파일에 처음 나온 순, 그 안에서는 시각 순이다. 같은 리셋의 두 행은 차가 허용 오차 안이라
    /// 빈칸이 되지 않는다. 그룹의 첫 행 앞과 마지막 행 뒤는 보지 않는다.
    static func weeklyGaps(_ rows: [WeeklyResetRow]) -> [(previous: WeeklyResetRow, next: WeeklyResetRow)] {
        var order: [String] = []
        var byGroup: [String: [WeeklyResetRow]] = [:]
        for row in rows {
            if byGroup[row.group] == nil { order.append(row.group) }
            byGroup[row.group, default: []].append(row)
        }
        var gaps: [(previous: WeeklyResetRow, next: WeeklyResetRow)] = []
        for group in order {
            let sorted = (byGroup[group] ?? []).enumerated()
                .sorted { ($0.element.resetAt, $0.offset) < ($1.element.resetAt, $1.offset) }
                .map(\.element)
            for index in sorted.indices.dropFirst()
            where sorted[index].resetAt - sorted[index - 1].resetAt > WeeklyResetRecorder.missedResetSeconds {
                gaps.append((sorted[index - 1], sorted[index]))
            }
        }
        return gaps
    }

    // MARK: - pass-trace

    /// 인자가 있으면 그 리셋권 하나, 없으면 사용 표시 시각이 이력 보존 기간 안에 드는 리셋권 모두.
    package func passTrace(id: String?, now: Int64) -> ObservationReport {
        let passes: [ResetPass]
        switch ResetPassStore(file: environment.resetPassFile).read() {
        case .absent:
            passes = []
        case .present(let record):
            passes = record.passes
        case .unreadable:
            return ObservationReport(
                exitCode: 1, out: [],
                err: ["cc-lane: 거부: 리셋권 기록 판독 실패(\(environment.resetPassFile.path))"])
        }
        let selected: [ResetPass]
        if let id {
            selected = passes.filter { $0.id == id }
        } else {
            let since = now - UsageHistory(directory: environment.usageHistoryDirectory).retentionDays * 86_400
            selected = passes.filter { ($0.usedAtEpoch ?? Int64.min) >= since }
                .sorted { ($0.usedAtEpoch ?? 0, $0.id) < ($1.usedAtEpoch ?? 0, $1.id) }
        }
        guard !selected.isEmpty else {
            return ObservationReport(exitCode: 0, out: ["기록 없음"] + sources(), err: [])
        }
        let observe = ccCmds == .present ? RouteObserveLog(file: environment.routeObserveFile).read() : []
        var out: [String] = []
        for pass in selected {
            out += trace(pass, observe: observe)
        }
        return ObservationReport(exitCode: 0, out: out + sources(), err: [])
    }

    private func trace(_ pass: ResetPass, observe: [RouteObserveLine]) -> [String] {
        let head = "리셋권 \(pass.id) · 계정 \(pass.account) · 종류 \(pass.kind.rawValue)"
        guard let used = pass.usedAtEpoch else { return [head + " · 사용 표시 없음"] }
        var lines = [head + " · 사용 표시 \(time(Double(used)))"]
        let history = historyLines(account: pass.account, from: used - Self.dropLookBehind,
                                   through: used + Self.dropLookAhead)
        let covered = pass.kind.coveredWindows
        let windows = ResetPassWindow.allCases.filter { covered.isEmpty || covered.contains($0) }
        var firstDrop: Int64?
        for window in windows {
            let label = window == .fiveHour ? "5시간 창" : "주간 창"
            guard let drop = Self.firstDrop(history, window: window, used: used) else {
                lines.append("  \(label): 처음 낮아진 발행 없음")
                continue
            }
            firstDrop = min(firstDrop ?? drop.at, drop.at)
            var text = "  \(label): 처음 낮아진 발행 \(time(Double(drop.at))) · 사용률 \(ratio(drop.before.u)) → "
                + ratio(drop.after.u)
            if window == .fiveHour {
                text += " · resets_at \(drop.before.resetsAt.map(time) ?? "없음") → \(drop.after.resetsAt.map(time) ?? "없음")"
            }
            lines.append(text)
        }
        let org = history.last(where: { $0.at <= used + Self.dropLookAhead })?.orgHash
        let group = BorrowPolicy.groupKey(orgHash: org, id: pass.account)
        guard ccCmds == .present else { return lines }
        if let grant = RouteObserveLog.firstGrant(observe, group: group, notBefore: firstDrop ?? used) {
            lines.append("  첫 GRANT \(time(Double(grant.at))) · 계정 \(grant.account ?? "없음") · basis \(grant.basis ?? "없음")")
        } else {
            lines.append("  첫 GRANT 없음")
        }
        return lines
    }

    /// 범위 안에서 그 창의 `u` 가 바로 앞 줄보다 문턱 이상 낮은 첫 줄. 바로 앞 줄은 범위 밖이어도 된다.
    static func firstDrop(_ history: [UsageHistoryLine], window: ResetPassWindow, used: Int64)
        -> (at: Int64, before: UsageHistoryLine.Window, after: UsageHistoryLine.Window)? {
        guard history.count >= 2 else { return nil }
        for index in 1..<history.count {
            let line = history[index]
            guard line.at >= used - dropLookBehind, line.at <= used + dropLookAhead,
                  let after = line.window(window), let before = history[index - 1].window(window)
            else { continue }
            // 이진 분수 오차로 0.05 차이가 문턱 아래로 떨어지지 않게 아주 작은 여유를 둔다.
            if before.u - after.u >= dropThreshold - 1e-9 { return (line.at, before, after) }
        }
        return nil
    }

    /// 그 계정의 이력 줄을 시각 순으로. 범위가 걸친 날짜 파일과 그 전날 파일만 연다.
    private func historyLines(account: String, from: Int64, through: Int64) -> [UsageHistoryLine] {
        let directory = environment.usageHistoryDirectory
        let first = UTCDay(epoch: from).number - 1
        let last = UTCDay(epoch: through).number
        var found: [UsageHistoryLine] = []
        for day in first...last {
            let file = directory.appendingPathComponent(UTCDay(number: day).fileName)
            guard case .contents(let data) = BoundedFileRead.read(file, limit: Self.readLimit) else { continue }
            found += UsageHistoryLine.parse(data).filter { $0.account == account && $0.at <= through }
        }
        return found.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element)
    }

    // MARK: - 표현

    private func sources() -> [String] {
        var lines = [
            "원자료: 대조 행 \(environment.weeklyResetsFile.path)",
            "원자료: 사용량 이력 \(environment.usageHistoryDirectory.path)",
        ]
        if ccCmds == .present {
            lines.append("원자료: 라우터 관측 로그 \(environment.routeObserveFile.path)")
        }
        lines.append("원자료: 리셋권 기록 \(environment.resetPassFile.path)")
        return lines
    }

    /// 행의 리셋 직전 잔여 토막.
    private func leftoverText(_ row: WeeklyResetRow) -> String {
        if let leftover = row.leftoverBp, let observed = row.leftoverObservedAt {
            return "리셋 직전 잔여 \(percent(bp: leftover)) (\(time(observed)) 관측)"
        }
        return "리셋 직전 잔여 없음"
    }

    func time(_ epoch: Double) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: epoch))
    }

    func percent(bp: Int64) -> String {
        String(format: "%.2f%%", Double(bp) / 100)
    }

    /// 백분의 일 단위 정수를 부호째 소수 둘째 자리로. 0 은 부호 없이 `0.00` 이다.
    private func centi(_ value: Int64) -> String {
        let magnitude = value.magnitude
        let fraction = magnitude % 100 < 10 ? "0\(magnitude % 100)" : "\(magnitude % 100)"
        return (value < 0 ? "-" : "") + "\(magnitude / 100).\(fraction)"
    }

    private func ratio(_ u: Double) -> String {
        String(format: "%.1f%%", u * 100)
    }
}
