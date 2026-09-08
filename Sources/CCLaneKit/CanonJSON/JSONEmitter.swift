import Foundation

/// 방출 모드. `pretty`는 오라클의 169줄 `.claude.json` writer(`indent=2`), `compact`는 145줄
/// 키체인 블롭 writer(`separators=(",",":")`)를 미러한다.
enum EmitMode: Sendable {
    case pretty
    case compact
}

extension EmitMode {
    var isPretty: Bool {
        if case .pretty = self { return true }
        return false
    }
}

/// 두 모드 에미터. 완전 함수(throws 없음) — 완성된 `JSONValue`는 항상 인코드된다.
///
/// raw 리프(파싱된 문자열·숫자·키)는 원본 바이트를 그대로 복사한다: 재따옴표·재이스케이프·
/// 재포맷 없음. 우리 이스케이퍼/포매터가 실제로 도는 유일한 값은 우리가 mint한 값뿐이다.
/// 들여쓰기는 `depth` 파라미터로 재귀 전달되고 저장되지 않으므로, 이동된 서브트리는 새 위치의
/// 깊이에 맞춰 자동으로 재들여쓰기된다.
///
/// ## 깊이 캡이 여기에는 **없다** — 그리고 그 비대칭의 예산
///
/// 파서는 깊이 48에서 거부하지만 이 에미터는 캡을 두지 않는다. `emit`·`emitObject`·`emitArray`가
/// `depth`를 받지만 그것은 들여쓰기 계산용이고 어디서도 상한과 대조되지 않는다. 즉 `encode`는
/// **임의 깊이의 트리를 그대로 수용**하며, 파서를 통과하지 않고 손으로 조립된 트리에 대해서는
/// 파서의 캡이 아무런 보호가 되지 않는다.
///
/// 비대칭이 오늘 안전한 이유는 캡의 목적이 **적대적 문서**가 재귀하강의 네이티브 스택을 넘치게
/// 하는 것을 막는 데 있고, 그 위협면은 파스 쪽에만 있기 때문이다. 방출되는 트리는 우리가 이미
/// 손에 쥔 값이다.
///
/// **호출자 몫 스택 예산**(파서 캡 48 기준 실측): 깊이 48 파스가 스택 약 228KB를 쓰고 기본 워커
/// 스택에서 약 284KB · 약 1,031 프레임이 남는다. 이 여유는 파서가 자기 캡 안에서 도는 동안
/// 호출자 프레임이 쓸 수 있는 몫이며, 방출 경로는 그 예산 밖이다 — 이 함수들에 캡이 없으므로
/// 깊은 트리를 mint해 넣는 코드는 자기 깊이를 스스로 책임진다.
enum JSONEmitter {
    static func encode(_ value: JSONValue, _ mode: EmitMode) -> [UInt8] {
        var out: [UInt8] = []
        emit(value, mode: mode, depth: 0, into: &out)
        return out
    }

    private static func emit(_ value: JSONValue, mode: EmitMode, depth: Int, into out: inout [UInt8]) {
        switch value {
        case .object(let obj): emitObject(obj, mode: mode, depth: depth, into: &out)
        case .array(let arr): emitArray(arr, mode: mode, depth: depth, into: &out)
        case .string(let s): emitString(s, into: &out)
        case .number(let n): emitNumber(n, into: &out)
        case .bool(let b): out.append(contentsOf: b ? asciiTrue : asciiFalse)
        case .null: out.append(contentsOf: asciiNull)
        }
    }

    // MARK: - Containers

    private static func emitObject(_ obj: JSONObject, mode: EmitMode, depth: Int, into out: inout [UInt8]) {
        out.append(0x7B)  // {
        if obj.entries.isEmpty {
            out.append(0x7D)  // } — 빈 객체는 내부 개행 없음
            return
        }
        let childDepth = depth + 1
        var first = true
        for entry in obj.entries {
            if first { first = false } else { out.append(0x2C) }  // ,
            if mode.isPretty {
                out.append(0x0A)  // \n
                appendIndent(childDepth, into: &out)
            }
            emitKey(entry.key, into: &out)
            out.append(0x3A)  // :
            if mode.isPretty { out.append(0x20) }  // ": " 키 구분자
            emit(entry.value, mode: mode, depth: childDepth, into: &out)
        }
        if mode.isPretty {
            out.append(0x0A)
            appendIndent(depth, into: &out)
        }
        out.append(0x7D)  // }
    }

    private static func emitArray(_ arr: [JSONValue], mode: EmitMode, depth: Int, into out: inout [UInt8]) {
        out.append(0x5B)  // [
        if arr.isEmpty {
            out.append(0x5D)  // ] — 빈 배열은 내부 개행 없음
            return
        }
        let childDepth = depth + 1
        var first = true
        for value in arr {
            if first { first = false } else { out.append(0x2C) }  // ,
            if mode.isPretty {
                out.append(0x0A)
                appendIndent(childDepth, into: &out)
            }
            emit(value, mode: mode, depth: childDepth, into: &out)
        }
        if mode.isPretty {
            out.append(0x0A)
            appendIndent(depth, into: &out)
        }
        out.append(0x5D)  // ]
    }

    private static func appendIndent(_ depth: Int, into out: inout [UInt8]) {
        for _ in 0..<(depth * 2) { out.append(0x20) }
    }

    // MARK: - Leaves

    private static func emitKey(_ key: JSONKey, into out: inout [UInt8]) {
        if let raw = key.rawTokenBytes {
            out.append(contentsOf: raw)
        } else {
            emitEscapedString(key.name, into: &out)
        }
    }

    private static func emitString(_ string: JSONString, into out: inout [UInt8]) {
        if let raw = string.rawTokenBytes {
            out.append(contentsOf: raw)
        } else {
            emitEscapedString(string.value, into: &out)
        }
    }

    private static func emitNumber(_ number: JSONNumber, into out: inout [UInt8]) {
        if let raw = number.rawTokenBytes {
            out.append(contentsOf: raw)
        } else if let minted = number.mintedInt64 {
            out.append(contentsOf: Array(String(minted).utf8))
        }
    }

    // MARK: - Escaper (mint된 문자열·키에만)

    /// `"`·`\`·C0만 이스케이프한다. 스페이스·`/`·DEL·U+2028·U+2029·모든 비ASCII는 raw로
    /// 통과한다(`ensure_ascii=False`). C0 단축형이 없는 것은 소문자 `\u00xx`.
    private static func emitEscapedString(_ string: String, into out: inout [UInt8]) {
        out.append(0x22)  // 여는 따옴표
        for b in string.utf8 {
            switch b {
            case 0x22: out.append(contentsOf: [0x5C, 0x22])  // \"
            case 0x5C: out.append(contentsOf: [0x5C, 0x5C])  // \\
            case 0x08: out.append(contentsOf: [0x5C, 0x62])  // \b
            case 0x09: out.append(contentsOf: [0x5C, 0x74])  // \t
            case 0x0A: out.append(contentsOf: [0x5C, 0x6E])  // \n
            case 0x0C: out.append(contentsOf: [0x5C, 0x66])  // \f
            case 0x0D: out.append(contentsOf: [0x5C, 0x72])  // \r
            case 0x00...0x1F:  // 그 외 C0 → \u00xx (소문자 hex)
                out.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hexDigit(b >> 4), hexDigit(b & 0x0F)])
            default:  // 스페이스·/·DEL·비ASCII 전부 raw 통과
                out.append(b)
            }
        }
        out.append(0x22)  // 닫는 따옴표
    }

    private static func hexDigit(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? (0x30 + nibble) : (0x61 + nibble - 10)  // 0-9 / a-f
    }

    private static let asciiTrue: [UInt8] = [0x74, 0x72, 0x75, 0x65]
    private static let asciiFalse: [UInt8] = [0x66, 0x61, 0x6C, 0x73, 0x65]
    private static let asciiNull: [UInt8] = [0x6E, 0x75, 0x6C, 0x6C]
}
