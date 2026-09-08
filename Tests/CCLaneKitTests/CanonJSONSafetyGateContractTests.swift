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
    @Test func dupKeyWithDifferentEscapeSpellingIsByteResidue() throws {
        let src = "{\"caf\\u00e9\":1,\"café\":2}"
        // 공허 방지 가드 — 이 테스트의 이름이 약속하는 **두 성질을 각각** 고정한다. 백슬래시가
        // 존재한다는 것만 확인하면 둘 중 어느 것도 증명되지 않는다.
        // (1) 두 키의 소스 철자가 바이트로 다르다 — 하나는 ASCII 이스케이프 시퀀스, 다른 하나는
        //     리터럴 U+00E9 스칼라라서 같은 이름을 서로 다른 바이트로 적고 있다.
        #expect(src.contains("\\u00e9"), "첫 키가 이스케이프 철자가 아니면 '다른 철자'가 아니다")
        #expect(src.unicodeScalars.contains("\u{e9}"), "둘째 키가 리터럴 철자가 아니면 '다른 철자'가 아니다")
        // (2) 그럼에도 같은 이름으로 dedup되어 중복 키가 된다.
        guard case .object(let parsed) = try CanonJSON.parse(Array(src.utf8)) else {
            Issue.record("최상위가 객체가 아님")
            return
        }
        #expect(parsed.keys == ["café"], "dedup되지 않으면 중복 키 시나리오가 아니다: \(parsed.keys)")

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

    /// `walk`의 타입 불일치(`default:`) 분기 중 **null 쪽 갈래**. 키는 양쪽에 있는데 한쪽만 null인
    /// 경우로, 키가 통째로 사라지는 멤버십 갈래(`droppedNullHeadlinesAsAbsentNullDrift`)와는 다른
    /// 코드 경로다. null 대 present는 이 코드베이스의 시그니처 위험이라(그래서 `Slot`·`setNull`이
    /// 존재한다) 두 갈래를 각각 고정한다.
    ///
    /// 같은 `default:` 분기의 **비-null 갈래**는 `.valueMismatch`로 가며 그쪽은
    /// `valueMismatchCoversItsThreeMeanings`가 든다 — 두 서술은 같은 분기의 서로 다른 갈래다.
    @Test func walkTypeMismatchNullDriftIsReported() {
        let nullToValue = CanonJSON.compare(Data(#"{"a":null}"#.utf8), Data(#"{"a":1}"#.utf8))
        #expect(nullToValue.category == .absentNullDrift, "null→값이 \(nullToValue.category)로 분류됨")
        #expect(!nullToValue.isProceedCosmetic)

        let valueToNull = CanonJSON.compare(Data(#"{"a":1}"#.utf8), Data(#"{"a":null}"#.utf8))
        #expect(valueToNull.category == .absentNullDrift, "값→null이 \(valueToNull.category)로 분류됨")
        #expect(!valueToNull.isProceedCosmetic)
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
    /// `outcome != .ok`이며, category가 `.none`이어도 진행해서는 안 된다.
    @Test func reparseFailureIsNotProceed() {
        let r = CanonJSON.compare(Data(#"{"a":1}"#.utf8), Data("{invalid".utf8))
        #expect(r.outcome == .reemitParseFailure, "재파스 실패가 입력 파스 실패와 뭉개짐: \(r.outcome)")
        #expect(!r.parsed)
        #expect(r.category == .none)
        #expect(!r.isProceedCosmetic, "category가 .none이라는 이유로 진행 집합에 샘")
        #expect(r.firstDivergenceOffset != nil)
    }

    /// `ParseOutcome` **네 케이스**가 각각 **실제 코드 경로로** 생산되는지. 리포트를 손으로
    /// 구성하는 것만으로는 그 분기가 도달 가능하다는 것이 증명되지 않는다. 이 테스트가 없으면
    /// 2단계에서 나눈 guard를 다시 하나로 합쳐도 아무것도 실패하지 않는다.
    ///
    /// **동결 테스트와 함께 있어야 하는 이유**: 컴파일러와 `allCases` 기수 단언은 케이스의
    /// **존재** 갱신은 강제하지만 그 케이스가 실제로 생산되는지는 아무것도 강제하지 않는다.
    /// 케이스를 하나 더하고 아무 데서도 내지 않아도 전 스위트가 초록이 되는 것이 실측됐다.
    @Test func parseOutcomeCasesAreEachProducedByRealPaths() {
        // `.ok` — 정상 왕복(바이트 동일).
        #expect(CanonJSON.roundTripCheck(Data(#"{"a":1}"#.utf8), .compact).outcome == .ok)

        // `.inputParseFailure` — 공개 진입점에 잘린 입력.
        #expect(CanonJSON.roundTripCheck(Data(#"{"a":1,"#.utf8), .compact).outcome == .inputParseFailure)

        // `.inputRejectedByLimit` — 구조적으로 유효한 깊이 49 문서. 손상이 아니라 우리 정책이
        // 거부하는 것이므로 위 케이스와 갈라져야 한다.
        #expect(CanonJSON.roundTripCheck(Data(Self.nestedObject(49).utf8), .compact).outcome
                    == .inputRejectedByLimit)

        // `.reemitParseFailure` — 공개 진입점으로는 **구조적으로 도달 불가**하다(그 경로의 actual은
        // 방금 파스에 성공한 트리를 우리 에미터가 방출한 바이트라, 발화하려면 에미터가 이미 깨져
        // 있어야 한다). 그래서 internal `compare`에 파스 불가한 actual을 직접 넣어 분기를 점유한다.
        #expect(CanonJSON.compare(Data(#"{"a":1}"#.utf8), Data("{invalid".utf8)).outcome
                    == .reemitParseFailure)
    }

    /// 깊이 `n`의 중첩 객체 소스. `n == 1`이면 `{}`.
    static func nestedObject(_ n: Int) -> String {
        String(repeating: #"{"a":"#, count: n - 1) + "{}" + String(repeating: "}", count: n - 1)
    }

    /// 오프셋 **의미가 `outcome`에서 도출 가능**함을 고정한다. 핵심 단언은 상수가 아니라 계약이다:
    /// 같은 `outcome`이면 같은 오프셋 의미.
    ///
    /// 픽스처 선택이 이 테스트의 전부다 — 두 후보 오프셋(파스가 깨지는 자리 대 첫 바이트 불일치
    /// 자리)이 **증명적으로 달라야** 한다. 설계 과정에서 쓰였던 `{invalid` 대 `{"a":1}`은 두 자리가
    /// 구조적으로 같아 어떤 guard 형태에서도 오프셋이 같았고, 즉 옳은 속성을 단언하면서도 **구조적으로
    /// 실패할 수 없는** 테스트였다.
    @Test func offsetMeaningIsDerivableFromOutcome() {
        let bad = Data(#"{"a":1, bad}"#.utf8)      // 파스는 위치 8에서 깨진다
        let good = Data(#"{"a":1}"#.utf8)          // 첫 바이트 불일치는 위치 6이다

        // 공허 방지 가드 — 두 후보가 실제로 갈리는지 먼저 증명한다.
        let parseErrorOffset = CanonJSON.roundTripCheck(bad, .compact).firstDivergenceOffset?.byteOffset
        var firstByteMismatch: Int?
        for (i, pair) in zip([UInt8](bad), [UInt8](good)).enumerated() where pair.0 != pair.1 {
            firstByteMismatch = i
            break
        }
        #expect(parseErrorOffset != firstByteMismatch,
                "두 후보 오프셋이 같으면 이 테스트는 구조적으로 실패할 수 없다")

        // 계약: `.inputParseFailure`의 두 생산자가 같은 의미(파스-에러 오프셋)를 싣는다.
        let viaPublicEntry = CanonJSON.roundTripCheck(bad, .compact)
        let viaCompare = CanonJSON.compare(bad, good)
        #expect(viaPublicEntry.outcome == .inputParseFailure)
        #expect(viaCompare.outcome == .inputParseFailure)
        #expect(viaPublicEntry.firstDivergenceOffset == viaCompare.firstDivergenceOffset,
                "같은 outcome인데 오프셋 의미가 다르다: \(String(describing: viaPublicEntry.firstDivergenceOffset)) vs \(String(describing: viaCompare.firstDivergenceOffset))")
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

    // MARK: - `severityRank` 계층

    /// 소스가 논증한 심각도 경계를 **실행 가능하게** 고정한다. 이것이 없으면 경계를 반전시켜도
    /// 전 스위트가 green인 채 헤드라인만 조용히 재라벨된다 — 자격증명 값 손상이 배열 개수 변화보다
    /// 아래로 강등돼도 아무도 모른다.
    ///
    /// **진입점은 공개 `roundTripCheck`가 아니라 internal `compare`다.** 공개 경로에서는 로케이터
    /// 목록이 한 원소를 넘지 않아 두 category를 함께 낼 수 없기 때문이다. 따라서 고정할 수 있는
    /// 것은 **두 category를 동시에 발화시키는 바이트 쌍이 존재하는 경계**뿐이며, 인접 경계를 전부
    /// 덮어 추이적으로 사슬을 잠근다.
    ///
    /// 각 행에 **공허 방지 가드 2개**를 건다 — 두 category가 실제로 함께 발화해야 순위 비교가
    /// 의미를 갖는다.
    ///
    /// 고정 **불가능**한 셋(`.byteResidue`·`.structuralWhitespace`·`.none`)은 구조적 이유다:
    /// 앞 둘은 `if divergences.isEmpty` 안에서만 append되어 항상 목록의 유일한 원소이고, `.none`은
    /// 어떤 append 지점에서도 생산되지 않는다. 즉 다른 category와 결코 공기하지 않아 순위가
    /// 참조되지 않는다. 이것은 **완전성 증명이지 커버리지 공백이 아니다** — 불가능한 행을 추가해
    /// "고치지" 말 것.
    ///
    /// 동률인 `.escape`와 `.numberFormat` 사이는 **의도적으로 고정하지 않는다**. `max(by:)`가 DFS에서
    /// 먼저 닿는 쪽을 반환하는 것은 결정적이지만 코드가 약속한 바가 아니라, 고정하면 구현 세부를
    /// 동결하게 된다.
    @Test func severityHierarchyIsPinnedByCoProducibleCategoryPairs() {
        // (경계 이름, expected, actual, 낮은 쪽, 높은 쪽)
        let rows: [(String, String, String, RoundTripReport.DivergenceCategory,
                    RoundTripReport.DivergenceCategory)] = [
            ("absentNullDrift > valueMismatch", #"{"a":null,"b":true}"#, #"{"b":false}"#,
             .valueMismatch, .absentNullDrift),
            ("valueMismatch > escape", #"{"a":"x","b":true}"#, #"{"a":"y","b":false}"#,
             .escape, .valueMismatch),
            ("escape > length", #"{"a":"x","b":[1]}"#, #"{"a":"y","b":[1,2]}"#,
             .length, .escape),
            ("numberFormat > length", #"{"a":1,"b":[1]}"#, #"{"a":2,"b":[1,2]}"#,
             .length, .numberFormat),
            ("escape > keyOrder", #"{"a":"x","b":1}"#, #"{"b":1,"a":"y"}"#,
             .keyOrder, .escape),
            ("numberFormat > keyOrder", #"{"a":1,"b":2}"#, #"{"b":2,"a":9}"#,
             .keyOrder, .numberFormat),
            ("length > keyOrder", #"{"a":[1],"b":2}"#, #"{"b":2,"a":[1,3]}"#,
             .keyOrder, .length),
            ("valueMismatch > numberFormat", #"{"a":true,"b":1}"#, #"{"a":"x","b":2}"#,
             .numberFormat, .valueMismatch),
        ]
        for (name, expected, actual, lower, higher) in rows {
            let r = CanonJSON.compare(Data(expected.utf8), Data(actual.utf8))
            let produced = Set(r.divergences.map(\.category))
            // 공허 방지 가드 2개 — 두 category가 실제로 공기해야 순위 비교가 의미를 갖는다.
            #expect(produced.contains(lower), "\(name): 낮은 쪽 \(lower)이 발화하지 않음 → \(produced)")
            #expect(produced.contains(higher), "\(name): 높은 쪽 \(higher)이 발화하지 않음 → \(produced)")
            #expect(r.category == higher, "\(name): 헤드라인이 \(higher)가 아니라 \(r.category)")
        }
    }

    // MARK: - 동결 표면 핀

    /// 케이스 집합을 동결한다. 기수 단언 대상은 **enum 자신(`allCases`)**이지 손으로 쓴 리터럴이
    /// 아니다 — 리터럴을 세면 그 단언은 enum이 아니라 네 줄 위 배열의 길이를 재는 거짓 증인이 되어,
    /// 새 케이스가 판정에 한 번도 통과되지 않은 채 동결 표면에 합류한다.
    ///
    /// exhaustive `switch`는 **함께 유지한다** — 잡는 것이 다르다. 스위치는 케이스 *작성자*에게
    /// 컴파일 타임 결정을 강제하고, `allCases`는 *테스트*에 런타임 실행을 강제한다.
    @Test func divergenceCategoryFrozenAtNineCases() {
        #expect(RoundTripReport.DivergenceCategory.allCases.count == 9)
        for category in RoundTripReport.DivergenceCategory.allCases {
            switch category {
            case .none, .structuralWhitespace, .escape, .numberFormat,
                 .absentNullDrift, .keyOrder, .length, .byteResidue, .valueMismatch:
                break
            }
        }
    }

    /// `ParseOutcome`도 같은 방식으로 동결한다. 손으로 쓴 리터럴로 고정하면 이 파일이 바로 위에서
    /// 문서화한 거짓 증인 패턴을 그대로 복제하게 된다.
    ///
    /// **`allCases`의 순서는 계약 밖이며 여기서도 단언하지 않는다.** 순서를 단언하면 구현 세부를
    /// 동결하게 되고, 그것은 위 `divergenceCategoryFrozenAtNineCases` 주석이 경고하는 것과 같은
    /// 부류의 거짓 증인이 된다 — 케이스 집합이 아니라 선언 순서를 재게 되기 때문이다.
    @Test func parseOutcomeFrozenAtFourCases() {
        #expect(RoundTripReport.ParseOutcome.allCases.count == 4)
        for outcome in RoundTripReport.ParseOutcome.allCases {
            switch outcome {
            case .ok, .inputParseFailure, .inputRejectedByLimit, .reemitParseFailure:
                break
            }
        }
    }

    /// 진행 판정 술어를 **세 축으로 분리해** 고정한다. 한쪽만 고치면 새 조건이 **한 번도 평가되지
    /// 않은 채** green이 되므로 분리가 load-bearing이다.
    ///
    /// **도달 불가 조합을 고정하는 것은 술어 형태 핀이지 도달성 주장이 아니다.** 축 2는 의도적으로
    /// 도달 불가한 조합(`identical: true`인데 non-`.none` category)을 구성한다 — 나중에 누가 이걸
    /// "정리"하지 않도록 여기 적어 둔다.
    @Test func proceedTruthTableIsFrozenOnThreeAxes() {
        let allCategories = RoundTripReport.DivergenceCategory.allCases

        // 축 1 — `identical: false, outcome: .ok`에서 진행 가능한 category는 정확히 하나다.
        let proceedWhenDiverged = allCategories.filter {
            RoundTripReport(
                identical: false, outcome: .ok, firstDivergenceOffset: BytePosition(0),
                category: $0, divergences: []
            ).isProceedCosmetic
        }
        #expect(proceedWhenDiverged == [.structuralWhitespace])

        // 축 2 — `identical: true, outcome: .ok`면 category와 무관하게 진행이다. `.none`에서만
        // 단언하면 제거하려는 결합(`.none` ⟹ 바이트 동일)을 다시 인코딩하게 되므로 전수 순회한다.
        for category in allCategories {
            let identicalReport = RoundTripReport(
                identical: true, outcome: .ok, firstDivergenceOffset: nil,
                category: category, divergences: []
            )
            #expect(identicalReport.isProceedCosmetic,
                    "identical인데 진행이 아님: \(category)")
        }

        // 축 3 — `outcome != .ok`면 무엇이든 진행 불가. **`identical`까지 순회**하는 것이
        // load-bearing이다: `identical || (parsed && …)`라는 잘못된 묶기는 `identical: true`
        // 행에서만 잡힌다. 2(identical) × 3(실패 outcome) × 9(category) = 54행.
        //
        // **멤버십은 도출하고 행 수는 리터럴로 둔다 — 둘은 서로 다른 것을 지킨다.**
        //   - 도출(`allCases.filter { $0 != .ok }`)이 지키는 것은 **커버리지**다. 리터럴 목록은
        //     자라지 않으므로 다섯 번째 실패 케이스가 추가되면 그 케이스가 이 축을 **한 번도
        //     통과하지 않은 채** 초록이 된다(실측: 리터럴 상태에서 5번째 케이스 fail-open 변이가
        //     탐지 0). 맨 `allCases`로 두면 반대 방향으로 틀린다 — `.ok`가 비-진행 단언 루프에
        //     끌려 들어가 계약 위반이 아닌 실패를 낸다. `filter`가 두 실패 모드를 동시에 피한다.
        //   - 리터럴 행 수가 지키는 것은 **공허하지 않음**이다. 행 수를 목록에서 계산하면 좌우변이
        //     같은 출처라 정의상 실패할 수 없다 — 도출식을 빈 목록으로 사보타주해도 계산형은
        //     통과하고 리터럴만 발화하는 것이 실측됐다.
        let failureOutcomes = RoundTripReport.ParseOutcome.allCases.filter { $0 != .ok }
        var axis3Rows = 0
        for identical in [true, false] {
            for outcome in failureOutcomes {
                for category in allCategories {
                    let stopped = RoundTripReport(
                        identical: identical, outcome: outcome, firstDivergenceOffset: BytePosition(0),
                        category: category, divergences: []
                    )
                    #expect(!stopped.isProceedCosmetic,
                            "실패 outcome인데 진행: identical=\(identical) \(outcome) \(category)")
                    axis3Rows += 1
                }
            }
        }
        #expect(axis3Rows == 54, "축 3이 54행을 돌지 않음: \(axis3Rows)")
    }
}
