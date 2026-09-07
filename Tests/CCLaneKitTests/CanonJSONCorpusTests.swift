import Testing
import Foundation
@testable import CCLaneKit

/// 바이트 충실 수용 게이트 — 라이브 코퍼스 · 무작위 생성 문서 · 값 벡터.
///
/// **스위트 이름이 계약이다.** CI 의 `-c release` 레그가 바이트 충실 스위트를 이름으로 고르며
/// 그 필터가 `CanonJSON(Corpus|Golden)` 이다. 손수 쓴 코덱을 최적화 빌드에서도 확인하는 것이 그
/// 레그의 근거이고, 이 파일이 그 대상 집합에 들어간다.
///
/// **라이브 코퍼스와 무작위 문서의 하중은 서로 다르다.** 라이브 파일은 맨 CI 에 구조적으로
/// 부재하므로 그쪽 커버리지는 CI 에서 비어 있고, 그때 하중을 지는 것은 무작위 생성 문서다.
/// 그래서 생성기는 시드를 고정하고 **건수를 단언**해 그쪽이 조용히 0건이 되지 않게 한다.
struct CanonJSONCorpusTests {
    // MARK: - 라이브 코퍼스

    /// 라이브 `~/.claude.json` 전체에 대해 `emit(parse(b)) == b`.
    ///
    /// **수치를 하드코딩하지 않는다.** 이 파일은 Claude Code 가 계속 다시 쓰고 있어 크기와 키 수가
    /// 세션 안에서도 움직인다 — 설계 문서에 적힌 수치는 이미 크게 어긋나 있고, 어떤 상수도 곧
    /// 낡는다. 그래서 런타임에 읽고 **관측값을 인쇄만** 한다.
    ///
    /// **바이트를 레포에 커밋하지 않는다.** 이 파일은 자격증명과 이력이 섞인 라이브 설정이므로
    /// 픽스처로 두면 그것을 레포에 넣는 일이 된다.
    ///
    /// **「파일이 없었다」와 「파일이 있었는데 단언이 0개 돌았다」를 구별해 보고한다.** 앞은 맨
    /// CI 의 정상 상태이고 뒤는 이 테스트가 조용히 공허해진 상태라, 둘이 같은 초록으로 보이면
    /// 커버리지 소멸이 보이지 않는다.
    @Test func liveCorpusRoundTripsByte() throws {
        guard let home = ProcessInfo.processInfo.environment["HOME"] else {
            print("[liveCorpus] HOME 미설정 — 라이브 코퍼스 위치를 해소할 수 없음(부재로 처리)")
            return
        }
        let path = URL(fileURLWithPath: home).appendingPathComponent(".claude.json")
        guard let original = try? Data(contentsOf: path) else {
            print("[liveCorpus] \(path.path) 부재 — 단언 0건(맨 CI 의 정상 상태)")
            return
        }

        var checked = 0
        let report = CanonJSON.roundTripCheck(original, .pretty)
        let offset = report.firstDivergenceOffset?.byteOffset ?? -1
        #expect(report.outcome == .ok, "라이브 코퍼스가 파스되지 않음: \(report.outcome) at \(offset)")
        #expect(report.identical,
                "라이브 코퍼스가 바이트 충실 왕복하지 않음 — category=\(report.category) offset=\(offset)")
        checked += 1

        // 관측값은 단언이 아니라 기록이다 — 이 파일은 실행 사이에도 바뀐다.
        var topKeys = -1
        if case .object(let root) = try CanonJSON.parse(original) { topKeys = root.count }
        print("[liveCorpus] bytes=\(original.count) topKeys=\(topKeys) identical=\(report.identical)")

        #expect(checked > 0, "라이브 파일이 있었는데 단언이 0건 돌았다 — 테스트가 공허해졌다")
    }

    // MARK: - 무작위 생성 문서

    /// 시드 고정 무작위 문서 전량에 대해 `emit(parse(b)) == b`.
    ///
    /// 라이브 코퍼스가 CI 에서 구조적으로 비므로 바이트 충실 커버리지의 하중은 여기에 있다.
    /// 그래서 **검증 건수를 단언**한다 — 생성기가 조용히 0건을 내면 이 테스트는 아무것도 재지
    /// 않으면서 초록이 된다.
    @Test func randomDocumentsRoundTripByte() throws {
        var rng = SeededGenerator(seed: 0x5EED_0C0F_FEE0_1234)
        var checked = 0
        for _ in 0..<2_000 {
            let value = RandomJSON.value(depth: 0, &rng)
            for mode in [EmitMode.compact, .pretty] {
                let bytes = CanonJSON.encode(value, mode)
                let reparsed = try CanonJSON.parse(bytes)
                #expect(CanonJSON.encode(reparsed, mode) == bytes,
                        "무작위 문서 왕복 불일치(\(mode))")
                checked += 1
            }
        }
        #expect(checked == 4_000, "검증 건수가 \(checked)건 — 생성기가 조용히 줄었다")
    }

    // MARK: - 값 벡터

    /// float 표기 벡터. 파서는 숫자를 어떤 수치 타입으로도 거치지 않고 raw 토큰으로 실어 나르므로
    /// 지수·subnormal·`-0.0`·후행 0 이 전부 원문 그대로 살아야 한다. Swift `Double` 을 경유하는
    /// 구현으로 바뀌면 이 벡터가 곧바로 깨진다.
    @Test func floatVectorsRoundTripVerbatim() throws {
        let tokens = [
            "1e-07", "1E-07", "1e+07", "-0.0", "0.0", "1.0", "1.10", "0.1",
            "5e-324", "1.7976931348623157e+308", "-1.5e-3", "123456789012345678901234567890",
        ]
        for token in tokens {
            let bytes = Array("{\"v\":\(token)}".utf8)
            let out = CanonJSON.encode(try CanonJSON.parse(bytes), .compact)
            #expect(out == bytes, "float 벡터 불일치: \(token)")
        }
    }

    /// escape 철자 벡터. 파싱된 문자열은 raw 토큰을 그대로 재방출하므로 **소스 철자가 보존**된다 —
    /// `\/` 를 `/` 로 펴거나 이스케이프된 스칼라를 리터럴로 바꾸면 여기서 걸린다.
    ///
    /// 같은 값의 두 철자를 나란히 두는 것이 이 벡터의 요점이다. 값만 보는 구현은 둘 중 하나로
    /// 정규화하고도 "값이 같다"고 말할 수 있는데, 이 코덱이 파는 것은 값 충실이 아니라 바이트
    /// 충실이다.
    @Test func escapeVectorsRoundTripVerbatim() throws {
        let literals = [
            "\"a\\/b\"",           // `\/` 이스케이프 철자
            "\"caf\\u00e9\"",      // 같은 이름의 6바이트 이스케이프 철자
            "\"café\"",            // 같은 이름의 리터럴 UTF-8 철자
            "\"x  y\"",            // 문자열 **안**의 공백은 무의미 whitespace 가 아니다
            "\"tab\\there\"",
            "\"quote\\\"inside\"",
            "\"back\\\\slash\"",
            "\"\\ud83d\\ude80\"",  // 서로게이트 페어 철자
            "\"🚀\"",              // 같은 스칼라의 리터럴 철자
            "\"\\u0000\"",         // C0 — 단축형이 없는 자리
            "\"\\u001f\"",
        ]
        for literal in literals {
            let bytes = Array("{\"v\":\(literal)}".utf8)
            let out = CanonJSON.encode(try CanonJSON.parse(bytes), .compact)
            #expect(out == bytes, "escape 벡터 불일치: \(literal)")
        }
    }

    /// absent 와 present-null 이 **다른 것**임을 값 모델과 바이트 양쪽에서 고정한다.
    ///
    /// 이 코드베이스의 시그니처 위험이 정확히 이 혼동이다 — 부재를 null 로, null 을 부재로 뭉개면
    /// 자격증명 파일에서 키가 조용히 사라진다.
    @Test func absentAndPresentNullAreDistinct() throws {
        let withNull = Array(#"{"a":null,"b":1}"#.utf8)
        let withoutKey = Array(#"{"b":1}"#.utf8)

        guard case .object(let present) = try CanonJSON.parse(withNull),
              case .object(let missing) = try CanonJSON.parse(withoutKey)
        else {
            Issue.record("최상위가 객체가 아님")
            return
        }

        #expect(present.get("a") == .present(.null))
        #expect(missing.get("a") == .absent)
        #expect(present.get("a") != missing.get("a"), "absent 와 present-null 이 같게 비교됨")

        // 바이트 쪽 — null 키가 왕복에서 드롭되지 않는다.
        #expect(CanonJSON.encode(try CanonJSON.parse(withNull), .compact) == withNull)
        #expect(CanonJSON.encode(try CanonJSON.parse(withoutKey), .compact) == withoutKey)

        // 드롭되면 분류기가 그것을 `.absentNullDrift` 로 지목한다 — 그 게이트가 실제로 발화하는지.
        let dropped = CanonJSON.compare(Data(withNull), Data(withoutKey))
        #expect(dropped.category == .absentNullDrift)
        #expect(!dropped.isProceedCosmetic)
    }

    /// present-null 이 **값**임을 단언한다 — 부재가 아니다.
    ///
    /// `contains`·`keys`·`count` 셋이 함께 걸려야 이 성질이 잠긴다. `get` 하나만 보면 조회 경로만
    /// 고쳐 놓고 나머지 셋이 null 을 부재로 취급하는 구현이 통과한다.
    @Test func presentNullIsAValue() throws {
        guard case .object(var obj) = try CanonJSON.parse(Array(#"{"a":null,"b":2}"#.utf8)) else {
            Issue.record("최상위가 객체가 아님")
            return
        }
        #expect(obj.contains("a"), "null 값 키가 contains 에서 부재로 취급됨")
        #expect(obj.keys == ["a", "b"], "null 값 키가 키 목록에서 빠짐: \(obj.keys)")
        #expect(obj.count == 2)
        #expect(obj.get("a") == .present(.null))

        // 대조군 — 실제로 지우면 그때야 부재가 된다.
        let removed = obj.remove("a")
        #expect(removed)
        #expect(!obj.contains("a"))
        #expect(obj.get("a") == .absent)
        #expect(obj.count == 1)

        // mint 경로도 같다 — `setNull` 은 키를 지우는 것이 아니라 null 값으로 두는 것이다.
        obj.setNull("c")
        #expect(obj.contains("c"))
        #expect(obj.get("c") == .present(.null))
        #expect(CanonJSON.encode(.object(obj), .compact) == Array(#"{"b":2,"c":null}"#.utf8))
    }
}
