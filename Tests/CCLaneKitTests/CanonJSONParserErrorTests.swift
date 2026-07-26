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

    /// 문자열 토큰 안의 바이트가 유효한 UTF-8을 이루지 못하면 디코드 단계에서 거부된다
    /// (0x80은 선행 바이트 없는 continuation 바이트).
    @Test func rejectsInvalidUTF8() {
        #expect(reason([0x22, 0x80, 0x22]) == .invalidUTF8)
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

    // MARK: - 깊이 캡 경계 (cap = 128)

    private static func nestedArray(_ n: Int) -> String {
        String(repeating: "[", count: n) + String(repeating: "]", count: n)
    }

    private static func nestedObject(_ n: Int) -> String {
        String(repeating: #"{"a":"#, count: n - 1) + "{}" + String(repeating: "}", count: n - 1)
    }

    /// 파스를 시도해 실패 사유만 돌려준다(성공이면 nil). 클로저 안에서는 typed throws 추론이
    /// `any Error`로 넓어져 `.reason`에 닿지 못하므로, 파스·분류를 함수 본문에서 끝낸다.
    private static func depthProbe(_ json: String) -> JSONParseError.Reason? {
        do {
            _ = try CanonJSON.parse(Array(json.utf8))
            return nil
        } catch {
            return error.reason
        }
    }

    /// 배열은 프레임이 작아 기본 워커 스택에서 안전하다.
    @Test func arrayDepthBoundary() {
        #expect(reason(Self.nestedArray(128)) == nil, "깊이 128 배열은 파싱돼야 함")
        #expect(reason(Self.nestedArray(129)) == .depthLimitExceeded)
    }

    /// 객체는 프레임이 커서 **debug 빌드의 512KB 워커 스택에서는 깊이 ~105 부근에 스택
    /// 오버플로**가 난다(캡이 걸리기 전에 죽는다). 그래서 파스 자체를 8MB 스택 스레드에서 돌린다.
    ///
    /// **단언은 스레드 안에서 하지 않는다.** 스레드 본문의 `#expect` 실패는 해당 테스트에 귀속되지
    /// 않고 `Test «unknown»`으로 기록돼(테스트·스위트는 passed로 보고됨) 어느 테스트가 깨졌는지
    /// 알 수 없다. 그래서 스레드는 **결과만 수집**하고 단언은 본체에서 한다. 관측값이 아예
    /// 수집되지 않은 경우(스레드 미실행·크래시)도 실패로 단언한다.
    @Test func objectDepthBoundaryOnLargeStack() {
        /// 스레드가 채우는 관측 상자. 세마포어가 happens-before를 주므로 데이터 경합은 없다.
        final class Observations: @unchecked Sendable {
            var completed = false
            var parsed128 = false
            var reason129: JSONParseError.Reason?
        }
        let box = Observations()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            box.parsed128 = Self.depthProbe(Self.nestedObject(128)) == nil
            box.reason129 = Self.depthProbe(Self.nestedObject(129))
            box.completed = true
            done.signal()
        }
        thread.stackSize = 8 << 20   // 8MB — debug 빌드의 512KB 워커 스택으로는 부족
        thread.start()
        done.wait()

        #expect(box.completed, "관측 스레드가 완주하지 못함 — 관측값 없음")
        #expect(box.parsed128, "깊이 128 객체는 파싱돼야 함")
        #expect(box.reason129 == .depthLimitExceeded,
                "깊이 129 객체는 캡에 걸려야 함 (관측값: \(String(describing: box.reason129)))")
    }
}
