import Foundation

/// `cc-lane phase …` 동사 하나의 결과. 종료 코드와 표준 출력·표준 오류에 낼 줄이다.
///
/// 줄에는 기록 경로·단계·시각만 싣는다. 시스템 오류 문면은 싣지 않는다.
package struct PhaseCommandReport: Equatable, Sendable {
    package let exit: Int32
    package let out: [String]
    package let err: [String]
}

/// `cc-lane phase` 의 인자 해석과 판단. 실행 타깃은 환경을 풀어 이 코어를 부르고 돌려받은 줄을 쓰기만 한다.
///
/// 지금 시각과 시간대는 주입받는다 — `HH:MM` 마감은 그 시간대에서 지금보다 엄격히 뒤의 다음 그 시각이다.
package struct PhaseCommandCore: Sendable {
    /// 종료 코드. 0 성공, 1 거부(잠금 시간 초과·쓰기 실패·`status` 의 기록 읽기 실패), 2 사용법 오류.
    package enum Code {
        package static let success: Int32 = 0
        package static let refused: Int32 = 1
        package static let usage: Int32 = 2
    }

    package static let usage = """
        사용법:
          cc-lane phase burst --for <기간>
          cc-lane phase burst --until <마감>
          cc-lane phase rest
          cc-lane phase length <기간>|default
          cc-lane phase status

        운용 단계는 쉼(rest)과 몰아 쓰기(burst) 둘이고 기본은 쉼이다. burst 는 마감을 붙여 켜고, 마감이
        지나면 라우터가 쉼으로 읽는다. 몰아 쓰기 중에 다시 burst 하면 마감을 갈아 끼운다. 기간은 8h·90m·8h30m
        꼴이고, 마감은 시간대가 붙은 ISO8601 시각이나 HH:MM(이 기기 시간대에서 지금보다 뒤의 다음 그 시각)이며
        지금부터 24시간 안이어야 한다. length 는 다음 몰아 쓰기 시간(1분–24시간, default 는 8h)이고 단계를
        바꾸지 않는다. 라우터는 쉼의 문턱을 이 값에서 유도한다. 모든 동사가 기록 파일 경로를 보인다.

        종료 코드: 0 성공 · 1 거부 · 2 사용법·환경 오류
        """

    let store: PhaseStore
    let timeZone: TimeZone
    /// 지금(epoch 초).
    let now: Int64

    package init(environment: UsageEnvironment, timeZone: TimeZone, now: Int64) {
        self.init(store: PhaseStore(environment: environment), timeZone: timeZone, now: now)
    }

    init(store: PhaseStore, timeZone: TimeZone, now: Int64) {
        self.store = store
        self.timeZone = timeZone
        self.now = now
    }

    // MARK: 진입

    package func run(_ arguments: [String]) -> PhaseCommandReport {
        guard let verb = arguments.first else { return Self.usageError(nil) }
        let rest = Array(arguments.dropFirst())
        do throws(PhaseCommandError) {
            switch verb {
            case "help", "-h", "--help":
                _ = try PhaseArguments.parse(rest, valued: [], positional: 0...0)
                return PhaseCommandReport(exit: Code.success, out: [Self.usage], err: [])
            case "burst":
                let parsed = try PhaseArguments.parse(rest, valued: ["--for", "--until"], positional: 0...0)
                switch (parsed.values["--for"], parsed.values["--until"]) {
                case (let forText?, nil):
                    return try burst(until: try deadline(forDuration: forText))
                case (nil, let untilText?):
                    return try burst(until: try deadline(until: untilText))
                case (nil, nil):
                    throw .usage("burst 는 --for 나 --until 이 필요하다")
                case (.some, .some):
                    throw .usage("--for 와 --until 은 함께 쓸 수 없다")
                }
            case "rest":
                _ = try PhaseArguments.parse(rest, valued: [], positional: 0...0)
                return try write { () throws(PhaseStoreError) in try store.declareRest(now: now) } describe: { _ in
                    "쉼"
                }
            case "length":
                let parsed = try PhaseArguments.parse(rest, valued: [], positional: 1...1)
                let seconds = try Self.burstLength(parsed.positional[0])
                return try write { () throws(PhaseStoreError) in try store.setBurstLength(seconds, now: now) } describe: {
                    "몰아 쓰기 시간: \(Self.lengthText($0.burstLengthSeconds))"
                }
            case "status":
                _ = try PhaseArguments.parse(rest, valued: [], positional: 0...0)
                return try status()
            default:
                throw .usage("모르는 하위 명령: phase \(verb)")
            }
        } catch {
            switch error {
            case .usage(let message): return Self.usageError(message)
            case .refused(let lines): return PhaseCommandReport(exit: Code.refused, out: [], err: lines)
            }
        }
    }

    // MARK: 동사

    private func burst(until: Int64) throws(PhaseCommandError) -> PhaseCommandReport {
        try write { () throws(PhaseStoreError) in try store.declareBurst(until: until, now: now) } describe: {
            "몰아 쓰기: 마감 \(epochText($0.untilEpoch ?? until))"
        }
    }

    private func write(_ body: () throws(PhaseStoreError) -> PhaseWriteResult,
                       describe: (OperatingPhaseRecord) -> String) throws(PhaseCommandError) -> PhaseCommandReport {
        let result: PhaseWriteResult
        do {
            result = try body()
        } catch {
            throw .refused(render(error))
        }
        let warning = result.overwroteUnreadable
            ? ["cc-lane: 경고: 읽을 수 없는 기존 기록을 덮어쓴다 \(store.file.path)"] : []
        return PhaseCommandReport(exit: Code.success, out: [describe(result.record), recordLine], err: warning)
    }

    /// 판독 범주 (a) 는 거부하고, 손상은 라우터와 같은 쉼/`corrupt` 로 보인다.
    private func status() throws(PhaseCommandError) -> PhaseCommandReport {
        let read = store.read()
        if case .unreadable = read { throw .refused(["cc-lane: 거부: record-unreadable \(store.file.path)"]) }
        let verdict = OperatingPhaseVerdict.judge(read, now: now)
        return PhaseCommandReport(exit: Code.success, out: [
            recordLine,
            "단계: \(verdict.phase.rawValue)",
            "단계 출처: \(verdict.source.rawValue)",
            "기한: " + (verdict.untilEpoch.map(epochText) ?? "-"),
            "몰아 쓰기 시간: \(Self.lengthText(verdict.burstLengthSeconds))",
            "몰아 쓰기 시간 출처: \(verdict.burstLengthSource.rawValue)",
        ], err: [])
    }

    // MARK: 입력

    private func deadline(forDuration text: String) throws(PhaseCommandError) -> Int64 {
        let seconds = try Self.duration(text)
        guard seconds <= OperatingPhaseRecord.maxDeadlineSeconds else {
            throw .usage("마감은 지금부터 \(OperatingPhaseRecord.maxDeadlineSeconds)초 안이어야 한다: \(text)")
        }
        return now + seconds
    }

    private func deadline(until text: String) throws(PhaseCommandError) -> Int64 {
        guard let until = Self.parseDeadline(text, timeZone: timeZone, now: now) else {
            throw .usage("--until 은 시간대가 붙은 ISO8601 시각이나 HH:MM 이어야 한다: \(text)")
        }
        guard until > now else { throw .usage("마감이 미래가 아니다: \(epochText(until))") }
        guard until - now <= OperatingPhaseRecord.maxDeadlineSeconds else {
            throw .usage("마감은 지금부터 \(OperatingPhaseRecord.maxDeadlineSeconds)초 안이어야 한다: \(epochText(until))")
        }
        return until
    }

    /// `8h`·`90m`·`8h30m` 꼴의 0 보다 큰 기간(초).
    static func duration(_ text: String) throws(PhaseCommandError) -> Int64 {
        let invalid = PhaseCommandError.usage("기간은 8h·90m·8h30m 꼴이어야 한다: \(text)")
        var hours: Int64?
        var minutes: Int64?
        var digits = ""
        for character in text {
            if character.isASCII, character.isNumber {
                digits.append(character)
                continue
            }
            guard !digits.isEmpty, let value = Int64(digits) else { throw invalid }
            digits = ""
            switch character {
            case "h" where hours == nil && minutes == nil: hours = value
            case "m" where minutes == nil: minutes = value
            default: throw invalid
            }
        }
        guard digits.isEmpty, hours != nil || minutes != nil else { throw invalid }
        let (fromHours, hoursOverflow) = (hours ?? 0).multipliedReportingOverflow(by: 3600)
        let (fromMinutes, minutesOverflow) = (minutes ?? 0).multipliedReportingOverflow(by: 60)
        let (total, totalOverflow) = fromHours.addingReportingOverflow(fromMinutes)
        guard !hoursOverflow, !minutesOverflow, !totalOverflow, total > 0 else { throw invalid }
        return total
    }

    /// `length` 의 값. `default` 는 기본값이고, 그 밖은 범위 안의 기간이다.
    static func burstLength(_ text: String) throws(PhaseCommandError) -> Int64 {
        if text == "default" { return OperatingPhaseRecord.defaultBurstLength }
        let seconds = try duration(text)
        let range = OperatingPhaseRecord.burstLengthRange
        guard range.contains(seconds) else {
            throw .usage("몰아 쓰기 시간은 \(range.lowerBound)–\(range.upperBound)초여야 한다: \(text)")
        }
        return seconds
    }

    /// 시간대가 붙은 ISO8601 시각(소수 초 허용, 초 아래는 버린다), 또는 주어진 시간대에서 지금보다 엄격히 뒤의
    /// 다음 `HH:MM`. 날짜만 있거나 시간대가 없는 시각은 받지 않는다.
    static func parseDeadline(_ text: String, timeZone: TimeZone, now: Int64) -> Int64? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isNumber } }) {
            guard let hour = Int(parts[0]), let minute = Int(parts[1]), (0...23).contains(hour),
                  (0...59).contains(minute)
            else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            guard let date = calendar.nextDate(after: Date(timeIntervalSince1970: TimeInterval(now)),
                                               matching: DateComponents(hour: hour, minute: minute, second: 0),
                                               matchingPolicy: .nextTime)
            else { return nil }
            return Int64(date.timeIntervalSince1970.rounded(.down))
        }
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime],
                                                       [.withInternetDateTime, .withFractionalSeconds]] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = options
            if let date = formatter.date(from: text) {
                return Int64(date.timeIntervalSince1970.rounded(.down))
            }
        }
        return nil
    }

    // MARK: 보조

    private var recordLine: String { "기록: \(store.file.path)" }

    /// 사람이 읽는 시각과 epoch. 주입된 시간대의 `yyyy-MM-dd HH:mm (epoch)`.
    func epochText(_ epoch: Int64) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(epoch))) + " (\(epoch))"
    }

    /// 초와 사람이 읽는 꼴. `28800초 (8h)`, `5400초 (1h30m)`.
    static func lengthText(_ seconds: Int64) -> String {
        let parts: [(Int64, String)] = [(seconds / 3600, "h"), (seconds % 3600 / 60, "m"), (seconds % 60, "s")]
        let readable = parts.filter { $0.0 != 0 }.map { "\($0.0)\($0.1)" }.joined()
        return "\(seconds)초 (\(readable.isEmpty ? "0s" : readable))"
    }

    private static func usageError(_ message: String?) -> PhaseCommandReport {
        PhaseCommandReport(exit: Code.usage, out: [], err: (message.map { ["cc-lane: \($0)"] } ?? []) + [usage])
    }

    /// 거부 줄. 시스템 오류 문면은 싣지 않고 안정 토큰·경로만 싣는다.
    private func render(_ error: PhaseStoreError) -> [String] {
        let prefix = "cc-lane: 거부: "
        switch error {
        case .lockTimedOut(let path):
            return [prefix + "lock-timeout \(path)"]
        case .lockFailed(let path, let code):
            return [prefix + "lock-failed errno=\(code) \(path)"]
        case .directoryUnavailable(let path):
            return [prefix + "directory-unavailable \(path)"]
        case .store(let path, _):
            return [prefix + "write-failed \(path)"]
        }
    }
}

/// 동사 안의 실패. 사용법 오류는 사용법을 붙여 2, 거부는 줄 그대로 1 로 끝난다.
enum PhaseCommandError: Error {
    case usage(String)
    case refused([String])
}

/// 위치 인자와 `--이름 값` 꼴의 선택 인자. 같은 선택 인자를 두 번 주거나 모르는 선택 인자를 주면 사용법 오류다.
private struct PhaseArguments {
    var positional: [String] = []
    var values: [String: String] = [:]

    static func parse(_ arguments: [String], valued: Set<String>,
                      positional range: ClosedRange<Int>) throws(PhaseCommandError) -> PhaseArguments {
        var parsed = PhaseArguments()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument.hasPrefix("--") {
                guard valued.contains(argument) else { throw .usage("모르는 선택 인자: \(argument)") }
                guard index + 1 < arguments.count else { throw .usage("\(argument) 에 값이 없다") }
                guard parsed.values[argument] == nil else { throw .usage("\(argument) 를 두 번 주었다") }
                parsed.values[argument] = arguments[index + 1]
                index += 2
            } else {
                parsed.positional.append(argument)
                index += 1
            }
        }
        guard range.contains(parsed.positional.count) else {
            throw .usage(range.lowerBound == range.upperBound
                         ? "위치 인자는 \(range.lowerBound)개다"
                         : "위치 인자는 \(range.lowerBound)–\(range.upperBound)개다")
        }
        return parsed
    }
}
