/// 환경에서 뽑은 한 키의 값.
enum ExtractedValue: Sendable, Equatable {
    case absent
    /// 환경 블록에 적힌 그대로의 값. 다듬지 않고 NFC 정규화도 하지 않는다.
    case value(String)
    /// 같은 키가 서로 다른 값으로 두 번 이상 나왔다.
    case conflicting
    /// 값이 UTF-8 이 아니다.
    case undecodable
}

/// 파싱한 인자 영역. 다른 프로세스의 argv 와 환경 값을 지니므로 `ArgumentArea` 와 같이 어떤
/// 렌더링에도 내용을 보이지 않는다.
struct ParsedArgumentArea: Sendable, Equatable, CustomReflectable, CustomStringConvertible, CustomDebugStringConvertible {
    /// 커널이 exec 에 넘겨진 문자열 그대로 기록한 실행 경로. 상대 경로나 빈 값일 수 있다.
    let execPath: String
    let argv: [String]
    let configDir: ExtractedValue
    let home: ExtractedValue
    /// 이 파싱의 원천 영역 크기. 문자열 표현이 보이는 유일한 값이다.
    let sourceByteCount: Int

    var customMirror: Mirror { Mirror(self, children: [:]) }
    var description: String { "ParsedArgumentArea(\(sourceByteCount) bytes)" }
    var debugDescription: String { description }
}

enum ArgumentAreaParse: Sendable, Equatable {
    case parsed(ParsedArgumentArea)
    /// argv 뒤에 아무것도 없다 — 환경을 볼 수 없다.
    case hidden
    case malformed
}

/// `KERN_PROCARGS2` 영역의 순수 파서.
///
/// 배치는 `int32 argc | exec_path NUL | NUL 패딩 | argv[argc] | NUL 연속 | 환경 | apple[]` 이다.
///
/// 1. argv 는 `exec_path` 와 종결 NUL 을 8 바이트 배수로 올린 오프셋에서 시작한다. `exec_path`
///    뒤 NUL 을 통째로 건너뛰면 빈 `argv[0]` 이 패딩으로 삼켜져 첫 환경 문자열이 마지막 argv 로
///    소비되므로, 패딩은 폭으로만 건너뛰고 빈 `argv[0]` 도 한 개로 센다.
/// 2. argv 뒤의 NUL 연속은 길이가 정해져 있지 않아(제목 재작성 뒤에는 100 바이트를 넘는다)
///    통째로 건너뛴다.
/// 3. 그 뒤가 버퍼 끝이면 환경이 가려진 것이다.
/// 4. 나머지는 **버퍼 끝까지** 읽는다. 「다음 빈 문자열에서 멈춤」은 `apple[]` 이 정확히 버퍼 끝에서
///    끝나는 빈 환경을 잘못 형식으로 낼 수 있다. 커널의 `apple[]` 키는 두 접두 어느 것으로도
///    시작하지 않으므로 끝까지 읽어도 안전하다.
/// 5. 정확한 접두 `CLAUDE_CONFIG_DIR=` 과 `HOME=` 만 뽑고 나머지 문자열은 보관하지 않는다.
enum ArgumentAreaParser {
    private static let configDirPrefix = Array("CLAUDE_CONFIG_DIR=".utf8)
    private static let homePrefix = Array("HOME=".utf8)

    static func parse(_ area: ArgumentArea) -> ArgumentAreaParse {
        let bytes = area.bytes
        guard bytes.count >= 4 else { return .malformed }
        var rawArgc: UInt32 = 0
        for (shift, byte) in zip([0, 8, 16, 24] as [UInt32], bytes[0..<4]) {
            rawArgc |= UInt32(byte) << shift
        }
        let argc = Int32(bitPattern: rawArgc)
        guard argc >= 0 else { return .malformed }

        guard let execEnd = bytes[4...].firstIndex(of: 0) else { return .malformed }
        let execPath = String(decoding: bytes[4..<execEnd], as: UTF8.self)
        let argvStart = 4 + roundUpToEight(execEnd - 4 + 1)
        guard argvStart <= bytes.count,
              bytes[(execEnd + 1)..<argvStart].allSatisfy({ $0 == 0 })
        else { return .malformed }

        var cursor = argvStart
        var argv: [String] = []
        for _ in 0..<Int(argc) {
            guard cursor < bytes.count, let end = bytes[cursor...].firstIndex(of: 0) else { return .malformed }
            argv.append(String(decoding: bytes[cursor..<end], as: UTF8.self))
            cursor = end + 1
        }

        while cursor < bytes.count, bytes[cursor] == 0 { cursor += 1 }
        if cursor == bytes.count { return .hidden }

        var configDirValues: [ArraySlice<UInt8>] = []
        var homeValues: [ArraySlice<UInt8>] = []
        while cursor < bytes.count {
            guard let end = bytes[cursor...].firstIndex(of: 0) else { return .malformed }
            let string = bytes[cursor..<end]
            if string.starts(with: configDirPrefix) {
                configDirValues.append(string.dropFirst(configDirPrefix.count))
            } else if string.starts(with: homePrefix) {
                homeValues.append(string.dropFirst(homePrefix.count))
            }
            cursor = end + 1
        }

        return .parsed(ParsedArgumentArea(
            execPath: execPath,
            argv: argv,
            configDir: extracted(configDirValues),
            home: extracted(homeValues),
            sourceByteCount: bytes.count))
    }

    /// 같은 바이트의 중복은 하나로, 다른 바이트의 중복은 충돌로 읽는다.
    private static func extracted(_ values: [ArraySlice<UInt8>]) -> ExtractedValue {
        guard let first = values.first else { return .absent }
        guard values.allSatisfy({ $0.elementsEqual(first) }) else { return .conflicting }
        let decoded = String(decoding: first, as: UTF8.self)
        // 복호가 대체 문자를 넣었으면 되돌린 바이트가 원래와 다르다.
        guard decoded.utf8.elementsEqual(first) else { return .undecodable }
        return .value(decoded)
    }

    private static func roundUpToEight(_ length: Int) -> Int {
        (length + 7) & ~7
    }
}
