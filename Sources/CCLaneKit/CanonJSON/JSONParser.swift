import Foundation

/// JSON에서 **무의미한 whitespace**인 바이트인지. 파서의 토큰 사이 건너뛰기와 잔차 스캐너가
/// **같은 술어를 호출한다** — 두 집합이 바이트 단위로 일치한다는 것이 "트리 동일 + 잔차
/// whitespace-only ⟹ cosmetic"이라는 안전 판정의 정확성 논거이기 때문이다.
///
/// 값이 같은지 런타임에 확인하는 테이블 테스트 대신 술어를 하나로 둔 이유: 후자는 누군가 한쪽
/// 집합을 바꾸면 테스트가 잡아주기를 기대하지만, 전자는 **바꿀 지점이 하나뿐이라 애초에
/// 갈라지지 않는다**. 이 결정이 잔차 스캐너의 `inString` 상태 머신을 없애도 된다는 논거는
/// **아니다** — 그쪽은 문자열 안팎을 구분해야 하고 이 술어는 바이트 하나만 본다.
@inline(__always)
func isInsignificantWhitespace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
}

/// 파싱 실패. 바이트 오프셋 + 1-기반 line/column(바이트 열) + 사유.
///
/// **이 타입은 입력 소스 바이트 하나를 payload에 담을 수 있다** — `Reason.unexpectedByte(UInt8)`가
/// 실패 지점의 바이트를 그대로 싣는다. 입력이 자격증명 파일이면 그 바이트는 자격증명에서 온
/// 것이므로, 이 에러를 **원문 그대로 로깅·전송하는 호출자는 1바이트를 노출**하게 된다(코덱 자신은
/// 로깅하지 않고, `roundTripCheck`는 오프셋만 노출한다).
struct JSONParseError: Error, Equatable, Sendable {
    let byteOffset: Int
    let line: Int
    let column: Int
    let reason: Reason

    enum Reason: Equatable, Sendable {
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
    // 따라서 캡은 **가장 프레임이 큰 구성의 스택 천장 아래**에 있어야 한다 — 위에 있으면 캡이
    // 의도한 `.depthLimitExceeded`(진단 가능·복구 가능)가 아니라 진단 없는 프로세스 사망이
    // 먼저 일어난다.
    //
    // 실측 천장(debug, swift-testing 기본 워커 스택)은 컨테이너마다 다르므로 하나로 적을 수
    // 없다 — 객체는 깊이 104까지 파싱되고 105에서 죽고, 배열은 프레임이 싸서 천장이 157±3이다.
    // 캡 48은 그중 최악인 객체 천장 아래이며, 실사용·코퍼스 문서의 최대 중첩 깊이가 5라 여유는
    // 9.6배다.
    //
    // **구성별 조건부 캡(`#if DEBUG`)을 쓰지 않는다.** 깊이 실패를 만난 사람이 가장 먼저 손대는
    // 곳이 여기이고 왜 틀렸는지가 자명하지 않아 적어 둔다 — 수용 경계가 빌드마다 달라지면
    // 같은 문서에 대한 `parsed`가 구성에 따라 갈려 코퍼스·골든 스위트가 구성 민감해진다.
    private let maxDepth = 48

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
        while pos < bytes.count, isInsignificantWhitespace(bytes[pos]) {
            pos += 1
        }
    }

    // `byteOffset`은 `0...bytes.count`의 **위치**이며(끝점 포함 — 잘린 입력에서 실제로 닿는다)
    // 그 계약은 `RoundTripReport.firstDivergenceOffset`에 동결돼 있다. 그런데 그것을 이 파일에서
    // 강제하는 단일 지점은 **없다** — 아래 `min`은 line/column 계산에만 쓰이고 `byteOffset`은
    // 손대지 않는다. 이 팩토리를 경유하는 throw 지점 **30개**가 각자 계약을 유지하며, 바이패스는
    // 0곳이다.
    //
    // **강제하는 주체는 코드가 아니라 테스트다.** `CanonJSONParserErrorTests`의 위치 계약 테스트가
    // 절단 입력으로 끝점 도달을 고정하고 코퍼스 전체로 범위를 스윕하며, 시드 고정 퍼저가 던져진
    // 에러 전량에 대해 `0...count`를 단언한다. 런타임 장치(`assert`·클램프)를 넣지 않는 것은
    // 측정된 결정이다 — 클램프는 위반을 무음으로 수리하고, `assert`는 debug 실행을 비결정적으로
    // 만들면서 요약 줄을 지워 위반 보고를 3/3에서 0/3으로 깎았다.
    //
    // **새 throw 지점을 추가하는 사람이 이 사실을 알아야 하므로** 문서가 아니라 여기 코드 옆에 적는다.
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
