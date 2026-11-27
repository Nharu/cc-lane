import Darwin
import Foundation

/// `cc-lane usage backfill-resets [--dry-run]` 의 코어. 사용량 이력에서 대조 행이 없는 지나간 주간 리셋을 찾아
/// 행 파일(`weekly-resets.jsonl`)에 덧붙인다.
///
/// 대조 행 기록자의 기억 규칙을 이력 줄 위에서 다시 한다 — 리셋 전 마지막 관측이 그 리셋을 보였으면 그 리셋은
/// 지나갔고, 그 리셋의 가장 늦은 관측이 행의 잔여가 된다. 순서:
///
/// 1. 이력 디렉터리에서 `YYYY-MM-DD.jsonl` 날짜 파일을 날짜 순으로 모두 읽는다. 디렉터리가 없으면 빈 이력이다.
///    디렉터리를 나열하지 못하거나 날짜 파일 하나라도 읽지 못하거나 판독 상한을 넘으면 거부한다 — 빠진 날이
///    진짜 다음 리셋을 보인 줄을 담고 있었다면 4의 판정이 뒤집혀 틀린 행을 쓰고, 행 파일은 정리하지 않는 파일이라
///    틀린 행은 사람이 손으로 지워야 하기 때문이다.
/// 2. 주간 창의 `u`·`resets_at`·`observed_at` 이 모두 있는 줄만 파일 순서(날짜 순, 파일 안 순서)대로 쓴다. 그룹은
///    그 줄의 조직 해시와 계정으로 라우터와 같은 규칙으로 정하므로, 다른 조직으로 관측되던 줄은 원래 그룹에 세지
///    않는다.
/// 3. 그룹마다 리셋 시각을 정렬해 이웃 차가 같은 리셋 허용 오차 이하인 것을 한 리셋으로 묶는다. 대표 관측은 묶음
///    가운데 `observed_at` 이 가장 늦은 줄(같으면 `u` 가 큰 줄, 그래도 같으면 파일 순서가 나중인 줄)이다. 구성
///    계정은 대표 줄과 같은 `at` 의 줄 가운데 그 그룹의 계정이다.
/// 4. 리셋 시각이 명령 시각 이하이고, 그 그룹의 줄 가운데 `at` 이 리셋 시각보다 앞선 마지막 줄이 같은 리셋을
///    보였을 때만 지나간 리셋이다. 트래커가 리셋 직후 잠시 내는 자리값 리셋 시각은 그 시각 전에 진짜 다음 리셋으로
///    바뀌므로 이 판정에서 빠진다. 앞선 줄이 없는 리셋도 빠진다.
/// 5. 미리 보기가 아니고 남은 리셋이 있으면 발행기와 같은 잠금 파일을 같은 함수로 잡고 끝까지 쥔다 — 막 지난
///    리셋을 발행과 보충이 함께 쓰지 않게. 미리 보기는 읽기만 하므로 잠금을 잡지 않는다.
/// 6. 행 파일에 같은 그룹이고 같은 리셋인 행이 있는 리셋은 뺀다.
/// 7. 남은 리셋을 리셋 시각 순(같으면 그룹이 이력에 처음 나온 순)으로 놓고 대조 행 기록자의 행 함수로 행을 만들어
///    한 번에 덧붙인다. 행 모양과 W7 선택은 기록자와 같고 `detected_at` 만 명령 시각이다.
///
/// 출력에는 계정 id 와 시각만 싣고 조직 해시와 그룹 키는 싣지 않는다. 기억 파일은 읽지도 쓰지도 않는다.
///
/// cc-cmds 판정이 ``CCCmdsPresence/absent`` 이면 라우터 관측 로그를 읽지 않아 덧붙이는 행의 W7 칸이 비고, 보충 줄의
/// W7 토막과 원자료의 「라우터 관측 로그」 줄을 싣지 않는다. 행 모양과 종료 코드는 판정과 무관하다.
package struct WeeklyResetBackfill: Sendable {
    let environment: UsageEnvironment
    let timeZone: TimeZone
    let ccCmds: CCCmdsPresence
    /// 발행기 잠금을 기다리는 예산. 발행기의 기본값과 같다.
    var lockBudget: Duration = .seconds(5)

    package init(environment: UsageEnvironment, timeZone: TimeZone, ccCmds: CCCmdsPresence) {
        self.environment = environment
        self.timeZone = timeZone
        self.ccCmds = ccCmds
    }

    /// 이력 줄 하나의 주간 창 관측.
    private struct Observation {
        let order: Int
        let at: Int64
        let account: String
        let group: String
        let resetAt: Double
        let observedAt: Double
        let utilization: Double
    }

    package func run(now: Int64, dryRun: Bool) -> ObservationReport {
        let lines: [UsageHistoryLine]
        switch readHistory() {
        case .success(let read): lines = read
        case .failure(let refusal): return refusal.report
        }
        let dues = Self.passedResets(lines, now: now)
        var fd: Int32 = -1
        defer {
            if fd >= 0 {
                _ = flock(fd, LOCK_UN)
                close(fd)
            }
        }
        var fresh: [WeeklyResetRecorder.Due] = []
        if !dues.isEmpty {
            if !dryRun {
                do throws(UsagePublishError) {
                    fd = try UsagePublisher.lock(UsagePublisher.lockFile(environment), budget: lockBudget)
                } catch {
                    return Self.refuse(render(error))
                }
            }
            let rowsFile = environment.weeklyResetsFile
            let existing: [(group: String, resetAt: Double)]
            switch BoundedFileRead.read(rowsFile, limit: WeeklyResetRecorder.readLimit) {
            case .contents(let data):
                existing = WeeklyResetRecorder.recorded(data)
            case .unavailable where !FileManager.default.fileExists(atPath: rowsFile.path):
                existing = []
            case .unavailable, .oversize:
                return Self.refuse("주간 리셋 대조 행을 읽지 못했다(\(rowsFile.path))")
            }
            fresh = dues.filter { due in
                !existing.contains { $0.group == due.group && WeeklyResetRecorder.sameReset($0.resetAt, due.resetAt) }
            }
        }
        let observe = fresh.isEmpty || ccCmds == .absent ? [] : RouteObserveLog(file: environment.routeObserveFile).read()
        if !fresh.isEmpty, !dryRun {
            var bytes = Data()
            for due in fresh {
                bytes.append(contentsOf: CanonJSON.encode(
                    .object(WeeklyResetRecorder.row(due, now: now, observe: observe)), .compact))
                bytes.append(0x0A)
            }
            if let code = JSONLineAppend.append(bytes, to: environment.weeklyResetsFile) {
                return Self.refuse("주간 리셋 대조 행 덧붙이기 실패 errno=\(code)(\(environment.weeklyResetsFile.path))")
            }
        }
        let format = ObservationReportCore(environment: environment, timeZone: timeZone, ccCmds: ccCmds)
        var out: [String] = []
        for due in fresh {
            let members = due.members.isEmpty ? "(구성 계정 없음)" : due.members.joined(separator: ", ")
            var parts = ["보충", "구성 계정 \(members)", "리셋 \(format.time(due.resetAt))",
                         "리셋 직전 잔여 \(format.percent(bp: WeeklyResetRecorder.leftoverBp(due.utilization))) "
                             + "(\(format.time(due.observedAt)) 관측)"]
            // W7 토막은 라우터 관측에서 오므로 cc-cmds 가 없으면 싣지 않는다.
            if ccCmds == .present {
                if let w7 = RouteObserveLog.lastW7(observe, group: due.group, resetAt: due.resetAt) {
                    parts.append("W7 \(format.percent(bp: w7.w7Bp)) (\(format.time(Double(w7.at))) 산출)")
                } else {
                    parts.append("W7 기록 없음")
                }
            }
            out.append(parts.joined(separator: " · "))
        }
        if fresh.isEmpty {
            out.append("보충할 행 없음")
        } else if dryRun {
            out.append("보충할 행 \(fresh.count)개 — --dry-run 이라 쓰지 않았다")
        } else {
            out.append("보충한 행 \(fresh.count)개")
        }
        out += [
            "원자료: 대조 행 \(environment.weeklyResetsFile.path)",
            "원자료: 사용량 이력 \(environment.usageHistoryDirectory.path)",
        ]
        if ccCmds == .present {
            out.append("원자료: 라우터 관측 로그 \(environment.routeObserveFile.path)")
        }
        return ObservationReport(exitCode: 0, out: out, err: [])
    }

    // MARK: - 이력

    private struct Refusal: Error {
        let report: ObservationReport
    }

    /// 날짜 파일을 날짜 순으로 모두 읽어 줄을 파일 순서대로 돌려준다. 하나라도 읽지 못하면 거부다.
    private func readHistory() -> Result<[UsageHistoryLine], Refusal> {
        let directory = environment.usageHistoryDirectory
        var info = stat()
        if lstat(directory.path, &info) != 0, errno == ENOENT { return .success([]) }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            return .failure(Refusal(report: Self.refuse("사용량 이력을 읽지 못했다(\(directory.path))")))
        }
        let days = names.compactMap(UTCDay.init(fileName:)).sorted { $0.number < $1.number }
        var lines: [UsageHistoryLine] = []
        for day in days {
            let file = directory.appendingPathComponent(day.fileName)
            guard case .contents(let data) = BoundedFileRead.read(file, limit: ObservationReportCore.readLimit) else {
                return .failure(Refusal(report: Self.refuse("사용량 이력을 읽지 못했다(\(file.path))")))
            }
            lines += UsageHistoryLine.parse(data)
        }
        return .success(lines)
    }

    /// 이력 줄에서 지나간 리셋의 대표 관측. 리셋 시각 순, 같으면 그룹이 이력에 처음 나온 순이다.
    static func passedResets(_ lines: [UsageHistoryLine], now: Int64) -> [WeeklyResetRecorder.Due] {
        var observations: [Observation] = []
        var groupOrder: [String] = []
        for (order, line) in lines.enumerated() {
            guard let window = line.sevenDay, let resetAt = window.resetsAt, let observedAt = window.observedAt
            else { continue }
            let group = BorrowPolicy.groupKey(orgHash: line.orgHash, id: line.account)
            if !groupOrder.contains(group) { groupOrder.append(group) }
            observations.append(Observation(order: order, at: line.at, account: line.account, group: group,
                                            resetAt: resetAt, observedAt: observedAt, utilization: window.u))
        }
        let moment = Double(now)
        var dues: [(rank: Int, due: WeeklyResetRecorder.Due)] = []
        for (rank, group) in groupOrder.enumerated() {
            let members = observations.filter { $0.group == group }
            for cluster in clusters(members.map(\.resetAt).sorted()) {
                let bundle = members.filter { $0.resetAt >= cluster.lower && $0.resetAt <= cluster.upper }
                guard let chosen = bundle.max(by: { later($1, than: $0) }), chosen.resetAt <= moment else { continue }
                let before = members.filter { Double($0.at) < chosen.resetAt }
                    .max { ($0.at, $0.order) < ($1.at, $1.order) }
                guard let before, WeeklyResetRecorder.sameReset(before.resetAt, chosen.resetAt) else { continue }
                var accounts: [String] = []
                for line in lines where line.at == chosen.at
                    && BorrowPolicy.groupKey(orgHash: line.orgHash, id: line.account) == group
                    && !accounts.contains(line.account) {
                    accounts.append(line.account)
                }
                dues.append((rank, WeeklyResetRecorder.Due(group: group, resetAt: chosen.resetAt, members: accounts,
                                                            utilization: chosen.utilization,
                                                            observedAt: chosen.observedAt)))
            }
        }
        return dues.sorted { ($0.due.resetAt, $0.rank) < ($1.due.resetAt, $1.rank) }.map(\.due)
    }

    /// 정렬된 리셋 시각을 이웃 차가 같은 리셋 허용 오차 이하인 묶음으로. 묶음은 가장 이른 시각과 가장 늦은 시각이다.
    private static func clusters(_ sorted: [Double]) -> [(lower: Double, upper: Double)] {
        var found: [(lower: Double, upper: Double)] = []
        for value in sorted {
            if let last = found.last, value - last.upper <= BorrowPolicyConfig.resetToleranceSeconds {
                found[found.count - 1].upper = value
            } else {
                found.append((value, value))
            }
        }
        return found
    }

    /// 대표 관측의 순서 — `observed_at` 이 늦은 쪽, 같으면 `u` 가 큰 쪽, 그래도 같으면 파일 순서가 나중인 쪽.
    private static func later(_ a: Observation, than b: Observation) -> Bool {
        (a.observedAt, a.utilization, a.order) > (b.observedAt, b.utilization, b.order)
    }

    // MARK: - 표현

    private static func refuse(_ reason: String) -> ObservationReport {
        ObservationReport(exitCode: 1, out: [], err: ["cc-lane: 거부: \(reason)"])
    }

    /// 잠금 실패의 사유. 발행기의 거부 줄과 같은 토큰이다. 잠금 함수는 두 케이스만 던진다.
    private func render(_ error: UsagePublishError) -> String {
        switch error {
        case .lockTimedOut(let path): return "lock-timeout \(path)"
        case .lockFailed(let path, let code): return "lock-failed errno=\(code) \(path)"
        default: return "lock-failed \(UsagePublisher.lockFile(environment).path)"
        }
    }
}
