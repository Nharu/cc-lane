/// 사용법 오류. 종료 코드 2 로 끝난다.
struct UsageError: Error {
    let message: String
}

/// 하위 명령 하나의 인자를 나눈 결과.
struct ParsedArguments {
    var positionals: [String] = []
    var values: [String: String] = [:]
    var flags: Set<String> = []

    /// 위치 인자가 정확히 하나여야 하는 명령의 그 인자.
    func single(_ name: String) throws(UsageError) -> String {
        guard positionals.count == 1 else {
            throw UsageError(message: positionals.isEmpty ? "\(name) 가 필요하다" : "위치 인자가 너무 많다: \(positionals.dropFirst().joined(separator: " "))")
        }
        return positionals[0]
    }

    func none() throws(UsageError) {
        guard positionals.isEmpty else {
            throw UsageError(message: "위치 인자를 받지 않는다: \(positionals.joined(separator: " "))")
        }
    }
}

/// 손으로 쓴 인자 분해. 의존을 더하지 않는다.
///
/// `--이름 값` 과 `--이름=값` 을 받고, 같은 옵션을 두 번 주면 거부한다 — 뒤의 값이 앞의 값을
/// 조용히 이기면 사람이 뜻한 상태와 기록된 상태가 갈린다. `--` 뒤는 전부 위치 인자다(`-` 로 시작하는
/// id 를 위해).
enum CommandLineParsing {
    static func parse(_ arguments: [String], valued: Set<String>, flags: Set<String>) throws(UsageError) -> ParsedArguments {
        var out = ParsedArguments()
        var index = 0
        var optionsEnded = false
        func claim(_ name: String) throws(UsageError) {
            if out.values[name] != nil || out.flags.contains(name) {
                throw UsageError(message: "\(name) 를 두 번 주었다")
            }
        }
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if optionsEnded || !argument.hasPrefix("--") {
                out.positionals.append(argument)
                continue
            }
            if argument == "--" {
                optionsEnded = true
                continue
            }
            var name = argument
            var inline: String?
            if let equals = argument.firstIndex(of: "=") {
                name = String(argument[..<equals])
                inline = String(argument[argument.index(after: equals)...])
            }
            if valued.contains(name) {
                try claim(name)
                if let inline {
                    out.values[name] = inline
                } else {
                    guard index < arguments.count else { throw UsageError(message: "\(name) 에 값이 필요하다") }
                    out.values[name] = arguments[index]
                    index += 1
                }
            } else if flags.contains(name) {
                guard inline == nil else { throw UsageError(message: "\(name) 는 값을 받지 않는다") }
                try claim(name)
                out.flags.insert(name)
            } else {
                throw UsageError(message: "모르는 옵션: \(name)")
            }
        }
        return out
    }
}
