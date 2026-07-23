import Testing
import Foundation
@testable import CCLaneKit

/// 라운드트립 수용 게이트. 정규 코퍼스는 오라클의 정확한 `json.dump/dumps` 호출로 생성돼
/// `encode(parse(b))==b`가 정의상 Python 패리티다. raw 토큰 보존 때문에 이 경로는 이스케이퍼·
/// 숫자 포매터를 절대 실행하지 않으므로, 골든 벡터와 서로소인 커버리지를 이룬다.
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
        // identical이 아니어도 cosmetic(후행 개행 등) — parsed만 강제한다.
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
