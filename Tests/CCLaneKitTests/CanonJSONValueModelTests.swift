import Testing
import Foundation
@testable import CCLaneKit

/// 값 모델 + 순서 보존 맵 + tri-state 단위 테스트.
struct CanonJSONValueModelTests {
    // MARK: - 순서 보존 3규칙 (+ V30 롤백 드리프트)

    @Test func removeThenSetGoesToTail() {
        var obj = JSONObject()
        obj.set("first", .mint(Int64(1)))
        obj.set("grove", .mint(Int64(2)))
        obj.set("last", .mint(Int64(3)))
        #expect(obj.keys == ["first", "grove", "last"])
        let removed = obj.remove("grove")
        #expect(removed)
        #expect(obj.keys == ["first", "last"])
        obj.set("grove", .mint(Int64(9)))
        #expect(obj.keys == ["first", "last", "grove"])  // 원래 중간이 아니라 꼬리로
    }

    @Test func updateIsInPlace() {
        var obj = JSONObject()
        obj.set("a", .mint(Int64(1)))
        obj.set("b", .mint(Int64(2)))
        obj.set("a", .mint(Int64(3)))
        #expect(obj.keys == ["a", "b"])                        // 위치 유지
        #expect(obj.get("a") == .present(.mint(Int64(3))))     // 값만 교체
    }

    @Test func removeReturnsFalseForAbsent() {
        var obj = JSONObject()
        obj.set("a", .mint(Int64(1)))
        let removed = obj.remove("nope")
        #expect(!removed)
        #expect(obj.count == 1)
    }

    @Test func duplicateKeyFirstPositionLastValue() throws {
        let tree = try CanonJSON.parse(Array(#"{"a":1,"b":2,"a":3}"#.utf8))
        guard case .object(let obj) = tree else { Issue.record("객체 아님"); return }
        #expect(obj.keys == ["a", "b"])                        // 첫 위치, 단일 키
        if case .present(.number(let n)) = obj.get("a") {
            #expect(n.int64Value == 3)                         // 마지막 값
        } else {
            Issue.record("a가 숫자가 아님")
        }
    }

    // MARK: - tri-state (absent ≠ null)

    @Test func presentNullDistinctFromAbsent() throws {
        let tree = try CanonJSON.parse(Array(#"{"x":null,"y":"v"}"#.utf8))
        guard case .object(let obj) = tree else { Issue.record("객체 아님"); return }
        #expect(obj.get("x") == .present(.null))
        #expect(obj.contains("x"))
        #expect(obj.get("z") == .absent)
        #expect(!obj.contains("z"))
    }

    @Test func setNullSetsPresentNull() {
        var obj = JSONObject()
        obj.setNull("k")
        #expect(obj.get("k") == .present(.null))
        #expect(obj.contains("k"))
    }

    // MARK: - mint 팩토리

    @Test func mintFactory() {
        #expect(CanonJSON.encode(.mint(Int64(42)), .compact) == Array("42".utf8))
        #expect(CanonJSON.encode(.mint("hi"), .compact) == Array(#""hi""#.utf8))
        #expect(CanonJSON.encode(.mint(true), .compact) == Array("true".utf8))
        #expect(CanonJSON.encode(.mint(false), .compact) == Array("false".utf8))
        #expect(CanonJSON.encode(.mintNull, .compact) == Array("null".utf8))
    }

    // MARK: - 동등성 시맨틱

    @Test func jsonStringEqualsByValue() {
        // 같은 값이면 raw·minted 동등 (set no-op churn 감지용).
        let minted = JSONString(minting: "abc")
        let raw = JSONString(rawToken: Array(#""abc""#.utf8), decoded: "abc")
        #expect(minted == raw)
    }

    @Test func jsonNumberEqualsByProvenance() {
        // raw ≠ minted (저장소 기준). 초-Int64/float by-value가 잘 정의 안 됨.
        let minted = JSONNumber(minting: 42)
        let raw = JSONNumber(rawToken: Array("42".utf8))
        #expect(minted != raw)
        #expect(minted == JSONNumber(minting: 42))
        #expect(raw == JSONNumber(rawToken: Array("42".utf8)))
        #expect(raw.int64Value == 42)
        let overflow = JSONNumber(rawToken: Array("100000000000000000000".utf8))
        #expect(overflow.int64Value == nil)   // 오버플로우 → nil, 방출 경로 무접촉
        #expect(overflow.doubleValue == 1e20)
    }

    @Test func jsonKeyEqualsByName() {
        let minted = JSONKey(minting: "café")
        let raw = JSONKey(rawToken: Array(#""café""#.utf8), name: "café")
        #expect(minted == raw)
        #expect(minted.hashValue == raw.hashValue)
    }

    // MARK: - 소스 이스케이프 철자 보존 (raw 토큰 verbatim)

    @Test func escapeSpellingPreservedVerbatim() throws {
        // é·\/·\t 모두 raw 토큰으로 verbatim 재방출 — 우리 이스케이퍼를 거치지 않는다.
        for src in [#"{"k":"café"}"#, #"{"p":"a\/b"}"#, #"["x\ty"]"#] {
            let bytes = Array(src.utf8)
            let out = CanonJSON.encode(try CanonJSON.parse(bytes), .compact)
            #expect(out == bytes, "verbatim 보존 실패: \(src)")
        }
    }

    // MARK: - 공백 정규화 (파서가 폐기, 에미터가 재도출)

    @Test func whitespaceNormalized() throws {
        let messy = Array("{  \"a\" : 1 ,\n\"b\":[ 1, 2 ] }".utf8)
        let compact = String(decoding: CanonJSON.encode(try CanonJSON.parse(messy), .compact), as: UTF8.self)
        #expect(compact == #"{"a":1,"b":[1,2]}"#)
        let pretty = String(decoding: CanonJSON.encode(try CanonJSON.parse(messy), .pretty), as: UTF8.self)
        #expect(pretty == "{\n  \"a\": 1,\n  \"b\": [\n    1,\n    2\n  ]\n}")
    }

    @Test func emptyContainersNoInnerNewline() throws {
        let pretty = String(decoding: CanonJSON.encode(try CanonJSON.parse(Array(#"{"o":{},"a":[]}"#.utf8)), .pretty), as: UTF8.self)
        #expect(pretty == "{\n  \"o\": {},\n  \"a\": []\n}")
    }
}
