import Testing
import Foundation
@testable import CCLaneKit

/// `roundTripCheck` + internal `compare` 분류기. 유효한 입력이라고 진행 집합
/// (`none`/`structuralWhitespace`)만 내는 것은 아니다 — 중복 키 문서는 트리가 동일한데 바이트가
/// 달라져 `.byteResidue`(중단)를 낸다. 나머지 category는 회귀 로케이터로서 두 서로 다른 바이트
/// 스트림을 `compare`에 직접 넣어 검증한다(디코드된 이스케이프·강제 변환 숫자·드롭된 null·재정렬
/// 키가 shipping되면 정확히 지목함을 확인).
struct CanonJSONRoundTripCheckTests {
    @Test func stableOnCorpus() throws {
        let files = CanonJSONFixtures.files(in: "corpus/pretty", ext: "json")
        #expect(files.count >= CanonJSONFixtureCounts.prettyCorpus,
                "pretty 코퍼스가 \(files.count)개 — 하한 \(CanonJSONFixtureCounts.prettyCorpus)개 미만이다")
        for file in files {
            let report = CanonJSON.roundTripCheck(try Data(contentsOf: file), .pretty)
            #expect(report.identical, "코퍼스가 stable하지 않음: \(file.lastPathComponent)")
            #expect(report.parsed)
            #expect(report.category == .none)
            #expect(report.firstDivergenceOffset == nil)
            #expect(report.divergences.isEmpty)
        }
    }

    /// **픽스처가 없으면 이 테스트는 픽스처가 없다는 이유로 통과한다** — 그래서 적재를 먼저
    /// 단언한다. 로더는 실패 시 던지지 않고 빈 `Data()` 로 강등되는데, 빈 입력을 두 번
    /// `roundTripCheck` 하면 양쪽이 **같은 파스 실패 리포트로 붕괴**해 등식이 성립한다. 재려던
    /// 성질(같은 입력에 대해 리포트가 결정적이다)은 그때 한 번도 시험되지 않는다.
    @Test func reportIsEquatableAndIdempotent() {
        let original = CanonJSONFixtures.data("corpus/compact/present_null.json")
        #expect(!original.isEmpty, "픽스처 corpus/compact/present_null.json 을 적재하지 못했다")
        let report = CanonJSON.roundTripCheck(original, .compact)
        #expect(report.parsed, "픽스처가 파스되지 않아 등식이 파스 실패 위에서 성립한다")
        #expect(report == CanonJSON.roundTripCheck(original, .compact))
    }

    @Test func whitespaceDriftIsCosmetic() {
        let report = CanonJSON.roundTripCheck(Data(#"{ "a": 1 }"#.utf8), .compact)
        #expect(!report.identical)
        #expect(report.parsed)
        #expect(report.category == .structuralWhitespace)
        #expect(report.firstDivergenceOffset?.byteOffset == 1)
    }

    @Test func trailingNewlineIsCosmetic() {
        let report = CanonJSON.roundTripCheck(Data("{\"a\":1}\n".utf8), .compact)
        #expect(!report.identical)
        #expect(report.parsed)
        #expect(report.category == .structuralWhitespace)
    }

    @Test func parseFailureIsNotCosmetic() {
        let report = CanonJSON.roundTripCheck(Data("{invalid".utf8), .compact)
        #expect(!report.parsed)   // 호출자는 쓰기를 중단해야 함
        #expect(!report.identical)
        #expect(report.firstDivergenceOffset != nil)
        #expect(report.category == .none)
    }

    // MARK: - compare 분류기 (회귀 로케이터)

    @Test func compareClassifiesEscapeDrift() {
        // 왼쪽은 \/ (이스케이프 철자), 오른쪽은 raw / — 같은 값·다른 바이트.
        let report = CanonJSON.compare(Data(#"["a\/b"]"#.utf8), Data(#"["a/b"]"#.utf8))
        #expect(!report.identical)
        #expect(report.divergences.contains { $0.category == .escape })
    }

    @Test func compareClassifiesNumberFormatDrift() {
        let report = CanonJSON.compare(Data("[1e-07]".utf8), Data("[1e-7]".utf8))
        #expect(report.divergences.contains { $0.category == .numberFormat })
    }

    @Test func compareClassifiesKeyOrderDrift() {
        let report = CanonJSON.compare(Data(#"{"a":1,"b":2}"#.utf8), Data(#"{"b":2,"a":1}"#.utf8))
        #expect(report.divergences.contains { $0.category == .keyOrder })
    }

    @Test func compareClassifiesAbsentNullDrift() {
        let report = CanonJSON.compare(Data(#"{"x":null,"y":1}"#.utf8), Data(#"{"y":1}"#.utf8))
        #expect(report.divergences.contains { $0.category == .absentNullDrift })
    }

    @Test func compareDivergencesCappedAt32() {
        // 33개 요소가 서로 다른 배열 → 32개로 캡, firstDivergenceOffset은 권위 있는 단일 진실.
        let a = "[" + (0..<33).map { String($0) }.joined(separator: ",") + "]"
        let b = "[" + (0..<33).map { String($0 + 100) }.joined(separator: ",") + "]"
        let report = CanonJSON.compare(Data(a.utf8), Data(b.utf8))
        #expect(report.divergences.count <= 32)
        #expect(report.firstDivergenceOffset != nil)
    }

    @Test func keyPathLocatesDivergence() {
        let report = CanonJSON.compare(Data(#"{"outer":{"inner":1}}"#.utf8),
                                       Data(#"{"outer":{"inner":2}}"#.utf8))
        let hit = report.divergences.first { $0.category == .numberFormat }
        #expect(hit?.keyPath == [.key("outer"), .key("inner")])
    }
}
