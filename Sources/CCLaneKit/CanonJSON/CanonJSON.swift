import Foundation

/// 순서 보존·바이트 충실 JSON 코덱. `.claude.json`과 키체인 블롭이 이 도어를 통해서만
/// `JSONValue`와 바이트를 오간다. `JSONValue`는 의도적으로 `Codable`이 아니므로, 자격증명
/// 파일을 만지는 코드는 컴파일 타임에 이 코덱을 통과할 수밖에 없다.
public enum CanonJSON {
    // MARK: - Parse

    public static func parse(_ bytes: [UInt8]) throws(JSONParseError) -> JSONValue {
        try JSONParser.parse(bytes)
    }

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
    /// 공개 드리프트 도어. `parsed == false`는 cosmetic이 아니므로(파스 실패) 호출자는 쓰기를
    /// 중단해야 하고, `identical == false && parsed`는 cosmetic(값 보존, 바이트 철자만 다음
    /// 재작성 때 바뀔 것)이므로 로그·표면화 후 진행한다.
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

    /// 두 바이트 스트림을 비교한다. 먼저 바이트 단위로 비교해 `identical`·첫 오프셋을 얻고,
    /// **불일치일 때만** 양쪽을 파스해 두 트리를 병렬 워크하여 `keyPath`와 의미론적 category를
    /// 채운다(공백만 다른 흔한 경우엔 트리 워크를 하지 않는다). 공개 아님 — 구현 세부.
    static func compare(_ expected: Data, _ actual: Data) -> RoundTripReport {
        guard let firstOffset = firstByteDivergence(expected, actual) else {
            return RoundTripReport(
                identical: true, parsed: true, firstDivergenceOffset: nil,
                category: .none, divergences: []
            )
        }
        guard let expectedTree = try? parse(expected), let actualTree = try? parse(actual) else {
            return RoundTripReport(
                identical: false, parsed: true, firstDivergenceOffset: firstOffset,
                category: .length, divergences: []
            )
        }
        var divergences: [RoundTripReport.Divergence] = []
        walk(expectedTree, actualTree, path: [], into: &divergences)
        if divergences.isEmpty {
            // 트리는 동일한데 바이트가 다름 → 구조적 공백 차이(cosmetic).
            divergences.append(.init(keyPath: [], category: .structuralWhitespace))
        }
        let capped = Array(divergences.prefix(32))
        return RoundTripReport(
            identical: false, parsed: true, firstDivergenceOffset: firstOffset,
            category: capped[0].category, divergences: capped
        )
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
            if e != a { divergences.append(.init(keyPath: path, category: .length)) }
        case (.null, .null):
            break
        default:
            // 타입 불일치 — 한쪽이 null이면 null↔값 드리프트, 아니면 구조 변경.
            if isNull(expected) || isNull(actual) {
                divergences.append(.init(keyPath: path, category: .absentNullDrift))
            } else {
                divergences.append(.init(keyPath: path, category: .length))
            }
        }
    }

    private static func walkObject(
        _ expected: JSONObject, _ actual: JSONObject,
        path: [RoundTripReport.PathComponent],
        into divergences: inout [RoundTripReport.Divergence]
    ) {
        if expected.keys != actual.keys {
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
                    category: isNull(entry.value) ? .absentNullDrift : .length
                ))
            }
        }
        for entry in actual.entries where !expected.contains(entry.key.name) {
            let childPath = path + [.key(entry.key.name)]
            divergences.append(.init(
                keyPath: childPath,
                category: isNull(entry.value) ? .absentNullDrift : .length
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
    /// `false`면 cosmetic이 아니다 — 호출자는 쓰기를 중단해야 한다.
    public let parsed: Bool
    /// `original` 내 첫 불일치 오프셋(`!parsed`면 파스-에러 오프셋). `identical`이면 nil.
    public let firstDivergenceOffset: Int?
    /// 첫 divergence의 category. `identical`(또는 `!parsed`)이면 `.none`.
    public let category: DivergenceCategory
    /// 위치 목록, 32개 캡. `firstDivergenceOffset`이 캡과 무관한 권위 있는 바이트 앵커.
    public let divergences: [Divergence]

    public struct Divergence: Equatable, Sendable {
        public let keyPath: [PathComponent]
        public let category: DivergenceCategory
    }

    public enum PathComponent: Equatable, Sendable {
        case key(String)
        case index(Int)
    }

    /// 전용 `.absentNullDrift`를 포함한 7-case 분류. raw 보존 + 순서 보존 맵 아래에서 유효한
    /// 입력은 `structuralWhitespace`나 `none`만 낼 수 있고, 나머지는 회귀 로케이터다 — 디코드된
    /// 이스케이프·강제 변환된 숫자·드롭된 null·재정렬된 키가 언젠가 shipping되면 정확히 지목한다.
    public enum DivergenceCategory: Equatable, Sendable {
        case none
        case structuralWhitespace
        case escape
        case numberFormat
        case absentNullDrift
        case keyOrder
        case length
    }
}
