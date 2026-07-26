import Testing
import Foundation
@testable import CCLaneKit

/// 동결 안전 게이트 계약의 잠금. 코퍼스 라운드트립(전부 identical)과 골든(민트 분기)이 닿지
/// 못하는 **cold divergence 영역**을 점유한다 — `identical == false`인데 그것이 진행해도 되는
/// cosmetic인지 중단해야 할 드리프트인지 가르는 바로 그 판정이다.
///
/// 판정은 전부 공개 `RoundTripReport.isProceedCosmetic`을 그대로 쓴다(테스트 전용 술어를 따로
/// 두지 않는다 — 계약과 테스트가 같은 코드를 보게 해 둘이 갈라질 여지를 없앤다).
struct CanonJSONSafetyGateContractTests {
    // MARK: - 진행 집합 파티션 (트리 동일 · 바이트 상이)

    /// 중복 키 문서는 원본과 재방출이 **같은 순서 보존 맵으로 dedup**되어 트리 워크가 아무
    /// divergence도 못 낸다. 그래도 바이트는 달라졌으므로 진행시켜서는 안 된다.
    @Test func dupKeyIsByteResidueAndNotProceed() {
        let sources = [
            #"{"a":1,"a":2}"#,                                              // flat
            #"{"profile":{"name":"n","token":"t1","token":"t2"},"e":"x"}"#,  // nested
        ]
        for src in sources {
            for mode in [EmitMode.compact, .pretty] {
                let r = CanonJSON.roundTripCheck(Data(src.utf8), mode)
                #expect(!r.identical, "중복 키가 바이트 동일로 나옴: \(src)/\(mode)")
                #expect(r.parsed)
                #expect(r.category == .byteResidue, "\(src)/\(mode) → \(r.category)")
                #expect(!r.isProceedCosmetic, "중복 키 붕괴가 진행 집합으로 샘: \(src)/\(mode)")
            }
        }
    }

    /// 진짜 whitespace 재포맷만이 진행 집합에 남는다. 위 `dupKey…`와 이 테스트가 함께
    /// "트리 동일 · 바이트 상이" 영역을 진행/중단으로 **분할**한다.
    @Test func genuineWhitespaceReformatIsProceed() {
        let src = "{\n  \"a\": 1,\n  \"b\": [1, 2]\n}"
        let r = CanonJSON.roundTripCheck(Data(src.utf8), .compact)
        #expect(!r.identical)
        #expect(r.category == .structuralWhitespace)
        #expect(r.isProceedCosmetic)
        #expect(r.divergences.allSatisfy { $0.category == .structuralWhitespace })
    }

    /// 중복 키의 두 철자가 **다른 바이트**일 때도(첫 키는 `é` 6바이트 이스케이프, 둘째 키는
    /// 리터럴 UTF-8 `é`) 첫 키의 raw 토큰이 생존해 재방출 바이트가 원본과 달라진다.
    @Test func dupKeyWithDifferentEscapeSpellingIsByteResidue() {
        let src = "{\"caf\\u00e9\":1,\"café\":2}"
        // 두 키의 소스 바이트가 실제로 다른지부터 확인 — 같으면 이 테스트는 공허하다.
        #expect(src.utf8.contains(0x5C), "첫 키에 백슬래시 이스케이프가 없음")
        for mode in [EmitMode.compact, .pretty] {
            let r = CanonJSON.roundTripCheck(Data(src.utf8), mode)
            #expect(r.parsed)
            #expect(r.category == .byteResidue, "\(mode) → \(r.category)")
            #expect(!r.isProceedCosmetic)
        }
    }

    // MARK: - `stripInsignificantWhitespace` 직접 단위 테스트

    /// 헬퍼를 `compare` 경유로만 시험하면 **공허**하다: 그 분기에 도달하는 입력은 트리가 동일해
    /// 문자열 토큰 바이트도 이미 같으므로 naive strip과 string-aware strip이 구별되지 않는다.
    /// 그래서 `@testable`로 직접 호출해 문자열 경계 처리를 단언한다.
    @Test func stripRemovesOnlyWhitespaceOutsideStrings() {
        func strip(_ s: String) -> String {
            String(decoding: CanonJSON.stripInsignificantWhitespace(Data(s.utf8)), as: UTF8.self)
        }
        // 문자열 밖 공백·개행·탭은 제거
        #expect(strip("{ \"a\" : 1 }") == #"{"a":1}"#)
        #expect(strip("{\n\t\"a\": [1, 2]\n}") == #"{"a":[1,2]}"#)
        // 문자열 안 공백은 보존
        #expect(strip(#"{"a":"x  y"}"#) == #"{"a":"x  y"}"#)
        // 이스케이프된 따옴표가 in-string 상태를 잘못 종료시키지 않는다
        // (종료로 오인하면 뒤따르는 공백이 제거돼 결과가 달라진다)
        #expect(strip(#"{"a":"q\" b"}"#) == #"{"a":"q\" b"}"#)
        // 이스케이프된 백슬래시 다음의 따옴표는 진짜 종료 → 그 뒤 공백은 제거된다
        #expect(strip(#"{"a":"c\\" , "b":2}"#) == #"{"a":"c\\","b":2}"#)
    }

    // MARK: - `.keyOrder` 게이트 · 멤버십 라벨

    @Test func keyOrderFiresOnlyOnSameKeySet() {
        let reordered = CanonJSON.compare(Data(#"{"a":1,"b":2}"#.utf8), Data(#"{"b":2,"a":1}"#.utf8))
        #expect(reordered.divergences.contains { $0.category == .keyOrder })
        #expect(!reordered.isProceedCosmetic)

        // 멤버십 변경은 순서 문제가 아니다 — `.keyOrder`가 아니라 값 수준 드리프트로 분류된다.
        let dropped = CanonJSON.compare(Data(#"{"a":1,"b":2}"#.utf8), Data(#"{"a":1}"#.utf8))
        #expect(!dropped.divergences.contains { $0.category == .keyOrder })
        #expect(dropped.category == .valueMismatch)
    }

    /// 드롭된 null은 헤드라인이 `.absentNullDrift`여야 한다 — 예전에는 `.keyOrder`가 선점했다.
    @Test func droppedNullHeadlinesAsAbsentNullDrift() {
        let r = CanonJSON.compare(Data(#"{"x":null,"y":1}"#.utf8), Data(#"{"y":1}"#.utf8))
        #expect(r.category == .absentNullDrift)
        #expect(!r.divergences.contains { $0.category == .keyOrder })
        #expect(!r.isProceedCosmetic)
    }

    // MARK: - 재파스 실패

    /// 우리 에미터 출력이 되파싱되지 않는 내부 불변식 위반. 중단 신호는 category가 아니라
    /// `parsed == false`이며, category가 진행 집합인 `.none`이어도 진행해서는 안 된다.
    @Test func reparseFailureIsNotProceed() {
        let r = CanonJSON.compare(Data(#"{"a":1}"#.utf8), Data("{invalid".utf8))
        #expect(!r.parsed)
        #expect(r.category == .none)
        #expect(!r.isProceedCosmetic, "category가 .none이라는 이유로 진행 집합에 샘")
        #expect(r.firstDivergenceOffset != nil)
    }

    // MARK: - 헤드라인 = 최대 심각도

    /// DFS 첫 divergence(`.escape`)가 뒤의 더 심각한 `.absentNullDrift`를 가리지 않는다.
    @Test func headlineIsMaxSeverityNotDFSFirst() {
        let r = CanonJSON.compare(Data(#"{"a":"x","b":null}"#.utf8), Data(#"{"a":"y"}"#.utf8))
        #expect(r.divergences.first?.category == .escape, "divergences는 DFS 순서를 유지해야 함")
        #expect(r.category == .absentNullDrift, "헤드라인이 최대 심각도가 아님: \(r.category)")
        #expect(!r.isProceedCosmetic)
    }

    // MARK: - `.valueMismatch` 세 갈래 · `.length` 양성

    /// `.valueMismatch`가 싣는 세 의미를 전수 고정한다. 이 셋이 잠기지 않으면 `.length`를
    /// "배열 원소 개수"로 좁힌 것이 조용히 풀린다.
    @Test func valueMismatchCoversItsThreeMeanings() {
        // (a) bool 플립
        let boolFlip = CanonJSON.compare(Data(#"{"a":true}"#.utf8), Data(#"{"a":false}"#.utf8))
        #expect(boolFlip.category == .valueMismatch)

        // (b) 비-null 타입 불일치
        let typeChange = CanonJSON.compare(Data(#"{"a":"s"}"#.utf8), Data(#"{"a":{}}"#.utf8))
        #expect(typeChange.category == .valueMismatch)

        // (c) 비-null 키 멤버십 — 추가된 쪽(드롭된 쪽은 keyOrderFiresOnlyOnSameKeySet가 고정)
        let added = CanonJSON.compare(Data(#"{"a":1}"#.utf8), Data(#"{"a":1,"b":2}"#.utf8))
        #expect(added.category == .valueMismatch)

        for r in [boolFlip, typeChange, added] { #expect(!r.isProceedCosmetic) }
    }

    /// `.length`를 "배열 원소 개수 불일치"로 좁힌 뒤 유일한 생산자(`walkArray`)를 실제로 발화시킨다.
    /// 이 양성 핀이 없으면 동결 공개 케이스가 한 번도 관측되지 않은 채 출하된다.
    @Test func lengthFiresOnArrayCountMismatch() {
        let r = CanonJSON.compare(Data(#"{"a":[1,2]}"#.utf8), Data(#"{"a":[1,2,3]}"#.utf8))
        #expect(r.category == .length)
        #expect(r.divergences.contains { $0.category == .length })
        #expect(!r.isProceedCosmetic)
    }

    // MARK: - 동결 표면 핀

    /// 케이스 집합과 진행 집합을 동결한다. 아래 `switch`는 exhaustive라서 케이스가 추가·삭제되면
    /// **컴파일이 깨져** 동결이 조용히 풀리지 않는다.
    @Test func divergenceCategoryFrozenAtNineCases() {
        let all: [RoundTripReport.DivergenceCategory] = [
            .none, .structuralWhitespace, .escape, .numberFormat,
            .absentNullDrift, .keyOrder, .length, .byteResidue, .valueMismatch,
        ]
        #expect(all.count == 9)
        for category in all {
            switch category {
            case .none, .structuralWhitespace, .escape, .numberFormat,
                 .absentNullDrift, .keyOrder, .length, .byteResidue, .valueMismatch:
                break
            }
        }
        // 진행 집합은 정확히 `{.none, .structuralWhitespace}` 둘뿐이다.
        let proceed = all.filter {
            RoundTripReport(
                identical: false, parsed: true, firstDivergenceOffset: 0,
                category: $0, divergences: []
            ).isProceedCosmetic
        }
        #expect(proceed == [.none, .structuralWhitespace])

        // `parsed == false`면 category와 무관하게 진행 집합이 아니다.
        for category in all {
            let stopped = RoundTripReport(
                identical: false, parsed: false, firstDivergenceOffset: 0,
                category: category, divergences: []
            )
            #expect(!stopped.isProceedCosmetic)
        }
    }
}
