import Testing
import Foundation
@testable import CCLaneKit

/// L0 차등 — 커밋된 코퍼스 전체에 대해 `encodeToData(parse(b), mode) == b`.
///
/// 이 레벨의 오라클은 코퍼스 자신이다. 코퍼스는 동결 도구의 정확한 writer 호출로 생성됐으므로
/// 항등 왕복의 바이트 동일성이 곧 Python 패리티다. 불일치가 나면 `RoundTripReport` 의 진단면을
/// 그대로 실어 보고한다 — 나중 레벨의 차등이 확장할 자리가 이 진단면이다.
struct L0CorpusDifferentialTests {
    @Test func compactCorpusIsByteIdentical() throws {
        try sweep(subdirectory: "corpus/compact", mode: .compact,
                  floor: DifferentialFixtures.Counts.compactCorpus)
    }

    @Test func prettyCorpusIsByteIdentical() throws {
        try sweep(subdirectory: "corpus/pretty", mode: .pretty,
                  floor: DifferentialFixtures.Counts.prettyCorpus)
    }

    /// 두 모드가 **같은 문서 집합**을 담는지. 각 파일이 자기 자신과만 왕복하므로 위 두 스윕은
    /// 한쪽 모드가 통째로 사라져도 통과한다. 이름 대조가 그 구멍을 막는다.
    @Test func corpusModePairsAreComplete() throws {
        let compact = DifferentialFixtures.corpusFiles("corpus/compact").map(\.lastPathComponent)
        let pretty = DifferentialFixtures.corpusFiles("corpus/pretty").map(\.lastPathComponent)
        #expect(compact.count >= DifferentialFixtures.Counts.compactCorpus,
                "compact 코퍼스가 \(compact.count)개 — 하한 \(DifferentialFixtures.Counts.compactCorpus)개 미만이다")
        #expect(pretty.count >= DifferentialFixtures.Counts.prettyCorpus,
                "pretty 코퍼스가 \(pretty.count)개 — 하한 \(DifferentialFixtures.Counts.prettyCorpus)개 미만이다")
        #expect(compact == pretty,
                "두 모드의 문서 집합이 다르다 — compact 전용 \(Set(compact).subtracting(pretty).sorted()), pretty 전용 \(Set(pretty).subtracting(compact).sorted())")
    }

    private func sweep(subdirectory: String, mode: EmitMode, floor: Int) throws {
        let files = DifferentialFixtures.corpusFiles(subdirectory)
        #expect(files.count >= floor,
                "\(subdirectory) 코퍼스가 \(files.count)개 — 하한 \(floor)개 미만이다")
        for file in files {
            let original = try Data(contentsOf: file)
            let report = CanonJSON.roundTripCheck(original, mode)
            #expect(report.identical, diagnosis(file: file, report: report))
        }
    }

    /// 실패 메시지. 어느 파일이 어떤 부류로 어느 바이트에서 갈렸는지까지 한 줄에 싣는다 —
    /// 코퍼스가 51개라 파일 이름만으로는 재현에 이르지 못한다.
    private func diagnosis(file: URL, report: RoundTripReport) -> Comment {
        let offset = report.firstDivergenceOffset.map { "\($0.byteOffset)" } ?? "없음"
        let locators = report.divergences.prefix(4).map { divergence in
            let path = divergence.keyPath.map { component -> String in
                switch component {
                case .key(let name): return name
                case .index(let i): return "[\(i)]"
                }
            }.joined(separator: ".")
            return "\(path.isEmpty ? "(루트)" : path)=\(divergence.category)"
        }.joined(separator: ", ")
        return """
            L0 차등 불일치: \(file.lastPathComponent) \
            outcome=\(report.outcome) category=\(report.category) offset=\(offset) [\(locators)]
            """
    }
}
