import Testing
import Foundation
@testable import CCLaneKit

/// 라운드트립 수용 게이트. 정규 코퍼스는 오라클의 정확한 `json.dump/dumps` 호출로 생성돼
/// `encode(parse(b))==b`가 정의상 Python 패리티다. **코퍼스 라운드트립 경로에 한해** raw 토큰
/// 보존 때문에 이스케이퍼·숫자 포매터가 실행되지 않으므로, 그 부분이 골든 벡터와 서로소인
/// 커버리지를 이룬다. (같은 파일의 fuzzer는 값을 mint하므로 이스케이퍼·포매터를 태운다 —
/// 위 주장은 파일 전체가 아니라 코퍼스 테스트에 대한 것이다.)
///
/// **스위트 이름이 계약이다 — 개명하지 말 것.** CI 의 `-c release` 레그는 바이트 충실 스위트를
/// 이름으로 고르고 그 필터가 `CanonJSON(Corpus|Golden)` 이다. 이 스위트가 고정하는 성질
/// (커밋된 코퍼스에 대한 `encode(parse(b)) == b`)이 바로 raw 토큰을 잘라 되붙이는 경로이며
/// 최적화 빌드에서 가장 깨지기 쉬운 쪽이다. 이름에 `Corpus` 가 없으면 릴리스 레그는 골든
/// 스위트만 골라 **이스케이퍼만** 검사하고 왕복 바이트 충실은 한 번도 돌지 않는다 — 그 레그가
/// 존재하는 이유 자체가 검사되지 않는 상태가 된다. 이 이름이 그 필터를 채운다.
/// 여기 딸린 테스트는 전부 바이트 충실 단언이고 타이밍 테스트가 하나도 없으므로, 「타이밍
/// 스위트를 최적화 빌드에서 돌리지 않는다」는 그 레그의 제약도 함께 유지된다.
struct CanonJSONCorpusRoundTripTests {
    @Test func prettyCorpusRoundTrips() throws {
        let files = CanonJSONFixtures.files(in: "corpus/pretty", ext: "json")
        #expect(files.count >= CanonJSONFixtureCounts.prettyCorpus,
                "pretty 코퍼스가 \(files.count)개 — 하한 \(CanonJSONFixtureCounts.prettyCorpus)개 미만이다")
        for file in files {
            let original = try Data(contentsOf: file)
            let actual = CanonJSON.encodeToData(try CanonJSON.parse(original), .pretty)
            #expect(actual == original, "pretty 라운드트립 불일치: \(file.lastPathComponent)")
        }
    }

    @Test func compactCorpusRoundTrips() throws {
        let files = CanonJSONFixtures.files(in: "corpus/compact", ext: "json")
        #expect(files.count >= CanonJSONFixtureCounts.compactCorpus,
                "compact 코퍼스가 \(files.count)개 — 하한 \(CanonJSONFixtureCounts.compactCorpus)개 미만이다")
        for file in files {
            let original = try Data(contentsOf: file)
            let actual = CanonJSON.encodeToData(try CanonJSON.parse(original), .compact)
            #expect(actual == original, "compact 라운드트립 불일치: \(file.lastPathComponent)")
        }
    }

    /// 두 모드 짝 불변식 — **같은 문서 집합을 compact 와 pretty 두 모드로 담는다**.
    ///
    /// 이것이 코퍼스에 의미를 주는 성질인데 위 두 스윕 중 어느 쪽도 그것을 재지 않는다. 각
    /// 파일이 자기 자신과만 왕복하므로, `corpus/pretty` 쪽이 다른 값이나 다른 키 순서로
    /// 드리프트해도 두 스윕이 모두 통과한다. 짝이 통째로 사라져도 마찬가지다.
    ///
    /// 그래서 여기서 둘을 **가로질러** 잰다. 이름 대조는 짝을 잃은 고아를 잡고, 교차 모드 변환
    /// `encodeToData(parse(compact/X), .pretty) == pretty/X` 는 두 파일이 같은 문서임을 잡는다.
    /// 후자는 지금 스위트에 하나도 없는 방향이기도 하다 — 기존 왕복 둘은 파스한 모드로 다시
    /// 방출할 뿐이라 모드 전환 경로를 한 번도 태우지 않는다.
    ///
    /// **이름 대조만 정확 동등이다.** 개수는 하한이지만(성장은 정상), 짝은 어느 쪽으로 어긋나도
    /// 결함이므로 집합 동등이 맞다. 양쪽 목록은 `files(in:ext:)` 가 파일명으로 정렬해 주므로
    /// 배열 동등이 곧 순서 무관 집합 동등이다.
    @Test func corpusModePairsAreCompleteAndConvert() throws {
        let compactFiles = CanonJSONFixtures.files(in: "corpus/compact", ext: "json")
        let prettyFiles = CanonJSONFixtures.files(in: "corpus/pretty", ext: "json")
        #expect(compactFiles.count >= CanonJSONFixtureCounts.compactCorpus,
                "compact 코퍼스가 \(compactFiles.count)개 — 하한 \(CanonJSONFixtureCounts.compactCorpus)개 미만이다")
        #expect(prettyFiles.count >= CanonJSONFixtureCounts.prettyCorpus,
                "pretty 코퍼스가 \(prettyFiles.count)개 — 하한 \(CanonJSONFixtureCounts.prettyCorpus)개 미만이다")

        let compactNames = compactFiles.map(\.lastPathComponent)
        let prettyNames = prettyFiles.map(\.lastPathComponent)
        let compactOnly = Set(compactNames).subtracting(prettyNames).sorted()
        let prettyOnly = Set(prettyNames).subtracting(compactNames).sorted()
        #expect(compactNames == prettyNames,
                "두 모드의 문서 집합이 다르다 — compact 전용 \(compactOnly), pretty 전용 \(prettyOnly)")

        let prettyDir = CanonJSONFixtures.root.appendingPathComponent("corpus/pretty", isDirectory: true)
        var converted = 0
        for file in compactFiles {
            let name = file.lastPathComponent
            guard let expected = try? Data(contentsOf: prettyDir.appendingPathComponent(name)) else {
                Issue.record("compact/\(name) 의 pretty 짝이 없다")
                continue
            }
            let actual = CanonJSON.encodeToData(try CanonJSON.parse(try Data(contentsOf: file)), .pretty)
            #expect(actual == expected, "교차 모드 변환 불일치: \(name)")
            converted += 1
        }
        #expect(converted >= CanonJSONFixtureCounts.compactCorpus,
                "교차 모드로 변환된 문서가 \(converted)개 — 하한 \(CanonJSONFixtureCounts.compactCorpus)개 미만이다")
    }

    /// 초-Int64 정수·float·지수·subnormal·-0.0가 파스→방출 verbatim으로 보존되는지. 방출
    /// 경로가 어떤 수치 타입도 거치지 않음을 확인(초-Int64는 int64Value가 nil).
    @Test func rawNumbersRoundTripVerbatim() throws {
        let tokens = CanonJSONFixtures.text("numbers-raw.tsv")
            .split(separator: "\n").map(String.init)
        #expect(tokens.count >= CanonJSONFixtureCounts.rawNumberTokens,
                "numbers-raw.tsv 토큰이 \(tokens.count)개 — 하한 \(CanonJSONFixtureCounts.rawNumberTokens)개 미만이다")
        for token in tokens {
            let bytes = Array(token.utf8)
            let out = CanonJSON.encode(try CanonJSON.parse(bytes), .compact)
            #expect(out == bytes, "숫자 verbatim 불일치: \(token)")
        }
    }

    /// 라이브 `~/.claude.json` canary — 있을 때만. bare CI에는 구조적으로 부재하므로 skip이지
    /// 실패가 아니다. 읽기 전용, `HOME`은 `EngineGuards`-safe한 ProcessInfo 환경변수로만 조회.
    @Test func liveClaudeJsonCanary() throws {
        guard let home = ProcessInfo.processInfo.environment["HOME"] else { return }
        let path = URL(fileURLWithPath: home).appendingPathComponent(".claude.json")
        guard let original = try? Data(contentsOf: path) else { return }  // skip-when-absent
        let report = CanonJSON.roundTripCheck(original, .pretty)
        #expect(report.parsed,
                "라이브 .claude.json 파스 실패 (offset \(report.firstDivergenceOffset?.byteOffset ?? -1))")
        // 진행 여부는 `isProceedCosmetic`이 정한다. 로컬 파일 상태에 따라 갈리므로 여기서는
        // 파스 성공만 강제한다.
    }

    /// 무작위 구조에 대한 파스/에미터 자기 일관성. 우리 canonical 출력 b에 대해
    /// `encode(parse(b))==b`(idempotence) — 구조 재도출 결정성 + raw 통과를 검증.
    @Test func fuzzRoundTripIdempotence() throws {
        var rng = SeededGenerator(seed: 0xCAFE_BABE)
        for _ in 0..<500 {
            let value = RandomJSON.value(depth: 0, &rng)
            for mode in [EmitMode.compact, .pretty] {
                let bytes = CanonJSON.encode(value, mode)
                let reparsed = try CanonJSON.parse(bytes)
                #expect(CanonJSON.encode(reparsed, mode) == bytes)
            }
        }
    }
}
