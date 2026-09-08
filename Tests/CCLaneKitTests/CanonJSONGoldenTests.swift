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
        #expect(ins.count >= CanonJSONFixtureCounts.stringGoldens,
                "문자열 골든이 \(ins.count)개 — 하한 \(CanonJSONFixtureCounts.stringGoldens)개 미만이다")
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
    ///
    /// 파싱 실패 행을 조용히 건너뛰면 픽스처가 비거나 손상됐을 때 단언 0건으로 초록이 된다
    /// (vacuous-green) — 행 파싱 실패는 보고하고, 검증 건수가 0이면 실패시킨다.
    @Test func int64Goldens() {
        var checked = 0
        for line in CanonJSONFixtures.text("ints.tsv").split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2, let value = Int64(parts[0]) else {
                Issue.record("ints.tsv 행 파싱 실패: \(line)")
                continue
            }
            let actual = String(decoding: CanonJSON.encode(.mint(value), .compact), as: UTF8.self)
            #expect(actual == String(parts[1]), "정수 골든 불일치: \(value)")
            checked += 1
        }
        #expect(checked >= CanonJSONFixtureCounts.intGoldens,
                "ints.tsv에서 검증된 케이스가 \(checked)건 — 하한 \(CanonJSONFixtureCounts.intGoldens)건 미만이다")
    }

    /// 민트-키 골든: 공개 `JSONObject.set(name, …)`이 민트한 키 → `emitKey` → 이스케이퍼 경로가
    /// `json.dumps` 바이트와 같은지. 값 문자열 골든과 달리 이 경로는 **키** 방출을 태운다.
    @Test func mintKeyGoldens() throws {
        let ins = CanonJSONFixtures.files(in: "mint-keys", ext: "in")
        #expect(ins.count >= CanonJSONFixtureCounts.mintKeyGoldens,
                "민트-키 픽스처가 \(ins.count)개 — 하한 \(CanonJSONFixtureCounts.mintKeyGoldens)개 미만이다")
        for inFile in ins {
            let key = String(decoding: try Data(contentsOf: inFile), as: UTF8.self)
            let name = inFile.deletingPathExtension().lastPathComponent
            let dir = inFile.deletingLastPathComponent()
            var obj = JSONObject()
            obj.set(key, .mint(Int64(1)))
            for (ext, mode) in [("compact", EmitMode.compact), ("pretty", EmitMode.pretty)] {
                let expected = try Data(contentsOf: dir.appendingPathComponent("\(name).\(ext)"))
                let actual = CanonJSON.encodeToData(.object(obj), mode)
                #expect(actual == expected, "민트-키 골든 불일치: \(name)/\(ext)")
            }
        }
    }
}
