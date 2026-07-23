import Testing
import Foundation
@testable import CCLaneKit

/// Python 골든 벡터 — 생성(mint)된 값에 이스케이퍼·숫자 포매터를 발화시켜 Python 출력과
/// 바이트 대조. 라운드트립이 못 잡는 공유 버그(파서·에미터가 서로는 합의하나 Python과
/// 어긋나는 `/`→`\/`, 비ASCII→`\uXXXX`, `1.0`→`1` 등)를 오직 이 골든만 대칭을 깨 잡는다.
struct CanonJSONGoldenTests {
    /// 문자열 이스케이퍼: content → `.mint(String)` → encode(.compact) == `json.dumps`.
    /// C0 전수 + 특수문자(`"`·`\`·`/`·DEL·U+2028/9·비ASCII·emoji) + 무작위.
    @Test func stringEscaperGoldens() throws {
        let ins = CanonJSONFixtures.files(in: "strings", ext: "in")
        #expect(!ins.isEmpty)
        for inFile in ins {
            let content = String(decoding: try Data(contentsOf: inFile), as: UTF8.self)
            let name = inFile.deletingPathExtension().lastPathComponent
            let expected = try Data(contentsOf: inFile.deletingLastPathComponent()
                .appendingPathComponent(name + ".out"))
            let actual = CanonJSON.encodeToData(.mint(content), .compact)
            #expect(actual == expected, "문자열 골든 불일치: \(name)")
        }
    }

    /// Int64 포매터: `.mint(Int64)` → encode == `str(int)`. 경계(0·-1·Int64.max/min) + 무작위.
    @Test func int64Goldens() {
        for line in CanonJSONFixtures.text("ints.tsv").split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2, let value = Int64(parts[0]) else { continue }
            let actual = String(decoding: CanonJSON.encode(.mint(value), .compact), as: UTF8.self)
            #expect(actual == String(parts[1]), "정수 골든 불일치: \(value)")
        }
    }
}
