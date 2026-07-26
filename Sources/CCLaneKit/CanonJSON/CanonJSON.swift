import Foundation

/// 순서 보존·바이트 충실 JSON 코덱. `.claude.json`과 키체인 블롭은 이 도어를 통해
/// `JSONValue`와 바이트를 오간다.
///
/// `JSONValue`는 의도적으로 `Codable`이 아니다. 타입이 주는 **실제** 보증은
/// "`JSONEncoder`/`JSONDecoder`로 `JSONValue`를 실수로 직렬화·역직렬화하는 코드는 컴파일되지
/// 않는다"이며, "자격증명 파일을 만지는 모든 코드가 이 코덱을 통과한다"는 더 강한 보증은
/// 아니다 — 호출자는 여전히 `Data`를 직접 다루거나 다른 JSON 스택을 쓸 수 있고, 그 규율은
/// 타입이 아니라 리뷰·컨벤션의 몫이다.
public enum CanonJSON {
    // MARK: - Parse

    /// 바이트를 `JSONValue`로 파싱한다.
    ///
    /// **입력 신뢰 가정**: 이 파서는 로컬에서 우리가 읽는 파일(자기 소유 `.claude.json`·키체인
    /// 블롭)을 대상으로 하며, 입력 크기·중첩 폭에 자체 상한을 두지 않는다(깊이만 캡). 또 raw
    /// 리프를 소유 복사본으로 보관하므로 상주 메모리가 입력 대비 증폭된다 — 밀집 1바이트
    /// 숫자 배열에서 ~48배, 문자열 위주 문서에서 ~7배(문자열은 raw 토큰과 디코드 문자열을
    /// 이중 보관) 수준이 관측됐다.
    ///
    /// 따라서 **향후 신뢰할 수 없는 입력(원격 응답·타 프로세스 산출물 등)을 이 파서에 먹이려면
    /// 파싱 전에 read 경계에서 크기를 제한해야 한다** — 파서 자신은 그 방어를 하지 않는다.
    public static func parse(_ bytes: [UInt8]) throws(JSONParseError) -> JSONValue {
        try JSONParser.parse(bytes)
    }

    /// 바이트를 `JSONValue`로 파싱한다. 입력 신뢰 가정은 `parse(_:[UInt8])` 참조.
    public static func parse(_ data: Data) throws(JSONParseError) -> JSONValue {
        try JSONParser.parse(Array(data))
    }

    // MARK: - Encode

    public static func encode(_ value: JSONValue, _ mode: EmitMode) -> [UInt8] {
        JSONEmitter.encode(value, mode)
    }

    public static func encodeToData(_ value: JSONValue, _ mode: EmitMode) -> Data {
        Data(JSONEmitter.encode(value, mode))
    }

    // MARK: - Round-trip check

    /// `encodeToData(parse(original), mode)`가 `original`과 바이트로 같은지 검사한다. 유일한
    /// 공개 드리프트 도어.
    ///
    /// **진행 조건은 두 조건의 결합이다**: `parsed == true` **그리고**
    /// `category ∈ {.none, .structuralWhitespace}`. 이 결합이 곧 ``RoundTripReport/isProceedCosmetic``
    /// 이며, 호출자는 산문을 재구현하지 말고 그 프로퍼티를 쓴다.
    ///
    /// 그 밖은 전부 **중단/경보**다:
    /// - `parsed == false` — 원본 파스 실패 또는 재방출 재파스 실패(내부 불변식 위반).
    /// - 나머지 category — 라운드트립이 값 있는 바이트를 바꿨다는 뜻이다(키 드롭·중복 키 붕괴,
    ///   null 드리프트, 값 변경, 설명되지 않은 non-whitespace 잔차).
    public static func roundTripCheck(_ original: Data, _ mode: EmitMode) -> RoundTripReport {
        let tree: JSONValue
        do {
            tree = try parse(original)
        } catch {
            return RoundTripReport(
                identical: false,
                parsed: false,
                firstDivergenceOffset: error.byteOffset,
                category: .none,
                divergences: []
            )
        }
        return compare(original, encodeToData(tree, mode))
    }

    /// 두 바이트 스트림을 비교한다. 절차:
    /// 1. 바이트 단위 비교로 `identical`·첫 불일치 오프셋을 얻는다. 같으면 즉시 반환.
    /// 2. 다르면 **양쪽을 파스해 두 트리를 병렬 워크**하여 `keyPath`와 의미론적 category를 채운다.
    /// 3. 워크가 divergence를 하나도 못 내면(트리 동일, 바이트 상이) **string-aware 잔차 스캔**으로
    ///    차이가 무의미 whitespace뿐인지 증명한다 — 맞으면 `.structuralWhitespace`(진행),
    ///    아니면 `.byteResidue`(중단). 중복 키 붕괴가 이 경로로 잡힌다.
    ///
    /// 공개 아님 — 구현 세부.
    static func compare(_ expected: Data, _ actual: Data) -> RoundTripReport {
        guard let firstOffset = firstByteDivergence(expected, actual) else {
            return RoundTripReport(
                identical: true, parsed: true, firstDivergenceOffset: nil,
                category: .none, divergences: []
            )
        }
        guard let expectedTree = try? parse(expected), let actualTree = try? parse(actual) else {
            // 재파스 실패 = 내부 불변식 위반(우리 에미터 출력이 파스 불가). 중단 신호는 category가
            // 아니라 `parsed == false`이므로 category는 원본-파스-실패 분기와 같은 `.none`을 쓴다.
            return RoundTripReport(
                identical: false, parsed: false, firstDivergenceOffset: firstOffset,
                category: .none, divergences: []
            )
        }
        var divergences: [RoundTripReport.Divergence] = []
        walk(expectedTree, actualTree, path: [], into: &divergences)
        if divergences.isEmpty {
            // 트리는 동일한데 바이트가 다르다. 잔차가 문자열 토큰 밖 whitespace뿐이면 증명적
            // cosmetic이고, 그 밖이면(오늘은 중복 키 붕괴가 유일한 원인) 설명되지 않은 바이트
            // 드리프트다 — 후자를 cosmetic으로 흘려보내지 않는다.
            let residueMatches =
                stripInsignificantWhitespace(expected) == stripInsignificantWhitespace(actual)
            divergences.append(.init(
                keyPath: [], category: residueMatches ? .structuralWhitespace : .byteResidue
            ))
        }
        // 헤드라인은 **캡 이전 전체 목록**의 최대 심각도다 — DFS 첫 항목을 쓰면 앞선 경미한
        // divergence가 뒤의 심각한 것을 가리고, 캡 밖으로 밀린 심각한 항목이 사라진다.
        let headline = divergences.map(\.category).max {
            severityRank($0) < severityRank($1)
        } ?? .none
        let capped = Array(divergences.prefix(32))
        return RoundTripReport(
            identical: false, parsed: true, firstDivergenceOffset: firstOffset,
            category: headline, divergences: capped
        )
    }

    /// 헤드라인 선택용 심각도 순위(클수록 심각). 값·데이터 손상 > 구조 드리프트 > 리프 바이트
    /// 드리프트 > 순수 구조 신호 > cosmetic.
    ///
    /// `.escape`/`.numberFormat`이 `.length`·`.keyOrder`보다 위인 이유: 이 둘의 발화 조건은 raw
    /// 토큰 바이트 비교 **또는** 디코드 값 비교라서 `"alice"→"bob"`·`1→2` 같은 진짜 스칼라 값
    /// 변경에도 발화한다. 즉 "철자만 다름"이 아니라 "리프 바이트가 다름"이며 자격증명 값 손상을
    /// 실어 나를 수 있으므로, 순수 구조 신호(배열 개수·키 순서)보다 심각하다.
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

    /// JSON에서 무의미한 whitespace(`0x20`·`0x09`·`0x0A`·`0x0D`)를 **문자열 토큰 밖에서만** 제거한다.
    /// 문자열 안의 공백·따옴표·이스케이프 시퀀스는 그대로 보존한다.
    ///
    /// 두 유효 JSON 스트림 `x`·`y`에 대해 `S(x) == S(y)` ⟺ 둘의 차이가 무의미 whitespace뿐이므로,
    /// `compare`가 "트리는 같은데 바이트가 다르다"를 cosmetic으로 부를 자격이 있는지 증명하는 데 쓴다.
    ///
    /// **`private`가 아니라 `internal`인 이유**: 이 가드를 `compare` 경유로만 테스트하면 공허하다
    /// (그 분기에 도달하는 입력은 트리가 동일해 문자열 토큰 바이트도 이미 같으므로 naive strip과
    /// 구별되지 않는다). 테스트가 `@testable import`로 직접 호출해야 하며, 같은 이유로 `compare`가
    /// 이미 `internal`인 선례를 따른다.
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
            } else if byte != 0x20, byte != 0x09, byte != 0x0A, byte != 0x0D {
                out.append(byte)
            }
        }
        return out
    }

    // MARK: - Divergence tree walk (cold path)

    private static func firstByteDivergence(_ a: Data, _ b: Data) -> Int? {
        let aBytes = [UInt8](a)
        let bBytes = [UInt8](b)
        let n = min(aBytes.count, bBytes.count)
        var i = 0
        while i < n {
            if aBytes[i] != bBytes[i] { return i }
            i += 1
        }
        return aBytes.count == bBytes.count ? nil : n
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
        if Set(expected.keys) == Set(actual.keys), expected.keys != actual.keys {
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

// MARK: - RoundTripReport

/// 라운드트립 결과의 lean payload. 실제로 actionable한 것은 _어느 키가 어떤 종류로
/// 드리프트했나_(`keyPath` + `category`)이며, 이는 원본 재방출 바이트를 요구하지 않는다.
/// 바이트 상세가 드물게 필요하면 호출자가 이미 쥔 `original`에서 재도출한다.
public struct RoundTripReport: Equatable, Sendable {
    /// `encodeToData(parse(original), mode) == original`, 바이트 단위.
    public let identical: Bool
    /// `false`면 cosmetic이 아니다 — 호출자는 쓰기를 중단해야 한다. 원본 파스 실패와 재방출
    /// 재파스 실패(내부 불변식 위반) 두 경우에 `false`가 된다.
    public let parsed: Bool
    /// `original` 내 첫 불일치 오프셋. `identical`이면 nil. `!parsed`일 때는 **두 경우**로 갈린다:
    /// 원본 파스 실패면 파스-에러 오프셋, 재파스 실패 분기면 첫 바이트 불일치 오프셋.
    public let firstDivergenceOffset: Int?
    /// **캡 이전 전체 divergence 목록의 최대 심각도** category. `identical`(또는 `!parsed`)이면
    /// `.none`. 32개 캡 밖으로 밀린 divergence도 이 헤드라인에는 반영된다.
    public let category: DivergenceCategory
    /// 위치 목록, 32개 캡, DFS 순서(로케이터). `firstDivergenceOffset`이 캡과 무관한 권위 있는
    /// 바이트 앵커이고, `category`가 캡과 무관한 권위 있는 심각도다.
    public let divergences: [Divergence]

    /// 이 리포트가 "진행해도 되는 cosmetic 드리프트"인지. **계약을 산문이 아니라 코드로 고정한다.**
    ///
    /// 진행 조건은 두 조건의 **결합**이며, 하류가 자연스럽게 쓸 두 단축은 모두 틀리다:
    /// - `parsed`만 보면 `.byteResidue`(중복 키 붕괴 — 파스는 되지만 중단해야 함)를 놓친다.
    /// - `category`만 보면 재파스 실패 분기(`category == .none`이면서 `parsed == false`)를 놓친다.
    public var isProceedCosmetic: Bool {
        parsed && (category == .none || category == .structuralWhitespace)
    }

    public struct Divergence: Equatable, Sendable {
        public let keyPath: [PathComponent]
        public let category: DivergenceCategory
    }

    public enum PathComponent: Equatable, Sendable {
        case key(String)
        case index(Int)
    }

    /// 9-case 분류. 진행 집합은 `{.none, .structuralWhitespace}`뿐이고 나머지는 전부 중단이다
    /// (판정은 ``RoundTripReport/isProceedCosmetic``).
    ///
    /// raw 보존 + 순서 보존 맵 아래에서도 **유효한 입력이 중단 category를 낼 수 있다** — 중복 키
    /// 문서는 원본과 재방출이 같은 맵으로 dedup되어 트리는 동일하지만 바이트가 달라지므로
    /// `.byteResidue`가 된다. 나머지 케이스는 회귀 로케이터로서, 디코드된 이스케이프·강제 변환된
    /// 숫자·드롭된 null·재정렬된 키가 언젠가 shipping되면 정확히 지목한다.
    public enum DivergenceCategory: Equatable, Sendable {
        case none                  // identical 또는 !parsed                        → PROCEED
        case structuralWhitespace  // 트리 동일 + 잔차가 증명적 whitespace-only      → PROCEED
        case escape                // 문자열 리프 바이트 드리프트(철자 또는 값)      → STOP
        case numberFormat          // 숫자 리프 바이트 드리프트(철자 또는 값)        → STOP
        case absentNullDrift       // null↔present 드리프트                          → STOP
        case keyOrder              // 동일 키 집합·다른 순서                         → STOP
        case length                // 배열 원소 개수 불일치                          → STOP
        case byteResidue           // 트리 동일 + non-whitespace 잔차(중복 키 붕괴)  → STOP
        /// 값 수준 드리프트: bool 플립 · 비-null 타입 불일치 · 드롭/추가된 non-null 키 → STOP
        case valueMismatch
    }
}
