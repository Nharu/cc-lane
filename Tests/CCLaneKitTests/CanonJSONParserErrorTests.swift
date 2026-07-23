import Testing
import Foundation
@testable import CCLaneKit

/// 파서 에러 taxonomy. RFC 8259 엄격 + 등록된 의도적 이탈(BOM·짝 없는 서로게이트·NaN/Infinity·
/// 깊이 캡 거부 — Python보다 좁음).
struct CanonJSONParserErrorTests {
    private func reason(_ input: String) -> JSONParseError.Reason? {
        reason(Array(input.utf8))
    }

    private func reason(_ bytes: [UInt8]) -> JSONParseError.Reason? {
        do {
            _ = try CanonJSON.parse(bytes)
            return nil
        } catch {
            return error.reason
        }
    }

    @Test func rejectsLeadingBOM() {
        let bytes: [UInt8] = [0xEF, 0xBB, 0xBF] + Array("{}".utf8)
        #expect(reason(bytes) == .leadingBOM)
    }

    @Test func rejectsLoneSurrogate() {
        #expect(reason(#""\ud800""#) == .invalidUnicodeEscape)
        #expect(reason(#""\udc00""#) == .invalidUnicodeEscape)
    }

    @Test func acceptsValidSurrogatePair() throws {
        let tree = try CanonJSON.parse(Array(#""🚀""#.utf8))
        guard case .string(let s) = tree else { Issue.record("문자열 아님"); return }
        #expect(s.value == "🚀")
    }

    @Test func rejectsTrailingGarbage() {
        #expect(reason("{} x") == .trailingGarbage)
        #expect(reason("01") == .trailingGarbage)  // 선행 0 → "0" 파스 후 남은 "1"
    }

    @Test func rejectsNaNAndInfinity() {
        #expect(reason("NaN") == .unexpectedByte(0x4E))       // 'N'
        #expect(reason("Infinity") == .unexpectedByte(0x49))  // 'I'
        #expect(reason("-Infinity") == .invalidNumber)
    }

    @Test func rejectsInvalidNumber() {
        #expect(reason("1.") == .invalidNumber)       // 소수점 뒤 숫자 필수
        #expect(reason("1e") == .invalidNumber)       // 지수 뒤 숫자 필수
        #expect(reason("+1") == .unexpectedByte(0x2B)) // 선행 + 금지
    }

    @Test func rejectsDepthLimit() {
        let deep = String(repeating: "[", count: 600) + String(repeating: "]", count: 600)
        #expect(reason(deep) == .depthLimitExceeded)
    }

    @Test func rejectsUnterminatedString() {
        #expect(reason("\"abc") == .unterminatedString)
    }

    @Test func rejectsInvalidEscape() {
        #expect(reason(#""a\xb""#) == .invalidStringEscape)
    }

    @Test func rejectsUnexpectedEnd() {
        #expect(reason("") == .unexpectedEnd)
        #expect(reason("   ") == .unexpectedEnd)
    }

    @Test func rejectsRawControlCharInString() {
        // 이스케이프되지 않은 제어문자(탭 0x09)는 RFC 금지.
        #expect(reason([0x22, 0x61, 0x09, 0x62, 0x22]) == .unexpectedByte(0x09))
    }

    @Test func errorCarriesLineColumn() {
        do {
            _ = try CanonJSON.parse(Array("{\n  bad\n}".utf8))
            Issue.record("throw 기대")
        } catch {
            #expect(error.line == 2)          // 두 번째 줄의 'b'
            #expect(error.column == 3)
            #expect(error.byteOffset == 4)
        }
    }
}
