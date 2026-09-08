import Testing
import Foundation
@testable import CCLaneKit

/// 헤드라인 슬롯 예약의 회귀 잠금.
///
/// 고치는 결함: 헤드라인은 **캡 이전** 전체 목록의 최대 심각도인데 목록은 그 뒤 위치 기준으로
/// 잘려, 헤드라인이 캡 밖에서 처음 나오면 리포트가 **목록에 존재하지 않는 심각도를 지목**했다.
/// 운영자가 로케이터를 훑어도 그 심각도가 어느 키에서 났는지 알 항목이 하나도 없었다.
///
/// 재현 조건은 "선행 divergence 32개 이상 + 그 뒤에 더 심각한 divergence 1개"이며 최소 형태는
/// 문자열 키 **32개**다(경계는 정확히 32/31). 아래 `orphanPair`가 그 최소 형태다.
///
/// 진입점은 공개 `roundTripCheck`가 아니라 internal `compare`다 — 공개 경로에서는 원본과 재방출을
/// 비교하므로 이 형태의 쌍을 만들 수 없다.
struct CanonJSONHeadlineCapTests {
    /// expected에만 있는 null 키 `zz`가 DFS **마지막**에 오는 최소 고아 형태.
    /// 앞의 문자열 키 32개가 전부 `.escape`를 내고 `zz`의 `.absentNullDrift`가 인덱스 32에 놓인다.
    private static func orphanPair() -> (expected: Data, actual: Data) {
        let n = 32
        let e = "{" + (0..<n).map { "\"k\($0)\":\"old\"" }.joined(separator: ",") + ",\"zz\":null}"
        let a = "{" + (0..<n).map { "\"k\($0)\":\"new\"" }.joined(separator: ",") + "}"
        return (Data(e.utf8), Data(a.utf8))
    }

    /// 전부 같은 category를 내는 쌍. 헤드라인이 인덱스 0에서 처음 나오므로 예약이 발화하지 않는다.
    private static func homogeneousPair(_ n: Int) -> (expected: Data, actual: Data) {
        let e = "{" + (0..<n).map { "\"k\($0)\":\"old\"" }.joined(separator: ",") + "}"
        let a = "{" + (0..<n).map { "\"k\($0)\":\"new\"" }.joined(separator: ",") + "}"
        return (Data(e.utf8), Data(a.utf8))
    }

    private static func keyNames(_ report: RoundTripReport) -> [String] {
        report.divergences.compactMap { d in
            guard case .key(let name)? = d.keyPath.last else { return nil }
            return name
        }
    }

    /// T10 — **계약 핀**. `outcome == .ok && !identical`이면 헤드라인 category가 목록에 존재한다.
    /// 개수도 위치도 아니라 **포함 관계**로 기술한다 — 캡 값이나 예약 규칙을 정당하게 바꾸는
    /// 변경이 이 보증을 위반할 수 없어야 한다.
    @Test func headlineIsAlwaysPresentInCappedList() {
        let (expected, actual) = Self.orphanPair()
        let r = CanonJSON.compare(expected, actual)

        // 공허 방지 가드 — 캡이 실제로 걸리고 헤드라인이 최고 심각도여야 이 단언이 의미를 갖는다.
        #expect(r.outcome == .ok && !r.identical, "고아 형태가 발산 리포트가 아님: \(r.outcome)")
        #expect(r.category == .absentNullDrift, "헤드라인이 최대 심각도가 아님: \(r.category)")
        #expect(r.divergences.count == CanonJSON.divergenceCap, "캡이 걸리지 않음")

        #expect(r.divergences.contains { $0.category == r.category },
                "헤드라인 \(r.category)가 목록에 없다 — 목록 category: \(Set(r.divergences.map(\.category)))")
        #expect(!r.isProceedCosmetic)
    }

    /// T11 — **변경 감지기**(계약 핀이 아니다). 예약이 **필요할 때만** 발화하는지 본다.
    ///
    /// 동종 33개에서는 헤드라인이 인덱스 0에서 처음 나와 예약이 발화하지 않으므로 목록은 그냥
    /// `prefix(cap)`이다. 고아에서는 예약이 발화하고 **마지막 항목이 헤드라인**이다.
    ///
    /// 이 테스트가 재는 것은 캡 값의 변경이며, 그 자체가 계약 위반이라는 판정이 아니다.
    @Test func capReservesASlotOnlyWhenNeeded() {
        let (he, ha) = Self.homogeneousPair(33)
        let homogeneous = CanonJSON.compare(he, ha)
        #expect(homogeneous.category == .escape)
        #expect(homogeneous.divergences.count == CanonJSON.divergenceCap,
                "동종 형태에서 예약이 발화했다(목록 \(homogeneous.divergences.count)개)")

        let (oe, oa) = Self.orphanPair()
        let orphan = CanonJSON.compare(oe, oa)
        #expect(orphan.divergences.count == CanonJSON.divergenceCap)
        #expect(orphan.divergences.last?.category == orphan.category,
                "예약된 앵커가 꼬리에 있지 않다")
    }

    /// T12 — 보존 집합이 DFS **순서**를 유지한다. 앵커는 DFS 인덱스가 가장 큰 항목이므로 꼬리다.
    @Test func cappedListIsInDFSOrder() {
        let (expected, actual) = Self.orphanPair()
        let r = CanonJSON.compare(expected, actual)
        let expectedNames = (0...30).map { "k\($0)" } + ["zz"]
        #expect(Self.keyNames(r) == expectedNames,
                "DFS 순서가 보존되지 않음: \(Self.keyNames(r))")
    }

    /// T13 — **연속성은 고정하지 않는다.** 목록은 연속된 앞 32개가 아니며 `k31`을 포함하지 않는다.
    /// 연속성을 계약으로 고정하면 이 파일이 고치는 버그를 함께 고정하게 된다.
    @Test func cappedListIsNotTheContiguousFirst32() {
        let (expected, actual) = Self.orphanPair()
        let names = Self.keyNames(CanonJSON.compare(expected, actual))
        #expect(names != (0...31).map { "k\($0)" }, "목록이 연속된 앞 32개다 — 예약이 발화하지 않았다")
        #expect(!names.contains("k31"), "k31이 앵커 자리를 차지하고 있다")
    }
}
