import Testing
import Foundation
@testable import CCLaneKit

/// 레인 generation 쓰기의 바이트 계약.
///
/// 세 가지를 함께 잰다 — 첫 쓰기가 **꼬리에 붙고 나머지 바이트를 보존**하는 것, 둘째 쓰기가
/// **churn 0 의 제자리 갱신**인 것, 그리고 두 경우 모두 **레거시 generation 키의 바이트가 전후
/// 동일**한 것. 셋째가 이 슬라이스에서 가장 무거운 성질이다: 한 레인만 리바인드하면서 양보한
/// 필드를 건드리면 두 레인의 카운터가 갈라지고 동결 도구가 그 뒤 모든 스왑을 거부한다.
struct LaneGenerationWriteTests {
    /// 픽스처의 레거시 generation 행. 바이트로 잡아야 「값은 같은데 표기가 달라진」 드리프트가
    /// 걸린다.
    private static let legacyLine = Data("  \"ccSwapGeneration\": 9,\n".utf8)
    private static let closing = Data("\n}".utf8)

    /// 아래 모든 바이트 비교의 전제 — 기준 문서 자신이 항등 왕복한다. 이 단언이 없으면 실패가
    /// writer 의 결함인지 픽스처의 표기 문제인지 구별되지 않는다.
    @Test func laneBaseFixtureRoundTripsExactly() throws {
        let bytes = try DifferentialFixtures.laneBaseDocumentBytes()
        let report = CanonJSON.roundTripCheck(bytes, .pretty)
        #expect(report.identical,
                "기준 픽스처가 왕복하지 않는다 — outcome=\(report.outcome) category=\(report.category)")
        #expect(bytes.suffix(2) == Self.closing)
        #expect(bytes.range(of: Self.legacyLine) != nil)
    }

    /// 기준 문서에는 레인 키가 없다 — 첫 쓰기 케이스의 입력이므로.
    @Test func laneBaseFixtureCarriesNoLaneGenerationKey() throws {
        let document = try DifferentialFixtures.laneBaseDocument()
        #expect(!document.contains(LaneGenerationWriter.laneKey))
        #expect(LaneGenerationWriter.laneGeneration(of: document) == 0,
                "레인 키가 없으면 generation 은 0 이다")
    }

    @Test func firstWriteAppendsAtTailAndPreservesEveryOtherByte() throws {
        let baseBytes = try DifferentialFixtures.laneBaseDocumentBytes()
        let base = try DifferentialFixtures.laneBaseDocument()

        let written = LaneGenerationWriter.write(1, into: base)
        let bytes = CanonJSON.encodeToData(.object(written), .pretty)

        #expect(written.keys.last == LaneGenerationWriter.laneKey, "레인 키가 꼬리에 붙지 않았다")
        #expect(written.keys.dropLast() == base.keys[...], "꼬리 삽입 밖에서 키 순서가 움직였다")
        // 나머지 전 바이트 보존: 삽입 이전 구간이 원본과 바이트 동일이다.
        #expect(bytes.prefix(baseBytes.count - 2) == baseBytes.dropLast(2))
        #expect(bytes == Self.expected(baseBytes, generation: 1))
        #expect(bytes.range(of: Self.legacyLine) != nil, "레거시 generation 행이 움직였다")
        #expect(LaneGenerationWriter.laneGeneration(of: written) == 1)
    }

    @Test func secondWriteOfTheSameValueIsChurnFree() throws {
        let baseBytes = try DifferentialFixtures.laneBaseDocumentBytes()
        let base = try DifferentialFixtures.laneBaseDocument()

        let first = LaneGenerationWriter.write(1, into: base)
        let firstBytes = CanonJSON.encodeToData(.object(first), .pretty)
        let second = LaneGenerationWriter.write(1, into: first)
        let secondBytes = CanonJSON.encodeToData(.object(second), .pretty)

        #expect(secondBytes == firstBytes, "같은 값 재기록이 바이트를 움직였다 — churn 0 이 아니다")
        #expect(second.keys == first.keys)
        #expect(secondBytes.range(of: Self.legacyLine) != nil)
        #expect(secondBytes == Self.expected(baseBytes, generation: 1))
    }

    @Test func secondWriteOfANewValueUpdatesInPlace() throws {
        let baseBytes = try DifferentialFixtures.laneBaseDocumentBytes()
        let base = try DifferentialFixtures.laneBaseDocument()

        let first = LaneGenerationWriter.write(1, into: base)
        let bumped = LaneGenerationWriter.write(2, into: first)
        let bumpedBytes = CanonJSON.encodeToData(.object(bumped), .pretty)

        #expect(bumped.keys == first.keys, "제자리 갱신이 아니라 키가 이동했다")
        #expect(bumpedBytes == Self.expected(baseBytes, generation: 2))
        // 값 한 자리만 달라진다 — 그 밖은 첫 쓰기 결과와 바이트 동일이다.
        let firstBytes = CanonJSON.encodeToData(.object(first), .pretty)
        #expect(bumpedBytes.count == firstBytes.count)
        #expect(bumpedBytes.prefix(baseBytes.count - 2) == firstBytes.prefix(baseBytes.count - 2))
        #expect(bumpedBytes.range(of: Self.legacyLine) != nil, "레거시 generation 행이 움직였다")
        #expect(LaneGenerationWriter.laneGeneration(of: bumped) == 2)
    }

    /// 두 쓰기 모두에서 레거시 키의 **위치와 값**이 전후 동일하다. 바이트 부분열 단언과 별개로
    /// 트리 수준에서도 고정한다 — 바이트가 우연히 같은 자리에 다시 나타나는 경우를 배제한다.
    @Test func legacyGenerationKeyIsUntouchedByEitherWrite() throws {
        let base = try DifferentialFixtures.laneBaseDocument()
        let legacyKey = "ccSwapGeneration"
        let position = base.keys.firstIndex(of: legacyKey)
        #expect(position != nil, "픽스처에 레거시 generation 키가 없다 — 이 테스트가 아무것도 재지 않는다")

        for generation: Int64 in [1, 2] {
            let written = LaneGenerationWriter.write(generation, into: base)
            #expect(written.get(legacyKey) == base.get(legacyKey))
            #expect(written.keys.firstIndex(of: legacyKey) == position)
        }
        let twice = LaneGenerationWriter.write(2, into: LaneGenerationWriter.write(1, into: base))
        #expect(twice.get(legacyKey) == base.get(legacyKey))
        #expect(twice.keys.firstIndex(of: legacyKey) == position)
    }

    /// writer 의 키 판정. **거부를 값으로 관측한다** — 프로덕션 경로의 단언은 프로세스를 죽이므로
    /// 그 자체를 테스트가 부를 수 없고, 관측되지 않는 판정은 회귀했을 때 조용하다.
    @Test func writerRejectsEveryKeyButTheLaneKey() {
        #expect(LaneGenerationWriter.rejection(forKey: LaneGenerationWriter.laneKey) == nil)
        #expect(LaneGenerationWriter.rejection(forKey: "ccSwapGeneration")
                == .cededToLegacy("ccSwapGeneration"))
        #expect(LaneGenerationWriter.rejection(forKey: "userID") == .notAGenerationKey("userID"))

        #expect(LaneGenerationWriter.isGenerationFamilyKey("ccSwapGeneration"))
        #expect(LaneGenerationWriter.isGenerationFamilyKey(LaneGenerationWriter.laneKey))
        #expect(!LaneGenerationWriter.isGenerationFamilyKey("userID"))
    }

    /// 기준 문서 바이트에 레인 키 행을 붙인 기대값. 첫 쓰기든 갱신이든 최종 형태가 같아야 한다 —
    /// 「제자리 갱신」이 실제로 자리를 지켰다는 것이 이 동일성으로 드러난다.
    private static func expected(_ baseBytes: Data, generation: Int64) -> Data {
        baseBytes.dropLast(2)
            + Data(",\n  \"\(LaneGenerationWriter.laneKey)\": \(generation)\n}".utf8)
    }
}
