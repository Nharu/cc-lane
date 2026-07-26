import Foundation

/// 파싱 실패. 바이트 오프셋 + 1-기반 line/column(바이트 열) + 사유.
///
/// **이 타입은 입력 소스 바이트 하나를 payload에 담을 수 있다** — `Reason.unexpectedByte(UInt8)`가
/// 실패 지점의 바이트를 그대로 싣는다. 입력이 자격증명 파일이면 그 바이트는 자격증명에서 온
/// 것이므로, 이 에러를 **원문 그대로 로깅·전송하는 호출자는 1바이트를 노출**하게 된다(코덱 자신은
/// 로깅하지 않고, `roundTripCheck`는 오프셋만 노출한다).
public struct JSONParseError: Error, Equatable, Sendable {
    public let byteOffset: Int
    public let line: Int
    public let column: Int
    public let reason: Reason

    public enum Reason: Equatable, Sendable {
        case unexpectedByte(UInt8)
        case unexpectedEnd
        case invalidNumber
        case invalidStringEscape
        case invalidUnicodeEscape
        case unterminatedString
        case invalidUTF8
        case trailingGarbage
        case leadingBOM
        case depthLimitExceeded
    }
}

/// 손수 작성한 재귀하강 파서(UTF-8 바이트, RFC 8259 문법).
///
/// 스칼라 리프는 소비 전후의 커서 위치로 원본 바이트 슬라이스를 떠서 **소유 복사본**으로
/// 보관한다(입력 버퍼 슬라이스가 아니라 — 이동된 서브트리가 입력 전체를 붙들지 않도록).
/// 문자열/키는 슬라이스에 더해 조회·편의용 디코드 문자열을 함께 만든다.
///
/// RFC 8259에 엄격하며 Python `json.loads`보다 좁은 지점(등록된 의도적 이탈): 선행 BOM 거부,
/// 짝 없는 서로게이트 거부, `NaN`/`Infinity` 거부, 깊이 캡. 이 입력들은 라이브 코퍼스에 없다.
final class JSONParser {
    private let bytes: [UInt8]
    private var pos: Int = 0
    private var depth: Int = 0
    // 깊이 캡의 목적은 적대적 문서가 재귀하강의 네이티브 스택을 넘치게 하는 것을 막는 것이다.
    // 이 캡은 **release 빌드 기준으로** 안전하다 — 측정상 release는 객체 128 깊이를 문제없이
    // 파싱한다. 반면 debug 빌드는 프레임이 커서 512KB 워커 스택에서 객체 깊이 ~105 부근에
    // 오버플로가 난다(캡이 걸리기 전에 죽는다). 깊이 경계 테스트가 객체 파스를 8MB 스택
    // 스레드에서 돌리는 이유가 이것이다. 실제 설정 파일 중첩은 한 자릿수 깊이다.
    private let maxDepth = 128

    private init(_ bytes: [UInt8]) { self.bytes = bytes }

    static func parse(_ bytes: [UInt8]) throws(JSONParseError) -> JSONValue {
        let parser = JSONParser(bytes)
        return try parser.parseDocument()
    }

    // MARK: - Document

    private func parseDocument() throws(JSONParseError) -> JSONValue {
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            throw error(.leadingBOM, at: 0)
        }
        skipWhitespace()
        let value = try parseValue()
        skipWhitespace()
        if pos != bytes.count {
            throw error(.trailingGarbage, at: pos)
        }
        return value
    }

    // MARK: - Value dispatch

    private func parseValue() throws(JSONParseError) -> JSONValue {
        guard pos < bytes.count else { throw error(.unexpectedEnd, at: pos) }
        let b = bytes[pos]
        switch b {
        case 0x7B: return try parseObject()             // {
        case 0x5B: return try parseArray()              // [
        case 0x22: return .string(try parseString())    // "
        case 0x74: return try parseLiteral([0x74, 0x72, 0x75, 0x65], .bool(true))         // true
        case 0x66: return try parseLiteral([0x66, 0x61, 0x6C, 0x73, 0x65], .bool(false))  // false
        case 0x6E: return try parseLiteral([0x6E, 0x75, 0x6C, 0x6C], .null)               // null
        case 0x2D, 0x30...0x39: return .number(try parseNumber())                          // - 또는 숫자
        default: throw error(.unexpectedByte(b), at: pos)
        }
    }

    private func parseLiteral(_ word: [UInt8], _ value: JSONValue) throws(JSONParseError) -> JSONValue {
        for w in word {
            guard pos < bytes.count else { throw error(.unexpectedEnd, at: pos) }
            guard bytes[pos] == w else { throw error(.unexpectedByte(bytes[pos]), at: pos) }
            pos += 1
        }
        return value
    }

    // MARK: - Object

    private func parseObject() throws(JSONParseError) -> JSONValue {
        depth += 1
        defer { depth -= 1 }
        guard depth <= maxDepth else { throw error(.depthLimitExceeded, at: pos) }
        pos += 1  // {
        var obj = JSONObject()
        skipWhitespace()
        if pos < bytes.count, bytes[pos] == 0x7D {  // }
            pos += 1
            return .object(obj)
        }
        while true {
            skipWhitespace()
            guard pos < bytes.count else { throw error(.unexpectedEnd, at: pos) }
            guard bytes[pos] == 0x22 else { throw error(.unexpectedByte(bytes[pos]), at: pos) }
            let (raw, name) = try parseStringToken()
            let key = JSONKey(rawToken: raw, name: name)
            skipWhitespace()
            guard pos < bytes.count else { throw error(.unexpectedEnd, at: pos) }
            guard bytes[pos] == 0x3A else { throw error(.unexpectedByte(bytes[pos]), at: pos) }  // :
            pos += 1
            skipWhitespace()
            let value = try parseValue()
            obj.insertRawKey(key, value)
            skipWhitespace()
            guard pos < bytes.count else { throw error(.unexpectedEnd, at: pos) }
            let c = bytes[pos]
            if c == 0x2C {          // ,
                pos += 1
            } else if c == 0x7D {   // }
                pos += 1
                return .object(obj)
            } else {
                throw error(.unexpectedByte(c), at: pos)
            }
        }
    }

    // MARK: - Array

    private func parseArray() throws(JSONParseError) -> JSONValue {
        depth += 1
        defer { depth -= 1 }
        guard depth <= maxDepth else { throw error(.depthLimitExceeded, at: pos) }
        pos += 1  // [
        var arr: [JSONValue] = []
        skipWhitespace()
        if pos < bytes.count, bytes[pos] == 0x5D {  // ]
            pos += 1
            return .array(arr)
        }
        while true {
            skipWhitespace()
            let value = try parseValue()
            arr.append(value)
            skipWhitespace()
            guard pos < bytes.count else { throw error(.unexpectedEnd, at: pos) }
            let c = bytes[pos]
            if c == 0x2C {          // ,
                pos += 1
            } else if c == 0x5D {   // ]
                pos += 1
                return .array(arr)
            } else {
                throw error(.unexpectedByte(c), at: pos)
            }
        }
    }

    // MARK: - String

    private func parseString() throws(JSONParseError) -> JSONString {
        let (raw, decoded) = try parseStringToken()
        return JSONString(rawToken: raw, decoded: decoded)
    }

    /// 여는 따옴표(호출자 보장)부터 닫는 따옴표까지 소비한다. 반환: 따옴표 포함 원본 토큰
    /// 바이트 + 디코드 문자열.
    private func parseStringToken() throws(JSONParseError) -> (raw: [UInt8], decoded: String) {
        let start = pos
        pos += 1  // 여는 따옴표
        var decoded: [UInt8] = []
        while true {
            guard pos < bytes.count else { throw error(.unterminatedString, at: start) }
            let b = bytes[pos]
            if b == 0x22 {          // 닫는 따옴표
                pos += 1
                let raw = Array(bytes[start..<pos])
                guard let str = String(bytes: decoded, encoding: .utf8) else {
                    throw error(.invalidUTF8, at: start)
                }
                return (raw, str)
            } else if b == 0x5C {   // 역슬래시 이스케이프
                pos += 1
                try decodeEscape(into: &decoded)
            } else if b < 0x20 {    // 이스케이프되지 않은 제어문자 — RFC 금지
                throw error(.unexpectedByte(b), at: pos)
            } else {                // 그 외 바이트는 raw UTF-8 통과
                decoded.append(b)
                pos += 1
            }
        }
    }

    private func decodeEscape(into decoded: inout [UInt8]) throws(JSONParseError) {
        guard pos < bytes.count else { throw error(.unexpectedEnd, at: pos) }
        let e = bytes[pos]
        switch e {
        case 0x22: decoded.append(0x22); pos += 1   // \"
        case 0x5C: decoded.append(0x5C); pos += 1   // \\
        case 0x2F: decoded.append(0x2F); pos += 1   // \/
        case 0x62: decoded.append(0x08); pos += 1   // \b
        case 0x66: decoded.append(0x0C); pos += 1   // \f
        case 0x6E: decoded.append(0x0A); pos += 1   // \n
        case 0x72: decoded.append(0x0D); pos += 1   // \r
        case 0x74: decoded.append(0x09); pos += 1   // \t
        case 0x75: try decodeUnicodeEscape(into: &decoded)  // \uXXXX
        default: throw error(.invalidStringEscape, at: pos - 1)  // 역슬래시 위치
        }
    }

    /// `\u` 뒤 4 hex를 읽어 스칼라를 디코드한다. 서로게이트 페어(하이+로우)는 결합하고,
    /// 짝 없는 단독 서로게이트는 거부한다(Swift String은 유효 스칼라만 담을 수 있다).
    private func decodeUnicodeEscape(into decoded: inout [UInt8]) throws(JSONParseError) {
        let escapeStart = pos - 1  // 역슬래시
        pos += 1  // u
        let hi = try readHex4(escapeStart: escapeStart)
        if hi >= 0xD800, hi <= 0xDBFF {
            // 하이 서로게이트 — 뒤따르는 \uXXXX 로우 서로게이트 필수
            guard pos + 1 < bytes.count, bytes[pos] == 0x5C, bytes[pos + 1] == 0x75 else {
                throw error(.invalidUnicodeEscape, at: escapeStart)
            }
            pos += 2  // \u
            let lo = try readHex4(escapeStart: escapeStart)
            guard lo >= 0xDC00, lo <= 0xDFFF else {
                throw error(.invalidUnicodeEscape, at: escapeStart)
            }
            let scalar = 0x10000 + ((UInt32(hi) - 0xD800) << 10) + (UInt32(lo) - 0xDC00)
            appendScalar(scalar, into: &decoded)
        } else if hi >= 0xDC00, hi <= 0xDFFF {
            throw error(.invalidUnicodeEscape, at: escapeStart)  // 짝 없는 로우 서로게이트
        } else {
            appendScalar(UInt32(hi), into: &decoded)
        }
    }

    private func readHex4(escapeStart: Int) throws(JSONParseError) -> UInt16 {
        guard pos + 4 <= bytes.count else { throw error(.invalidUnicodeEscape, at: escapeStart) }
        var v: UInt16 = 0
        for _ in 0..<4 {
            let b = bytes[pos]
            let d: UInt16
            switch b {
            case 0x30...0x39: d = UInt16(b - 0x30)
            case 0x41...0x46: d = UInt16(b - 0x41 + 10)
            case 0x61...0x66: d = UInt16(b - 0x61 + 10)
            default: throw error(.invalidUnicodeEscape, at: escapeStart)
            }
            v = (v << 4) | d
            pos += 1
        }
        return v
    }

    private func appendScalar(_ scalar: UInt32, into decoded: inout [UInt8]) {
        guard let us = Unicode.Scalar(scalar) else { return }  // 위 가드로 항상 유효
        UTF8.encode(us, into: { decoded.append($0) })
    }

    // MARK: - Number (RFC 엄격)

    private func parseNumber() throws(JSONParseError) -> JSONNumber {
        let start = pos
        if pos < bytes.count, bytes[pos] == 0x2D { pos += 1 }  // 선택적 -
        // 정수부: 0 단독 또는 [1-9][0-9]*
        guard pos < bytes.count else { throw error(.invalidNumber, at: start) }
        if bytes[pos] == 0x30 {
            pos += 1  // 선행 0 — 뒤에 더 이상 숫자 불가
        } else if bytes[pos] >= 0x31, bytes[pos] <= 0x39 {
            pos += 1
            consumeDigits()
        } else {
            throw error(.invalidNumber, at: pos)
        }
        // 소수부
        if pos < bytes.count, bytes[pos] == 0x2E {  // .
            pos += 1
            guard pos < bytes.count, isDigit(bytes[pos]) else { throw error(.invalidNumber, at: pos) }
            consumeDigits()
        }
        // 지수부
        if pos < bytes.count, bytes[pos] == 0x65 || bytes[pos] == 0x45 {  // e/E
            pos += 1
            if pos < bytes.count, bytes[pos] == 0x2B || bytes[pos] == 0x2D { pos += 1 }  // +/-
            guard pos < bytes.count, isDigit(bytes[pos]) else { throw error(.invalidNumber, at: pos) }
            consumeDigits()
        }
        return JSONNumber(rawToken: Array(bytes[start..<pos]))
    }

    private func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }

    private func consumeDigits() {
        while pos < bytes.count, isDigit(bytes[pos]) { pos += 1 }
    }

    // MARK: - Whitespace / errors

    private func skipWhitespace() {
        while pos < bytes.count {
            switch bytes[pos] {
            case 0x20, 0x09, 0x0A, 0x0D: pos += 1
            default: return
            }
        }
    }

    private func error(_ reason: JSONParseError.Reason, at offset: Int) -> JSONParseError {
        var line = 1
        var column = 1
        var i = 0
        let bound = min(offset, bytes.count)
        while i < bound {
            if bytes[i] == 0x0A {
                line += 1
                column = 1
            } else {
                column += 1
            }
            i += 1
        }
        return JSONParseError(byteOffset: offset, line: line, column: column, reason: reason)
    }
}
