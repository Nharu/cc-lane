import Testing
import Foundation
@testable import CCLaneKit

/// 두 결함의 회귀 잠금 — 한도 거부의 오보(결함 1)와 바이트 동일 fast path의 fail-open(결함 3).
///
/// 둘을 한 파일에 두는 이유: fast path를 닫지 않으면 4번째 케이스를 더해도 `compare(deep49, deep49)`
/// 가 그 케이스마저 우회해 `.ok`를 낸다. 즉 두 결함은 같은 입력 위에서 만나며, 한쪽만 고친 트리를
/// 다른 쪽 테스트가 잡는다.
struct CanonJSONLimitAndFastPathTests {
    /// 깊이 `n`의 중첩 객체. 캡은 48이므로 49가 첫 거부 깊이다.
    private static func nestedObject(_ n: Int) -> String {
        String(repeating: #"{"a":"#, count: n - 1) + "{}" + String(repeating: "}", count: n - 1)
    }

    private static let deep49 = Data(nestedObject(49).utf8)
    private static let deep48 = Data(nestedObject(48).utf8)
    private static let truncated = Data(#"{"a":1,"#.utf8)

    /// T1 — 한도 거부가 자기 outcome을 갖고 진행 집합에 들지 않는다.
    ///
    /// 대조군 깊이 48이 함께 있어야 이 테스트가 "캡이 48"이라는 전제 위에 선다 — 캡이 조용히
    /// 내려가면 48도 거부되어 대조군이 발화한다.
    @Test func limitRejectionIsItsOwnOutcomeAndNotProceed() {
        let rejected = CanonJSON.roundTripCheck(Self.deep49, .compact)
        #expect(rejected.outcome == .inputRejectedByLimit, "깊이 49가 \(rejected.outcome)로 옴")
        #expect(!rejected.parsed)
        #expect(!rejected.isProceedCosmetic)

        let accepted = CanonJSON.roundTripCheck(Self.deep48, .compact)
        #expect(accepted.outcome == .ok, "깊이 48이 \(accepted.outcome)로 옴 — 캡이 48이 아니다")
        #expect(accepted.identical)
    }

    /// T2 — 한도 거부와 절단이 **리포트만 보고** 갈린다.
    ///
    /// 갈라지기 전에는 두 리포트가 `outcome`·`category`·`identical`·`divergences`에서 전부 같고
    /// 정수 오프셋 하나만 달라, 원본 입력의 의미에 접근하지 않으면 구별할 수 없었다. 그래서
    /// **오프셋이 아니라 outcome이 갈리는지**를 단언한다.
    @Test func limitRejectionIsDistinguishedFromTruncation() {
        let rejected = CanonJSON.roundTripCheck(Self.deep49, .compact)
        let truncated = CanonJSON.roundTripCheck(Self.truncated, .compact)

        // 공허 방지 가드 — 둘 다 실패 리포트여야 구별이 의미를 갖는다.
        #expect(!rejected.parsed)
        #expect(!truncated.parsed)

        #expect(rejected.outcome != truncated.outcome,
                "한도 거부와 절단이 같은 outcome으로 뭉개짐: \(rejected.outcome)")
        #expect(truncated.outcome == .inputParseFailure)
    }

    /// 결함 3 회귀 — 바이트가 동일해도 **파스가 먼저**다.
    ///
    /// 예전에는 `compare(x, x)`가 어느 쪽도 파싱하지 않고 `.ok`를 하드코딩해 반환했고, `parsed`가
    /// `outcome == .ok`이므로 그것이 곧바로 `isProceedCosmetic == true`로 전파됐다 — 파스 불가능한
    /// 입력이 진행으로 분류됐다.
    ///
    /// 마지막 행이 이 테스트의 요점이다. **4번째 케이스를 더하는 것만으로는 닫히지 않는다** —
    /// fast path가 그대로 있으면 새 케이스마저 우회해 `compare(deep49, deep49)`가 `.ok`를 낸다.
    /// 그러므로 이 단언은 "파스를 바이트 비교 앞으로 옮겼다"를 직접 잡는다.
    @Test func byteIdenticalFastPathParsesBeforeReportingSuccess() {
        let unparseable: [(String, Data)] = [
            ("절단", Data(#"{"a":1,"#.utf8)),
            ("JSON 아님", Data("not json at all".utf8)),
            ("빈 입력", Data()),
        ]
        for (label, bytes) in unparseable {
            let r = CanonJSON.compare(bytes, bytes)
            #expect(r.outcome == .inputParseFailure, "\(label): \(r.outcome)")
            #expect(!r.parsed, "\(label): 파스되지 않은 입력이 parsed로 옴")
            #expect(!r.isProceedCosmetic, "\(label): 파스 불가 입력이 진행 집합으로 샘")
        }

        let limited = CanonJSON.compare(Self.deep49, Self.deep49)
        #expect(limited.outcome == .inputRejectedByLimit,
                "바이트 동일 한도 입력이 \(limited.outcome)로 옴 — fast path가 새 케이스를 우회한다")
        #expect(!limited.isProceedCosmetic)

        // 대조군 — 파스되는 바이트 동일 입력은 그대로 `.ok`이고 진행이다. 이것이 없으면 위
        // 단언들은 "무조건 실패를 내는 구현"으로도 통과한다.
        let good = Data(#"{"a":1}"#.utf8)
        let ok = CanonJSON.compare(good, good)
        #expect(ok.outcome == .ok)
        #expect(ok.identical)
        #expect(ok.isProceedCosmetic)
    }

    /// 결함 1 회귀의 나머지 절반 — **두 생산자가 같은 outcome을 낸다**.
    ///
    /// 이것을 별도 테스트로 두지 않고 여기 한 줄로 두는 이유: 판정이 호출자에 사본으로 남지 않고
    /// `inputParseFailureReport` 안에서 이뤄지므로 두 생산자의 일치는 **구조적**이다. 구조가
    /// 무너지는 편집(판정을 호출자로 되돌리기)은 이 단언이 곧바로 잡는다.
    @Test func bothProducersAgreeOnLimitOutcome() {
        let viaPublicEntry = CanonJSON.roundTripCheck(Self.deep49, .compact).outcome
        let viaCompare = CanonJSON.compare(Self.deep49, Data(#"{"a":1}"#.utf8)).outcome
        #expect(viaPublicEntry == .inputRejectedByLimit)
        #expect(viaCompare == .inputRejectedByLimit,
                "compare의 expected 파스가 한도를 다르게 매핑함: \(viaCompare)")
    }
}
