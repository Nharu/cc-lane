import Testing
import Foundation
@testable import CCLaneKit

/// 라운드트립 수용 게이트. 정규 코퍼스는 오라클의 정확한 `json.dump/dumps` 호출로 생성돼
/// `encode(parse(b))==b`가 정의상 Python 패리티다. **코퍼스 라운드트립 경로에 한해** raw 토큰
/// 보존 때문에 이스케이퍼·숫자 포매터가 실행되지 않으므로, 그 부분이 골든 벡터와 서로소인
/// 커버리지를 이룬다. (같은 파일의 fuzzer는 값을 mint하므로 이스케이퍼·포매터를 태운다 —
/// 위 주장은 파일 전체가 아니라 코퍼스 테스트에 대한 것이다.)
struct CanonJSONRoundTripTests {
    @Test func prettyCorpusRoundTrips() throws {
        let files = CanonJSONFixtures.files(in: "corpus/pretty", ext: "json")
        #expect(!files.isEmpty, "정규 코퍼스가 비어 있음 — generate.py를 돌렸는지 확인")
        for file in files {
            let original = try Data(contentsOf: file)
            let actual = CanonJSON.encodeToData(try CanonJSON.parse(original), .pretty)
            #expect(actual == original, "pretty 라운드트립 불일치: \(file.lastPathComponent)")
        }
    }

    @Test func compactCorpusRoundTrips() throws {
        let files = CanonJSONFixtures.files(in: "corpus/compact", ext: "json")
        #expect(!files.isEmpty)
        for file in files {
            let original = try Data(contentsOf: file)
            let actual = CanonJSON.encodeToData(try CanonJSON.parse(original), .compact)
            #expect(actual == original, "compact 라운드트립 불일치: \(file.lastPathComponent)")
        }
    }

    /// 초-Int64 정수·float·지수·subnormal·-0.0가 파스→방출 verbatim으로 보존되는지. 방출
    /// 경로가 어떤 수치 타입도 거치지 않음을 확인(초-Int64는 int64Value가 nil).
    @Test func rawNumbersRoundTripVerbatim() throws {
        let tokens = CanonJSONFixtures.text("numbers-raw.tsv")
            .split(separator: "\n").map(String.init)
        #expect(!tokens.isEmpty)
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
        #expect(report.parsed, "라이브 .claude.json 파스 실패 (offset \(report.firstDivergenceOffset ?? -1))")
        // `identical`이 아니어도 진행 집합(`parsed && category ∈ {none, structuralWhitespace}`)이면
        // cosmetic(후행 개행 등)이다. 그 밖은 중단 — 이 파일은 손으로 편집 가능한 실제
        // `~/.claude.json`을 넣는 유일한 테스트라, 중복 키가 있으면 `.byteResidue`로 라우팅된다.
        // 로컬 파일 상태에 따라 갈리므로 여기서는 `parsed`만 강제한다.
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
