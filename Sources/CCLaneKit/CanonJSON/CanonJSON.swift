import Foundation

/// 순서 보존·바이트 충실 JSON 코덱. `.claude.json`과 키체인 블롭은 이 도어를 통해
/// `JSONValue`와 바이트를 오간다.
///
/// `JSONValue`는 의도적으로 `Codable`이 아니다. 타입이 주는 **실제** 보증은
/// "`JSONEncoder`/`JSONDecoder`로 `JSONValue`를 실수로 직렬화·역직렬화하는 코드는 컴파일되지
/// 않는다"이며, "자격증명 파일을 만지는 모든 코드가 이 코덱을 통과한다"는 더 강한 보증은
/// 아니다 — 호출자는 여전히 `Data`를 직접 다루거나 다른 JSON 스택을 쓸 수 있고, 그 규율은
/// 타입이 아니라 리뷰·컨벤션의 몫이다.
enum CanonJSON {
    // MARK: - Parse

    /// 바이트를 `JSONValue`로 파싱한다.
    ///
    /// **입력 신뢰 가정**: 이 파서는 로컬에서 우리가 읽는 파일(자기 소유 `.claude.json`·키체인
    /// 블롭)을 대상으로 하며, 입력 크기·중첩 폭에 자체 상한을 두지 않는다. 자체 상한이 있는 축은
    /// **중첩 깊이 하나**이고 그 값은 **48**이다 — 깊이 49 이상의 문서는 구조적으로 유효해도
    /// `JSONParseError.Reason.depthLimitExceeded`로 거부되며, 라운드트립 리포트에서는
    /// ``RoundTripReport/ParseOutcome/inputRejectedByLimit``으로 나온다. 값이 공개면에 적혀 있어야
    /// 그 케이스가 가리키는 "한도"를 호출자가 해석할 수 있으므로 여기 명시한다(선언 자체는
    /// `JSONParser`의 `maxDepth`이며 깊이 경계 테스트가 48/49를 고정한다).
    ///
    /// 또 raw 리프를 소유 복사본으로 보관하므로 상주 메모리가 입력 대비 증폭된다. 아래 수치는
    /// **peak resident / 입력 바이트**이며(live 힙 대역이 아니라 peak이다 — 한도를 정하는 데
    /// 쓰이는 값은 무엇을 재는지 밝혀야 한다), fresh 프로세스에서 읽기+파스만 수행해 측정했다:
    ///
    /// - 밀집 1바이트 숫자 배열 `[1,1,1,…]` — **73.8배**(live 62.4배)
    /// - 짧은 키 + 짧은 값 객체 — **23.9배**
    /// - 문자열 값 40바이트 — **7.9배**. 값이 길수록 낮아진다(2바이트 30.7배 · 8바이트 15.0배 ·
    ///   80바이트 6.2배) — 문자열은 raw 토큰과 디코드 문자열을 이중 보관하므로 고정 오버헤드가
    ///   값 길이에 상대적으로 희석되기 때문이다.
    /// - 발산 경로(`roundTripCheck`가 재방출까지 하는 경우)는 형태와 무관하게 **약 2배**를 더한다.
    ///
    /// 위 배수들은 형태별 측정이며 **모든 입력을 덮는 단일 최악값으로 읽지 말 것** — 배수는
    /// 입력 크기에 의존하고, 픽스처가 명시되지 않은 단일 수치는 재현되지 않는다.
    ///
    /// 따라서 **향후 신뢰할 수 없는 입력(원격 응답·타 프로세스 산출물 등)을 이 파서에 먹이려면
    /// 파싱 전에 read 경계에서 크기를 제한해야 한다** — 파서 자신은 그 방어를 하지 않는다.
    static func parse(_ bytes: [UInt8]) throws(JSONParseError) -> JSONValue {
        try JSONParser.parse(bytes)
    }

    /// 바이트를 `JSONValue`로 파싱한다. 입력 신뢰 가정은 `parse(_:[UInt8])` 참조.
    static func parse(_ data: Data) throws(JSONParseError) -> JSONValue {
        try JSONParser.parse(Array(data))
    }

    // MARK: - Encode

    static func encode(_ value: JSONValue, _ mode: EmitMode) -> [UInt8] {
        JSONEmitter.encode(value, mode)
    }

    static func encodeToData(_ value: JSONValue, _ mode: EmitMode) -> Data {
        Data(JSONEmitter.encode(value, mode))
    }

    // MARK: - Round-trip check

    /// `encodeToData(parse(original), mode)`가 `original`과 바이트로 같은지 검사한다. 유일한
    /// 공개 드리프트 도어.
    ///
    /// **진행 판정은 ``RoundTripReport/isProceedCosmetic`` 하나뿐이다.** 호출자는 조건을 산문에서
    /// 재구현하지 말고 그 프로퍼티를 쓴다 — 이 문서를 포함해 어떤 산문도 판정의 사본이 아니다.
    ///
    /// 그 밖은 전부 **중단/경보**다:
    /// - `outcome != .ok` — 입력이 파스되지 않았거나(`.inputParseFailure`), 이 파서의 한도에
    ///   걸렸거나(`.inputRejectedByLimit`), 재방출이 되파싱되지 않았다(`.reemitParseFailure`,
    ///   내부 불변식 위반).
    /// - 나머지 category — 라운드트립이 값 있는 바이트를 바꿨다는 뜻이다(키 드롭·중복 키 붕괴,
    ///   null 드리프트, 값 변경, 설명되지 않은 non-whitespace 잔차).
    ///
    /// **판정의 적용 범위**: 이 판정은 `encodeToData(parse(original), mode)` — **수정되지 않은
    /// 항등 왕복** — 위에서만 계산된다. `parse` → 수정 → `encodeToData` → write 경로에서 실제로
    /// 쓰이는 바이트로는 **확장되지 않는다**. 즉 이 리포트가 진행이라고 말하는 것은 "이 코덱이
    /// 이 입력을 손실 없이 왕복시킨다"이지 "당신이 곧 쓸 바이트가 안전하다"가 아니다.
    ///
    /// **잘린 파일**: 크래시나 부분 쓰기로 잘린 자격증명 파일은 `.inputParseFailure`로 오고, 그때
    /// `firstDivergenceOffset`이 파일 끝을 가리킬 수 있다. `count`에 도달하는 파스 에러 이유는
    /// `.unexpectedEnd`와 `.invalidNumber` 둘이다(예: `1e`). 한도 거부는 그 부류가 **아니며**
    /// 별도 케이스로 나온다 — 구별이 필요한 이유는 `.inputRejectedByLimit` 문서에 있다.
    static func roundTripCheck(_ original: Data, _ mode: EmitMode) -> RoundTripReport {
        let tree: JSONValue
        do {
            tree = try parse(original)
        } catch {
            return inputParseFailureReport(error)
        }
        // 이미 파싱한 트리를 그대로 넘긴다 — 발산 경로에서 같은 바이트를 두 번 파스하지 않는다.
        return compare(original, tree, encodeToData(tree, mode))
    }

    /// 파스 실패를 리포트로 매핑하는 **유일한 조립 지점**.
    ///
    /// outcome을 파라미터로 받지 **않고 자기 안에서** `reason`을 판정하는 것이 이 헬퍼의 요점이다.
    /// 파라미터로 받으면 판정이 호출자 두 곳(`roundTripCheck`의 입력 파스, `compare`의 expected
    /// 파스)에 사본으로 남아 한쪽만 한도 매핑을 갖는 갈림이 재발할 수 있다. 자기 안에서 판정하면
    /// 두 생산자가 **구조적으로** 같은 outcome과 같은 의미의 오프셋을 싣는다.
    ///
    /// `.inputParseFailure`와 `.inputRejectedByLimit`을 만드는 지점은 이 함수 하나뿐이다.
    private static func inputParseFailureReport(_ error: JSONParseError) -> RoundTripReport {
        RoundTripReport(
            identical: false,
            outcome: error.reason == .depthLimitExceeded ? .inputRejectedByLimit : .inputParseFailure,
            firstDivergenceOffset: BytePosition(error.byteOffset),
            category: .none,
            divergences: []
        )
    }

    /// 두 바이트 스트림을 비교한다. 절차:
    /// 1. **expected를 파스한다.** 실패하면 입력 실패 리포트이며 여기서 끝난다.
    /// 2. **actual을 파스한다.** 실패하면 `.reemitParseFailure`다.
    /// 3. 바이트 단위 비교로 `identical`·첫 불일치 오프셋을 얻는다. 같으면 `.ok`.
    /// 4. 다르면 두 트리를 **병렬 워크**하여 `keyPath`와 의미론적 category를 채운다.
    /// 5. 워크가 divergence를 하나도 못 내면(트리 동일, 바이트 상이) **string-aware 잔차 스캔**으로
    ///    차이가 무의미 whitespace뿐인지 증명한다 — 맞으면 `.structuralWhitespace`(진행),
    ///    아니면 `.byteResidue`(중단). 중복 키 붕괴가 이 경로로 잡힌다.
    ///
    /// **파스가 바이트 비교보다 앞이라는 것이 계약이다.** 예전에는 바이트 동일이면 어느 쪽도
    /// 파싱하지 않고 `.ok`를 하드코딩해 즉시 반환했고, `parsed`가 `outcome == .ok`이므로 그
    /// 하드코딩된 `.ok`가 곧바로 진행 판정으로 전파됐다 — 파스 불가능한 `x`에 대해
    /// `compare(x, x)`가 진행을 냈다. 공개 `roundTripCheck` 경로는 앞서 원본을 파스하므로 그
    /// 자리에 닿지 않았지만, 이 함수가 모듈에 열려 있어 새 호출자가 생기는 순간 닿는다.
    ///
    /// 그래서 `.ok`의 문서 진술("입력과 재방출이 **모두** 파스됐다")을 도출이 아니라 **구조로**
    /// 참이 되게 한다. 바이트가 같으면 actual의 파스 가능성을 expected에서 연역할 수도 있지만,
    /// 그 연역은 문서를 읽는 사람에게 보이지 않고 나중에 조건이 하나 바뀌면 조용히 무너진다.
    ///
    /// 공개 아님 — 구현 세부.
    static func compare(_ expected: Data, _ actual: Data) -> RoundTripReport {
        let expectedTree: JSONValue
        do {
            expectedTree = try parse(expected)
        } catch {
            // 이 catch는 죽은 코드가 아니다 — `compare`에 파스 불가한 expected를 직접 넣는
            // 계약 테스트가 이 분기를 점유하고 있으며, 그 테스트가 확인하는 것은
            // `.inputParseFailure`의 두 생산자가 같은 의미의 오프셋을 싣는다는 것이다.
            // 조립은 `inputParseFailureReport` 한 곳에서 하므로 그 동일성이 구조적이다.
            return inputParseFailureReport(error)
        }
        return compare(expected, expectedTree, actual)
    }

    /// 이미 파싱한 expected 트리를 받는 오버로드.
    ///
    /// **`private`으로 둔다.** 전제 `expectedTree == parse(expected)`는 미검사이며, `internal`이면
    /// 그 미검사 전제가 모듈 전체로 퍼진다. `compare(Data, Data)`는 이 함수에 **위임**한다 —
    /// 분류기 사본이 하나뿐이라 분류 로직의 변이가 숨을 곳이 없다.
    private static func compare(
        _ expected: Data, _ expectedTree: JSONValue, _ actual: Data
    ) -> RoundTripReport {
        // actual쪽은 **`firstOffset`을 유지한다** — 비대칭이라 이유를 남긴다. actual의 파스-에러
        // 오프셋은 호출자가 들고 있지도 않은 재방출 버퍼를 가리켜 쓸 수 없고, 입력 기준으로 남는
        // 유일한 앵커가 첫 바이트 불일치 오프셋이다.
        guard let actualTree = try? parse(actual) else {
            // 우리 에미터 출력이 되파싱되지 않음 = 내부 불변식 위반. 중단 신호는 category가 아니라
            // `outcome != .ok`이므로 category는 `.none`으로 둔다.
            return RoundTripReport(
                identical: false, outcome: .reemitParseFailure,
                firstDivergenceOffset: firstByteDivergence(expected, actual).map(BytePosition.init),
                category: .none, divergences: []
            )
        }
        guard let firstOffset = firstByteDivergence(expected, actual) else {
            return RoundTripReport(
                identical: true, outcome: .ok, firstDivergenceOffset: nil,
                category: .none, divergences: []
            )
        }
        var divergences: [RoundTripReport.Divergence] = []
        walk(expectedTree, actualTree, path: [], into: &divergences)
        if divergences.isEmpty {
            // 트리는 동일한데 바이트가 다르다. 잔차가 문자열 토큰 밖 whitespace뿐이면 증명적
            // cosmetic이고, 그 밖이면 설명되지 않은 바이트 드리프트다 — 후자를 cosmetic으로
            // 흘려보내지 않는다.
            //
            // 중복 키 붕괴가 오늘 관측되는 원인이지만 **유일한 원인이라고 단정하지 않는다**. 이
            // 분기가 잡는 것은 원인이 아니라 "트리 동일 + non-whitespace 잔차"라는 조건 자체이며,
            // 그 불변식 강제가 원인 열거보다 강한 것이 이 설계의 요점이다.
            //
            // 여기서 나오는 divergence는 **항상 빈 키 경로**로 방출된다. 트리 워크가 키를 이름으로만
            // 비교하고 raw 토큰은 보지 않아, 키 철자 드리프트는 워크에 보이지 않고 로케이터 없는
            // 잔차로만 드러나기 때문이다 — 즉 이 category는 "어느 키인가"를 제공할 수 없다.
            //
            // 이 블록은 목록이 비어 있을 때만 실행되므로 여기서 append되는 `.structuralWhitespace`·
            // `.byteResidue`는 **항상 목록의 유일한 원소**다. 그래서 이 둘은 다른 category와 결코
            // 공기하지 않고, 헤드라인 선택에서 순위가 참조될 일도 없다.
            let residueMatches =
                stripInsignificantWhitespace(expected) == stripInsignificantWhitespace(actual)
            divergences.append(.init(
                keyPath: [], category: residueMatches ? .structuralWhitespace : .byteResidue
            ))
        }
        // 헤드라인은 **캡 이전 전체 목록**의 최대 심각도다 — DFS 첫 항목을 쓰면 앞선 경미한
        // divergence가 뒤의 심각한 것을 가린다.
        //
        // 동률(`.escape`와 `.numberFormat`은 같은 순위)에서 `max(by:)`는 **먼저 닿은 쪽**, 즉 DFS
        // 순서상 앞선 divergence를 반환한다. 결정적이지만 계약으로 약속한 바는 아니다.
        //
        // 폴백 팔은 **죽은 코드**다 — 바로 위 `if divergences.isEmpty` 블록이 목록을 비워두지
        // 않기 때문이다. 그래도 `.none`이 아니라 `.byteResidue`를 쓴다: `.none`은 진행 집합
        // 방향이라, 향후 누가 그 블록을 고쳐 목록이 빌 수 있게 만들면 조용히 진행으로 새어 나간다.
        let headline = divergences.map(\.category).max {
            severityRank($0) < severityRank($1)
        } ?? .byteResidue
        return RoundTripReport(
            identical: false, outcome: .ok, firstDivergenceOffset: BytePosition(firstOffset),
            category: headline, divergences: capped(divergences, headline: headline)
        )
    }

    /// 로케이터 목록을 `divergenceCap`개로 자르되 **헤드라인 범주의 인스턴스가 살아남도록** 한다.
    ///
    /// 예전에는 헤드라인을 캡 이전 전체 목록에서 고른 뒤 목록만 `prefix(cap)`으로 잘라, 헤드라인이
    /// 인덱스 `cap` 이후에 처음 나오면 **목록에 존재하지 않는 심각도를 지목**했다. 운영자가 목록을
    /// 훑어도 그 심각도가 어느 키에서 났는지 알 항목이 하나도 없었다.
    ///
    /// **예약은 필요할 때만 발화한다.** 헤드라인 첫 발생 인덱스 `k`가 `cap` 미만이면 그냥
    /// `prefix(cap)`이며 그 안에 이미 들어 있다. `k >= cap`일 때만 앞 `cap - 1`개에 앵커를 **꼬리로**
    /// 덧붙여 보존 집합을 `{0…cap-2} ∪ {k}`로 만든다. 앵커의 DFS 인덱스가 보존 집합의 최대이므로
    /// **DFS 순서는 보존되고 연속성만 깨진다** — 연속성은 의도적으로 고정하지 않는다. 연속성을
    /// 고정하면 이 함수가 고치려는 버그를 고정하게 된다.
    ///
    /// 헤드라인 범주 인스턴스가 여럿이면 `firstIndex(where:)`로 DFS 첫 번째를 앵커로 쓴다.
    /// `firstDivergenceOffset`은 이 함수와 무관하게 캡 밖의 권위 있는 바이트 앵커로 남는다.
    private static func capped(
        _ divergences: [RoundTripReport.Divergence],
        headline: RoundTripReport.DivergenceCategory
    ) -> [RoundTripReport.Divergence] {
        guard divergences.count > divergenceCap else { return divergences }
        guard let anchor = divergences.firstIndex(where: { $0.category == headline }),
              anchor >= divergenceCap
        else {
            return Array(divergences.prefix(divergenceCap))
        }
        return Array(divergences.prefix(divergenceCap - 1)) + [divergences[anchor]]
    }

    /// 로케이터 목록의 상한. 값 자체는 계약이 아니라 예산이며, 계약은
    /// ``RoundTripReport/divergences``에 적힌 헤드라인 포함 관계다.
    static let divergenceCap = 32

    /// 헤드라인 선택용 심각도 순위(클수록 심각). 값·데이터 손상 > 구조 드리프트 > 리프 바이트
    /// 드리프트 > 순수 구조 신호 > cosmetic.
    ///
    /// `.escape`/`.numberFormat`이 `.length`·`.keyOrder`보다 위인 이유: 이 둘의 발화 조건은 raw
    /// 토큰 바이트 비교 **또는** 디코드 값 비교라서 `"alice"→"bob"`·`1→2` 같은 진짜 스칼라 값
    /// 변경에도 발화한다. 즉 "철자만 다름"이 아니라 "리프 바이트가 다름"이며 자격증명 값 손상을
    /// 실어 나를 수 있으므로, 순수 구조 신호(배열 개수·키 순서)보다 심각하다.
    ///
    /// `.absentNullDrift`가 `.valueMismatch`보다 위인 이유: **"키의 존재 자체를 바꾼다"가 가름의
    /// 근거가 아니다** — `.valueMismatch`도 드롭·추가된 non-null 키를 덮으므로 그 성질을 공유한다.
    /// 실제로 가르는 것은 **null이 관여했는가**다. null과 부재를 뭉개는 실수는 이 코드베이스의
    /// 시그니처 위험이고(그래서 `Slot`과 `setNull`이 존재한다), 그 부류의 드리프트는 값 하나가
    /// 바뀐 것보다 먼저 사람이 봐야 한다. 둘이 공기하면 헤드라인은 null 드리프트 쪽이다.
    ///
    /// `.byteResidue`·`.structuralWhitespace`·`.none`의 순위는 **참조되지 않는다**. 앞 둘은 잔차
    /// 스캔 블록에서만 append되어 항상 목록의 유일한 원소이고, `.none`은 어떤 append 지점에서도
    /// 생산되지 않는다 — 즉 다른 category와 결코 공기하지 않는다. 이것은 완전성 증명이지 커버리지
    /// 공백이 아니다.
    private static func severityRank(_ category: RoundTripReport.DivergenceCategory) -> Int {
        switch category {
        case .absentNullDrift: return 8
        case .valueMismatch: return 7
        case .byteResidue: return 6
        case .escape, .numberFormat: return 5
        case .length: return 4
        case .keyOrder: return 3
        case .structuralWhitespace: return 2
        case .none: return 1
        }
    }

    /// 무의미한 whitespace를 **문자열 토큰 밖에서만** 제거한다. 어느 바이트가 무의미한지는 파서와
    /// **공유하는 `isInsignificantWhitespace`**가 정한다 — 두 집합이 갈리면 아래 증명이 무너지므로
    /// 판단 지점을 하나로 둔다. 문자열 안의 공백·따옴표·이스케이프 시퀀스는 그대로 보존한다.
    ///
    /// 두 유효 JSON 스트림 `x`·`y`에 대해 `S(x) == S(y)` ⟺ 둘의 차이가 무의미 whitespace뿐이므로,
    /// `compare`가 "트리는 같은데 바이트가 다르다"를 cosmetic으로 부를 자격이 있는지 증명하는 데 쓴다.
    ///
    /// **테스트가 이 함수를 직접 부르는 이유**: `compare` 경유로는 문자열 경계 처리의 오류를 시험할
    /// 수 없다. 그 잔차 블록에 도달하는 입력은 트리가 동일한데, 트리가 동일하면 문자열 값도 같고
    /// 따라서 문자열 **안**의 whitespace도 양쪽이 같다 — 그러면 naive strip과 string-aware strip이
    /// 같은 결과를 내므로 두 형태를 가르는 입력이 그 분기에 존재하지 않는다. 즉 직접 호출은
    /// "새어 나가는 드리프트를 막는 것"이 아니라 **이 함수가 진술한 계약 자체를 고정하는 것**이며,
    /// 그 구별을 적어 두지 않으면 다음 독자가 없는 인과를 근거로 이 결정을 되돌린다.
    static func stripInsignificantWhitespace(_ data: Data) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(data.count)
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                out.append(byte)
                if escaped {
                    escaped = false
                } else if byte == 0x5C {     // 백슬래시 — 다음 바이트는 이스케이프된 것
                    escaped = true
                } else if byte == 0x22 {     // 이스케이프되지 않은 따옴표 — 문자열 종료
                    inString = false
                }
            } else if byte == 0x22 {         // 문자열 시작
                inString = true
                out.append(byte)
            } else if !isInsignificantWhitespace(byte) {
                out.append(byte)
            }
        }
        return out
    }

    // MARK: - Divergence tree walk (cold path)

    /// 첫 바이트 불일치 위치. 없으면 `nil`, 길이가 다르면 짧은 쪽의 길이.
    ///
    /// **`Data`를 배열로 전량 복사하지 않는다.** 복사는 두 입력 크기의 합만큼 메모리를 더 쓰는데
    /// 이 함수가 하는 일은 순차 읽기뿐이다. 대신 **`startIndex`를 더해 첨자 접근한다** — 순진한
    /// `a[i]`는 `startIndex`가 0이 아닌 `Data` 슬라이스에서 트랩하고, `zip` 클로저로 옮기면
    /// 어노테이션 없이는 첨자 오버로드가 모호해 컴파일되지 않는다.
    private static func firstByteDivergence(_ a: Data, _ b: Data) -> Int? {
        let aBase = a.startIndex
        let bBase = b.startIndex
        let n = min(a.count, b.count)
        var i = 0
        while i < n {
            if a[aBase + i] != b[bBase + i] { return i }
            i += 1
        }
        return a.count == b.count ? nil : n
    }

    private static func walk(
        _ expected: JSONValue, _ actual: JSONValue,
        path: [RoundTripReport.PathComponent],
        into divergences: inout [RoundTripReport.Divergence]
    ) {
        switch (expected, actual) {
        case (.object(let e), .object(let a)):
            walkObject(e, a, path: path, into: &divergences)
        case (.array(let e), .array(let a)):
            walkArray(e, a, path: path, into: &divergences)
        case (.string(let e), .string(let a)):
            if (e.rawTokenBytes ?? []) != (a.rawTokenBytes ?? []) || e.value != a.value {
                divergences.append(.init(keyPath: path, category: .escape))
            }
        case (.number(let e), .number(let a)):
            if (e.rawTokenBytes ?? []) != (a.rawTokenBytes ?? []) || e.mintedInt64 != a.mintedInt64 {
                divergences.append(.init(keyPath: path, category: .numberFormat))
            }
        case (.bool(let e), .bool(let a)):
            if e != a { divergences.append(.init(keyPath: path, category: .valueMismatch)) }
        case (.null, .null):
            break
        default:
            // 타입 불일치 — 한쪽이 null이면 null↔값 드리프트, 아니면 값 수준 타입 변경.
            if isNull(expected) || isNull(actual) {
                divergences.append(.init(keyPath: path, category: .absentNullDrift))
            } else {
                divergences.append(.init(keyPath: path, category: .valueMismatch))
            }
        }
    }

    private static func walkObject(
        _ expected: JSONObject, _ actual: JSONObject,
        path: [RoundTripReport.PathComponent],
        into divergences: inout [RoundTripReport.Divergence]
    ) {
        // `.keyOrder`는 **동일 키 집합·다른 순서**일 때만 발화한다. 멤버십 자체가 바뀐 경우
        // (키 드롭/추가)는 아래 per-key 핸들러가 `.absentNullDrift`/`.valueMismatch`로 분류하며,
        // 여기서 `.keyOrder`까지 얹으면 드롭된 null이 순서 문제로 오라벨된다.
        // 두 절 모두 순수 함수라 순서 교환은 의미를 보존한다. 싼 배열 비교를 앞에 두어 대부분의
        // 경우 `Set` 구성 자체를 건너뛴다 — 성능 수정이 아니라 무위험 정리다(발산 경로 전체에서
        // 이득은 1~3% 수준이며, `keys`는 호출마다 배열을 새로 만든다).
        let expectedKeys = expected.keys
        let actualKeys = actual.keys
        if expectedKeys != actualKeys, Set(expectedKeys) == Set(actualKeys) {
            divergences.append(.init(keyPath: path, category: .keyOrder))
        }
        for entry in expected.entries {
            let childPath = path + [.key(entry.key.name)]
            switch actual.get(entry.key.name) {
            case .present(let actualValue):
                walk(entry.value, actualValue, path: childPath, into: &divergences)
            case .absent:
                divergences.append(.init(
                    keyPath: childPath,
                    category: isNull(entry.value) ? .absentNullDrift : .valueMismatch
                ))
            }
        }
        for entry in actual.entries where !expected.contains(entry.key.name) {
            let childPath = path + [.key(entry.key.name)]
            divergences.append(.init(
                keyPath: childPath,
                category: isNull(entry.value) ? .absentNullDrift : .valueMismatch
            ))
        }
    }

    private static func walkArray(
        _ expected: [JSONValue], _ actual: [JSONValue],
        path: [RoundTripReport.PathComponent],
        into divergences: inout [RoundTripReport.Divergence]
    ) {
        if expected.count != actual.count {
            divergences.append(.init(keyPath: path, category: .length))
        }
        for i in 0..<min(expected.count, actual.count) {
            walk(expected[i], actual[i], path: path + [.index(i)], into: &divergences)
        }
    }

    private static func isNull(_ value: JSONValue) -> Bool {
        if case .null = value { return true }
        return false
    }
}

// MARK: - BytePosition

/// `RoundTripReport.firstDivergenceOffset`이 싣는 바이트 **위치**. 정수가 아니라 명목 타입인
/// 이유는 이 값이 인덱스가 아니라 `0...buffer.count`의 위치이고, 정수로 두면 호출자가 경계 확인
/// 없이 버퍼에 첨자 접근하는 것을 막을 것이 아무것도 없기 때문이다.
///
/// **적합성은 `Equatable`·`Sendable`로 고정한다.** `ExpressibleByIntegerLiteral`을 더하면 기존
/// `?? -1` 관용구가 조용히 `BytePosition(-1)`을 구성하게 되고, `Comparable`까지 더해야 사라지는
/// 비교 지점들은 이 래퍼가 애초에 깨뜨리려던 것이다 — 편의를 사면 래퍼가 산 것을 두 겹으로 판다.
///
/// **범위 `0...buffer.count`는 생산자가 지키는 계약이지 이 타입이 강제하는 불변식이 아니다.**
/// 아래 접속자들은 그 계약을 신뢰하지 않는다 — 스스로 경계를 확인해, 계약이 깨진 오프셋에 대해서도
/// 트랩하지 않고 `nil`·빈 `Data`를 낸다.
struct BytePosition: Equatable, Sendable {
    let byteOffset: Int

    /// 레이블 없는 명시적 이니셜라이저. **이 선언이 memberwise 합성을 억제한다** — 억제하지 않으면
    /// `BytePosition(byteOffset:)`이라는 두 번째 구성 경로가 생겨 표면이 둘이 된다.
    init(_ byteOffset: Int) { self.byteOffset = byteOffset }

    /// 이 위치의 바이트. **끝점에서는 `nil`이다** — 끝점은 마지막 바이트 뒤의 위치라 읽을 바이트가
    /// 없다. 범위 밖 오프셋에서도 트랩하지 않고 `nil`이다.
    ///
    /// **`startIndex`를 더해 읽는다.** 순진한 `buffer[byteOffset]`은 두 가지 오류 모드를 갖는데,
    /// 그중 나쁜 쪽은 트랩이 아니라 **무음**이다 — `startIndex`가 0이 아닌 슬라이스에서
    /// `byteOffset >= startIndex`면 트랩 없이 **틀린 바이트를 조용히 반환**하고, `< startIndex`
    /// 에서만 트랩한다. 무음 모드는 non-nil만 단언하는 테스트를 통과하므로 더 오래 산다.
    func divergenceByte(in buffer: Data) -> UInt8? {
        guard byteOffset >= 0, byteOffset < buffer.count else { return nil }
        return buffer[buffer.startIndex + byteOffset]
    }

    /// 이 위치 주변의 바이트 창과 **그 창 안에서의 오프셋**.
    ///
    /// 창만 돌려주면 운영자가 창을 받고도 어느 지점이 문제인지 다시 계산해야 하고, 나중에 반환형을
    /// 고치는 것은 substitutive라 breaking이 된다 — 그래서 처음부터 둘을 함께 돌려준다.
    ///
    /// 양 끝에서 창은 클램프되며 `offsetInWindow`가 그 사실을 반영한다. 왼쪽이 잘리면 값이 `radius`
    /// 보다 작아지고, 끝점에서는 창이 왼쪽 문맥만 담으므로 값이 `window.count`와 같아진다 —
    /// 잘린 자격증명 파일에서 유용한 것은 잘린 자리의 바이트가 아니라 **잘리기 직전의 문맥**이다.
    ///
    /// 버퍼가 비었거나 오프셋이 계약 밖이어도 트랩하지 않는다.
    func divergenceContext(in buffer: Data, radius: Int) -> (window: Data, offsetInWindow: Int) {
        let r = max(0, radius)
        let position = min(max(0, byteOffset), buffer.count)
        let lo = max(0, position - r)
        let hi = min(buffer.count, position + r + 1)
        guard lo < hi else { return (Data(), 0) }
        let base = buffer.startIndex
        return (Data(buffer[(base + lo)..<(base + hi)]), position - lo)
    }
}

// MARK: - RoundTripReport

/// 라운드트립 결과의 lean payload. 실제로 actionable한 것은 _어느 키가 어떤 종류로
/// 드리프트했나_(`keyPath` + `category`)이며, 이는 원본 재방출 바이트를 요구하지 않는다.
/// 바이트 상세가 드물게 필요하면 호출자가 이미 쥔 `original`에서 재도출한다.
struct RoundTripReport: Equatable, Sendable {
    /// 라운드트립 검사에서 파스가 어떻게 끝났는지.
    ///
    /// **`RoundTripReport`에 중첩한다.** 이 타입은 이 리포트의 한 필드가 취하는 값 집합이고 그
    /// 밖에서 독립적으로 쓰이지 않는다 — 중첩하면 그 소속이 이름에 드러나고 최상위 이름 공간에서
    /// 일반명 하나가 사라진다. **소비자 쪽 비용은 없다**: 중첩 타입은 바깥 타입 안에서 비한정으로
    /// 해석되고 implicit member 문법(`== .ok`, `switch`의 `case .ok`)도 그대로 컴파일된다.
    /// (예전 주석은 "중첩하면 모든 소비자 스위치가 `RoundTripReport.ParseOutcome.`을 써야 한다"고
    /// 적었는데 그것은 Swift 문법에 대해 거짓이라 삭제했다.)
    ///
    /// 적합성 목록도 동결 대상이다(추가는 가능하지만 제거는 breaking). `Equatable`은
    /// `RoundTripReport.parsed`가 `outcome == .ok`로 정의되므로 필요하고, `Sendable`은
    /// 암묵 적용되지 않으므로 명시하지 않으면 `RoundTripReport: Sendable`이 성립하지 않는다.
    ///
    /// **케이스는 생산 지점이 아니라 호출자가 취할 조치와 1:1이다.** 한 생산 지점이 두 케이스를
    /// 낼 수 있고(입력 파스 catch가 사유에 따라 둘로 갈린다) 한 케이스가 여러 지점에서 나올 수도
    /// 있다. `allCases`의 **순서는 계약 밖**이며 어떤 테스트도 순서를 단언하지 않는다.
    enum ParseOutcome: Equatable, Sendable, CaseIterable {
        /// 입력과 재방출이 **모두** 파스됐다. 바이트 동일 여부는 `identical`이 따로 말한다.
        ///
        /// 이 진술은 도출이 아니라 구조로 참이다 — `compare`가 바이트를 비교하기 **전에** 양쪽을
        /// 파스하며, 어느 쪽이든 실패하면 이 케이스에 도달하지 않는다.
        case ok
        /// 입력이 파스되지 않았다. 오프셋은 **파스-에러 오프셋**이다.
        ///
        /// **이것을 "손상"으로 번역하지 말 것.** 이 케이스로 합류하는 실패 사유는 아홉이며 그중
        /// 상당수는 손상이 아니라 이 파서가 RFC 8259에 엄격해서 거부하는 것이다 — 선행 BOM, 짝
        /// 없는 서로게이트, `NaN`/`Infinity`, 후행 잡음이 전부 여기로 온다. 특히 **BOM이 붙은
        /// 파일에서 오프셋 0은 파일이 깨진 자리가 아니라 BOM이 시작하는 자리다.**
        ///
        /// 정책으로 거부한 것 중 유일하게 자기 케이스를 갖는 것은 깊이 한도이며
        /// `.inputRejectedByLimit`으로 간다. 나머지가 여기 남는 이유는 그 사유들이 손상 입력과
        /// 같은 `Reason`으로 도착해 코드가 가를 수 없기 때문이다.
        case inputParseFailure
        /// 입력이 **구조적으로 유효한데** 이 파서의 한도에 걸려 거부됐다. 오프셋은 한도를 넘는
        /// 중첩이 시작된 자리다.
        ///
        /// 오늘 이 케이스를 내는 한도는 중첩 깊이 하나이며 값은 `CanonJSON.parse` 문서에 있다.
        /// `.inputParseFailure`와 갈라 두는 이유는 **호출자의 조치가 다르기** 때문이다 — 손상
        /// 파일은 복구·재획득 대상이지만 한도 거부는 입력이 멀쩡하고 우리 정책이 좁은 것이라
        /// 한도를 재검토할 대상이다. 갈라 두기 전에는 유효한 49중첩 문서와 잘린 파일이
        /// `outcome`·`category`·`identical`·`divergences`에서 전부 같고 정수 오프셋 하나만 달랐다.
        case inputRejectedByLimit
        /// 우리 에미터의 재방출이 되파싱되지 않았다 = 내부 불변식 위반. 오프셋은 **첫 바이트 불일치**다
        /// (actual의 파스-에러 오프셋은 호출자가 갖고 있지 않은 버퍼를 가리켜 쓸 수 없다).
        case reemitParseFailure
    }

    /// `encodeToData(parse(original), mode) == original`, 바이트 단위.
    let identical: Bool
    /// 파스가 어떻게 끝났는지. 네 상태를 구분하므로 소비자가 "입력 파일이 손상됐다"와 "우리가
    /// 정책으로 거부했다"와 "우리 에미터가 고장났다"를 갈라 볼 수 있다.
    let outcome: ParseOutcome
    /// `outcome == .ok`의 축약. `false`면 cosmetic이 아니다 — 호출자는 쓰기를 중단해야 한다.
    var parsed: Bool { outcome == .ok }
    /// `original` 기준 위치. 의미는 `outcome`에서 도출된다:
    ///
    /// | `outcome` | 의미 |
    /// | --- | --- |
    /// | `.ok` | 첫 바이트 불일치 위치 (`identical`이면 `nil`) |
    /// | `.inputParseFailure` | **파스-에러 오프셋** — 파서가 실패를 선언한 자리 |
    /// | `.inputRejectedByLimit` | **파스-에러 오프셋** — 한도를 넘는 중첩이 시작된 자리 |
    /// | `.reemitParseFailure` | 첫 바이트 불일치 위치 (재방출 버퍼의 파스-에러 위치가 아니다 — 호출자가 그 버퍼를 갖고 있지 않다) |
    ///
    /// **파스-에러 오프셋을 "입력이 깨진 자리"로 읽지 말 것.** 토큰 수준 실패에서 이 값은 실패한
    /// 바이트가 아니라 **토큰이 시작한 자리**를 가리킨다 — 미종결 문자열이면 여는 따옴표,
    /// 잘못된 이스케이프면 백슬래시다. 한도 거부에서는 그 자리의 바이트가 완전히 정상인
    /// `{`이거나 `[`이다.
    ///
    /// **범위는 `0...original.count`이며 인덱스가 아니라 위치다.** 이 경계는 행별이 아니라 필드
    /// 전체에 대한 것이다 — 행마다 다르게 적으면 "흔한 성공 경로인 `.ok` 행은 바로 첨자 접근해도
    /// 안전하다"는 정확히 틀린 추론을 부르는데, 실제로 `.ok` 행은 실패 분기들과 **같은 바인딩**을
    /// 공유한다.
    ///
    /// 끝점(`count`)은 이론적 상한이 아니라 실제로 닿는 값이다. 거기 도달하는 파스 에러 이유는
    /// `.unexpectedEnd`와 `.invalidNumber` 둘이며(예: `1e`), 이 부류의 입력 — 크래시나 부분
    /// 쓰기로 **잘린 자격증명 파일** — 이 바로 이 게이트가 잡으라고 존재하는 주 용도다.
    ///
    /// 버퍼를 이 값으로 직접 첨자 접근하지 말고 ``BytePosition/divergenceByte(in:)``·
    /// ``BytePosition/divergenceContext(in:radius:)``를 쓴다. 두 접속자는 경계를 스스로 확인한다.
    let firstDivergenceOffset: BytePosition?
    /// **캡 이전 전체 divergence 목록의 최대 심각도** category. `identical`(또는 `!parsed`)이면
    /// `.none`.
    let category: DivergenceCategory
    /// 위치 목록, `CanonJSON.divergenceCap`개 상한, DFS 순서(로케이터).
    ///
    /// **보증**: `outcome == .ok && !identical`이면 이 목록에 `category`와 같은 category를 가진
    /// 항목이 **적어도 하나** 있다. 즉 헤드라인이 지목하는 심각도는 언제나 이 목록에서 어느 키의
    /// 것인지 찾을 수 있다. 개수나 위치가 아니라 **포함 관계**로 진술하는 이유는, 캡 값이나 예약
    /// 규칙을 정당하게 바꾸는 변경이 이 보증을 위반할 수 없게 하기 위해서다.
    ///
    /// **연속성은 보증하지 않는다.** 캡이 걸리고 헤드라인이 캡 밖에서 처음 나오면 목록은 DFS
    /// 앞부분과 그 앵커의 합집합이라 인덱스가 연속하지 않는다. DFS **순서**는 보존된다.
    ///
    /// `firstDivergenceOffset`이 캡과 무관한 권위 있는 바이트 앵커이고, `category`가 캡과 무관한
    /// 권위 있는 심각도다.
    let divergences: [Divergence]

    /// 이 리포트가 "진행해도 되는 cosmetic 드리프트"인지. **계약을 산문이 아니라 코드로 고정한다
    /// — 진행 판정은 이 프로퍼티 하나뿐이며, 다른 어떤 파일도 조건을 재서술하지 않는다.**
    ///
    /// 진행은 `parsed`와 (`identical` 또는 `.structuralWhitespace`)의 **결합**이다. 하류가
    /// 자연스럽게 쓸 두 단축은 모두 틀리다:
    /// - `parsed`만 보면 `.byteResidue`(중복 키 붕괴 — 파스는 되지만 중단해야 함)를 놓친다.
    /// - `category`만 보면 **둘**을 놓친다: 파스 실패 분기(`.none`이면서 `outcome != .ok`), 그리고
    ///   `identical` 자체 — `.none`은 더 이상 바이트 동일을 함의하지 않는다.
    ///
    /// **`.none`을 판정 축에서 뺀 것이 이 술어가 하는 일이다.** 예전에는 `.none`이 진행 집합에
    /// 있어서, 진행이 "`.none`이면 바이트 동일"이라는 문서화되지 않은 불변식에 의존했다. 그
    /// 불변식을 강제하는 것은 아무것도 없었으므로 이제 `identical`을 직접 읽는다.
    var isProceedCosmetic: Bool {
        parsed && (identical || category == .structuralWhitespace)
    }

    struct Divergence: Equatable, Sendable {
        let keyPath: [PathComponent]
        let category: DivergenceCategory
    }

    enum PathComponent: Equatable, Sendable {
        case key(String)
        case index(Int)
    }

    /// 9-case 분류. **진행/중단 판정은 이 enum이 아니라 ``RoundTripReport/isProceedCosmetic``이
    /// 내린다** — category만으로는 판정할 수 없기 때문이다.
    ///
    /// 아래 8개 행에 붙은 화살표는 **도달 가능한 리포트에 한해** 정확하다. 도달 가능한 리포트에서
    /// non-`.none` category는 `identical: false`를 함의하기 때문이다(어떤 divergence append
    /// 지점도 `.none`을 내지 않고, `identical: true`는 `category: .none`을 하드코딩한 단 한 곳에서만
    /// 반환된다). 손으로 구성한 리포트에는 이 함의가 없으므로 화살표를 **구성 가능한 모든 리포트에
    /// 대한 약속으로 읽지 말 것** — 계약 테스트가 도달 불가 조합까지 순회하는 것은 술어의 *형태*를
    /// 고정하기 위해서이지 그 조합이 발생한다는 주장이 아니다.
    ///
    /// `.none`만 판정 열이 없는 이유는 그것이 **구조적으로 다른 네 상황**에서 생산되기 때문이다:
    /// 바이트 동일, 입력 파스 실패, 한도 거부, 재방출 재파스 실패.
    ///
    /// raw 보존 + 순서 보존 맵 아래에서도 **유효한 입력이 중단 category를 낼 수 있다** — 중복 키
    /// 문서는 원본과 재방출이 같은 맵으로 dedup되어 트리는 동일하지만 바이트가 달라지므로
    /// `.byteResidue`가 된다. 나머지 케이스는 회귀 로케이터로서, 디코드된 이스케이프·강제 변환된
    /// 숫자·드롭된 null·재정렬된 키가 언젠가 shipping되면 정확히 지목한다.
    enum DivergenceCategory: Equatable, Sendable, CaseIterable {
        /// 보고할 divergence 없음. 네 상황에서 생산된다 — 바이트 동일, 입력 파스 실패, 한도 거부,
        /// 재방출 재파스 실패. 판정은 ``RoundTripReport/isProceedCosmetic``이 내린다.
        case none
        case structuralWhitespace  // 트리 동일 + 잔차가 증명적 whitespace-only      → PROCEED
        /// **문자열 리프 값이 바뀌었을 수 있다**(예: `"alice"` → `"bob"`). raw 토큰 바이트 차이
        /// **또는** 디코드 값 차이에 발화하므로 철자 문제로 한정되지 않는다 → STOP
        case escape
        /// **숫자 리프 값이 바뀌었을 수 있다**(예: `1` → `2`). raw 토큰 바이트 차이 **또는** 디코드
        /// 값 차이에 발화하므로 포맷 문제로 한정되지 않는다 → STOP
        case numberFormat
        case absentNullDrift       // null↔present 드리프트                          → STOP
        case keyOrder              // 동일 키 집합·다른 순서                         → STOP
        case length                // 배열 원소 개수 불일치                          → STOP
        case byteResidue           // 트리 동일 + non-whitespace 잔차(중복 키 붕괴)  → STOP
        /// 값 수준 드리프트: bool 플립 · 비-null 타입 불일치 · 드롭/추가된 non-null 키 → STOP
        case valueMismatch
    }
}
