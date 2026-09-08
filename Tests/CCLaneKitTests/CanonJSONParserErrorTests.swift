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

    // MARK: - 오프셋 위치 계약

    /// `firstDivergenceOffset`은 `0..<count`의 **인덱스**가 아니라 `0...count`의 **위치**다.
    ///
    /// **절단 입력으로 끝점 도달을 먼저 고정한 뒤** 범위 단언을 코퍼스로 확장한다. 순서가
    /// 중요하다 — 코퍼스 샘플은 전부 유효 JSON이라 `0..<count`든 `0...count`든 모두 통과하므로,
    /// 스윕만으로는 두 경계를 구별하지 못해 **공허하다**.
    ///
    /// 끝점에 닿는 파스 에러 이유는 두 가지이며 둘 다 픽스처에 있다: `.unexpectedEnd`(절단)와
    /// `.invalidNumber`(`"1e"`). 아무 잘못된 숫자나 되는 것이 아니다 — `"-"`는 오프셋 0이라 닿지
    /// 않는다.
    @Test func firstDivergenceOffsetIsAPositionNotAnIndex() {
        var endpointHits = 0
        for truncated in ["{\"a\":1,", "{\"a\":1", "[", "{", "", "   ", "1e"] {
            let bytes = Array(truncated.utf8)
            let report = CanonJSON.roundTripCheck(Data(bytes), .compact)
            #expect(report.outcome == .inputParseFailure, "절단 입력이 파스됨: \(truncated)")
            guard let offset = report.firstDivergenceOffset?.byteOffset else {
                Issue.record("절단 입력에 오프셋이 없음: \(truncated)")
                continue
            }
            #expect(offset >= 0 && offset <= bytes.count,
                    "위치 계약 위반: \(truncated) → \(offset) (count=\(bytes.count))")
            if offset == bytes.count { endpointHits += 1 }
        }
        // 공허 방지 — 끝점에 실제로 닿는 픽스처가 있어야 이 테스트가 두 경계를 구별한다.
        #expect(endpointHits > 0, "끝점에 도달한 픽스처가 없어 0..<count와 0...count를 구별하지 못한다")

        // `.invalidNumber` 절반을 **명시적으로** 고정한다. 절단 6종은 전부 `.unexpectedEnd`라,
        // 이 한 줄이 없으면 필드 문서가 함께 명시하는 두 번째 끝점 도달 이유에 테스트가 없다.
        let oneE = CanonJSON.roundTripCheck(Data("1e".utf8), .compact)
        #expect(oneE.outcome == .inputParseFailure)
        #expect(oneE.firstDivergenceOffset?.byteOffset == 2,
                "1e가 끝점(count=2)에 도달하지 않음: \(String(describing: oneE.firstDivergenceOffset))")

        // 확장 — 코퍼스 전체에서도 위치 계약이 유지된다. 픽스처 트리가 사라지면 이 스윕은 0회
        // 순회하고 위 주장이 조용히 공허해지므로 개수를 먼저 단언한다.
        let corpus = CanonJSONFixtures.files(in: "corpus/pretty", ext: "json")
        #expect(corpus.count >= CanonJSONFixtureCounts.prettyCorpus,
                "pretty 코퍼스가 \(corpus.count)개 — 하한 \(CanonJSONFixtureCounts.prettyCorpus)개 미만이라 이 확장이 공허하다")
        for file in corpus {
            guard let data = try? Data(contentsOf: file) else { continue }
            let report = CanonJSON.roundTripCheck(data, .pretty)
            if let offset = report.firstDivergenceOffset?.byteOffset {
                #expect(offset >= 0 && offset <= data.count,
                        "위치 계약 위반: \(file.lastPathComponent) → \(offset)")
            }
        }
    }

    // MARK: - 깊이 캡 경계 (cap = 48)

    private static func nestedArray(_ n: Int) -> String {
        String(repeating: "[", count: n) + String(repeating: "]", count: n)
    }

    private static func nestedObject(_ n: Int) -> String {
        String(repeating: #"{"a":"#, count: n - 1) + "{}" + String(repeating: "}", count: n - 1)
    }

    /// 두 경계 테스트 모두 **기본 워커 스택**에서 돈다. 캡이 최악 구성(객체)의 실측 천장 104
    /// 아래로 내려왔으므로 특수 스택이 필요 없다 — 마진은 객체 2.17배·배열 ~3.27배(천장 157±3)다.
    ///
    /// 특수 스택 하네스를 걷어낸 것이 버는 것 셋: 무한 대기 경로 제거(세마포어 `wait`에 타임아웃이
    /// 없어 실패가 아니라 행에 걸렸다), 공허한 단언 제거(스레드 완주 단언은 `wait`이 반환하는 모든
    /// 경로에서 참이라 아무것도 검사하지 않았다), 그리고 격차를 감추는 것을 그만둠.
    ///
    /// 이 테스트들이 프레임 증가에 대한 **자기 검증**이 되는 성질은 실재하나 약하다 — 위 마진을
    /// 넘는 증가에만 발화하므로 지역변수 하나 추가 같은 변화는 잡지 못한다. 진짜 천장 감시는
    /// 깊이당 fresh process 사다리가 필요한데, 하드 스택 오버플로가 SIGSEGV라 in-process로
    /// 관측할 수 없고 천장 자체가 ±3로 비결정적이라 CI 단언으로 만들면 깜빡인다.
    @Test func arrayDepthBoundary() {
        #expect(reason(Self.nestedArray(48)) == nil, "깊이 48 배열은 파싱돼야 함")
        #expect(reason(Self.nestedArray(49)) == .depthLimitExceeded)
    }

    @Test func objectDepthBoundary() {
        #expect(reason(Self.nestedObject(48)) == nil, "깊이 48 객체는 파싱돼야 함")
        #expect(reason(Self.nestedObject(49)) == .depthLimitExceeded)
    }

    // MARK: - 오프셋 범위 퍼즈

    /// 위치 계약 `0...count`를 **던져진 에러 전량**에 대해 친다.
    ///
    /// 이 파일의 다른 테스트들은 특정 사유를 골라 부르지만, 계약을 유지하는 것은 팩토리를 경유하는
    /// 30개 throw 지점 각자다. 그중 범위 단언이 닿는 사유는 손으로 고른 몇 개뿐이라, 나머지 지점이
    /// 계약을 깨도 아무것도 실패하지 않는다. **런타임 장치(`assert`·클램프) 대신 이 퍼저가 그 폭을
    /// 산다** — 클램프는 위반을 무음으로 수리하고 `assert`는 debug 실행을 비결정적으로 만들면서
    /// 위반 보고를 지운다는 것이 측정됐다.
    ///
    /// 단언을 회당이 아니라 누적으로 거는 이유: 2만 회 각각에 `#expect`를 걸면 실행 요약이 2만 건의
    /// 통과로 뒤덮여 실패 하나를 읽기 어렵다. 대신 위반을 세고 **첫 위반의 전문을 기록**한다.
    ///
    /// **공허 방지 가드**: 던져진 건수 자체를 단언한다. 알파벳이 바뀌어 대부분의 입력이 파스에
    /// 성공하게 되면 이 테스트는 아무것도 재지 않는데, 그 상태도 초록이기 때문이다.
    @Test func parseErrorOffsetAlwaysInRange() {
        let alphabet: [UInt8] = Array(#"{}[]",:0123456789abcdefnulstre\/ .-+eE"#.utf8)
            + [0x00, 0x09, 0x0A, 0x80, 0xC3, 0xA9, 0xEF, 0xBB, 0xBF]
        var rng = SeededGenerator(seed: 0xF00D_CAFE_1234_5678)
        var thrown = 0
        var violations = 0
        var firstViolation: String?

        for _ in 0..<20_000 {
            let len = Int.random(in: 0...24, using: &rng)
            var bytes: [UInt8] = []
            bytes.reserveCapacity(len)
            for _ in 0..<len { bytes.append(alphabet.randomElement(using: &rng)!) }
            do {
                _ = try CanonJSON.parse(bytes)
            } catch {
                thrown += 1
                if error.byteOffset < 0 || error.byteOffset > bytes.count {
                    violations += 1
                    if firstViolation == nil {
                        firstViolation = "reason=\(error.reason) offset=\(error.byteOffset) "
                            + "count=\(bytes.count) bytes=\(bytes)"
                    }
                }
            }
        }

        #expect(violations == 0, "위치 계약 위반 \(violations)건 — 첫 건: \(firstViolation ?? "-")")
        #expect(thrown > 1000, "던져진 에러가 \(thrown)건뿐 — 알파벳이 계약을 시험하지 못한다")
    }
}
