import Testing
import Foundation
@testable import CCLaneKit

/// 방출 벡터 — float · int · 문자열, 그리고 present-null.
///
/// 세 리프 종류가 **서로 다른 경로**로 방출된다는 것이 이 스위트의 요점이다. float 는 우리가
/// mint 하지 않으므로 오직 raw 토큰 보존 경로로만 나오고, int 는 mint 경로에서 포매터를 타며,
/// 문자열은 mint 경로에서 이스케이퍼를 탄다. 한 경로만 보는 스위트는 나머지 둘의 회귀를 놓친다.
struct EmissionVectorTests {
    // MARK: - float

    /// float·지수·subnormal·초-Int64 정수는 **파스된 바이트 그대로** 나온다. 어떤 수치 타입도
    /// 거치지 않는다는 것을 `int64Value == nil` 로 함께 고정한다 — 거쳤다면 표기가 정규화되면서
    /// 바이트가 달라진다.
    @Test func rawNumberTokensEmitVerbatim() throws {
        let tokens = DifferentialFixtures.canonText("numbers-raw.tsv")
            .split(separator: "\n").map(String.init)
        #expect(!tokens.isEmpty, "numbers-raw.tsv 를 읽지 못했다")
        for token in tokens {
            let bytes = Array(token.utf8)
            let value = try CanonJSON.parse(bytes)
            #expect(CanonJSON.encode(value, .compact) == bytes, "숫자 verbatim 불일치: \(token)")
        }
    }

    @Test func floatTokensNeverRoutThroughAnIntegerType() throws {
        for token in ["1e-07", "0.0000001", "-0.0", "1.5", "2.2250738585072014e-308"] {
            guard case .number(let n) = try CanonJSON.parse(Array(token.utf8)) else {
                Issue.record("\(token) 이 숫자로 파스되지 않았다")
                continue
            }
            #expect(n.int64Value == nil, "\(token) 이 Int64 로 강제 변환됐다")
            #expect(n.doubleValue != nil)
            #expect(n.rawTokenBytes.map { Array($0) } == Array(token.utf8))
            #expect(CanonJSON.encode(.number(n), .compact) == Array(token.utf8))
        }
    }

    // MARK: - int

    /// mint 된 정수는 `Int64.description` 으로 나온다 — 경계값 포함.
    @Test func mintedIntegersEmitAsDescription() {
        for value: Int64 in [0, -1, 42, 1_767_225_845, Int64.min, Int64.max] {
            let bytes = CanonJSON.encode(.mint(value), .compact)
            #expect(String(decoding: bytes, as: UTF8.self) == value.description)
        }
    }

    // MARK: - 문자열

    /// mint 된 문자열의 이스케이프 알파벳. 스페이스·`/`·DEL·비ASCII 는 raw 통과이고, C0 단축형이
    /// 없는 것만 소문자 `\u00xx` 다.
    @Test func mintedStringsFollowTheEscaperAlphabet() {
        let vectors: [(String, String)] = [
            ("", "\"\""),
            ("plain", "\"plain\""),
            ("a b", "\"a b\""),
            ("a/b", "\"a/b\""),
            ("q\"q", "\"q\\\"q\""),
            ("b\\b", "\"b\\\\b\""),
            ("t\tt", "\"t\\tt\""),
            ("n\nn", "\"n\\nn\""),
            ("r\rr", "\"r\\rr\""),
            ("\u{08}", "\"\\b\""),
            ("\u{0C}", "\"\\f\""),
            ("\u{00}", "\"\\u0000\""),
            ("\u{0B}", "\"\\u000b\""),
            ("\u{1F}", "\"\\u001f\""),
            ("\u{7F}", "\"\u{7F}\""),
            ("가", "\"가\""),
            ("café", "\"café\""),
        ]
        for (input, expected) in vectors {
            let bytes = CanonJSON.encode(.mint(input), .compact)
            #expect(String(decoding: bytes, as: UTF8.self) == expected,
                    "이스케이프 불일치: \(input.debugDescription)")
        }
    }

    /// 파스된 문자열은 소스 철자를 그대로 유지한다 — 백슬래시-u 로 적힌 것을 리터럴로 정규화하지
    /// 않는다. mint 경로와 raw 경로가 서로 다른 바이트를 낼 수 있다는 사실 자체가 계약이다.
    @Test func parsedStringsKeepTheirSourceSpelling() throws {
        let source = Array("\"\\u00e9\"".utf8)
        let value = try CanonJSON.parse(source)
        #expect(CanonJSON.encode(value, .compact) == source)
        guard case .string(let s) = value else {
            Issue.record("문자열로 파스되지 않았다")
            return
        }
        #expect(s.value == "é")
        #expect(CanonJSON.encode(.mint(s.value), .compact) != source,
                "mint 경로와 raw 경로가 같은 바이트를 냈다 — raw 보존이 사라졌다")
    }

    // MARK: - present-null

    /// `absent` 와 `present(.null)` 은 서로 다른 바이트를 낳는다. 이 구별이 스냅샷 포맷 전체가
    /// 서 있는 자리다.
    @Test func presentNullAndAbsentEmitDifferentBytes() {
        var withNull = JSONObject()
        withNull.set("a", .mint(Int64(1)))
        withNull.setNull("b")

        var withoutKey = JSONObject()
        withoutKey.set("a", .mint(Int64(1)))

        let nullBytes = CanonJSON.encode(.object(withNull), .compact)
        let absentBytes = CanonJSON.encode(.object(withoutKey), .compact)
        #expect(String(decoding: nullBytes, as: UTF8.self) == "{\"a\":1,\"b\":null}")
        #expect(String(decoding: absentBytes, as: UTF8.self) == "{\"a\":1}")
        #expect(nullBytes != absentBytes)
        #expect(withNull.get("b") == .present(.null))
        #expect(withoutKey.get("b") == .absent)
    }

    /// 스냅샷 왕복에서도 그 구별이 살아남는다 — 인코드·디코드를 지나 present-null 이 여전히
    /// 값이고 부재가 여전히 부재다.
    @Test func snapshotRoundTripPreservesPresentNull() throws {
        var document = JSONObject()
        document.setNull("clientDataCache")
        document.set("userID", .mint("u-1"))
        let snapshot = AccountSnapshot.capture(from: document)
        let decoded = try AccountSnapshot.decode(snapshot.encoded())
        #expect(decoded == snapshot)
        #expect(decoded.slot("clientDataCache") == .present(.null))
        #expect(decoded.slot("groveConfigCache") == .absent)
        #expect(decoded.encoded() == snapshot.encoded())
    }
}
