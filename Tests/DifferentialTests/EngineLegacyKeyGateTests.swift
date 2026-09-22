import Testing
import Foundation
@testable import CCLaneKit

/// 엔진이 레거시 generation 키를 방출하지 않는다는 **소스 레벨** 게이트.
///
/// 런타임 단언과 서로소인 커버리지를 이룬다: 단언은 실행된 경로만 덮고, 이 게이트는 실행되지
/// 않는 경로까지 덮는다. 아직 아무도 부르지 않는 함수가 그 키를 쓰고 있어도 여기서 걸린다.
///
/// **경계는 가드가 실제로 강제하는 것에 맞춘다.** `EngineGuards` 의 넷째 패턴은 엔진 모드에서만
/// 발화하고 매니페스트가 세 테스트 타깃 전부에 테스트 모드를 주므로, 강제되는 경계는 「엔진
/// 타깃 안, 정본 파일 하나만 면제」다. 문서가 그 허용을 오라클 타깃 하나로 좁혀 적은 문언이
/// 있으나 그것은 강제되지 않는 좁힘이며, 강제되지 않는 좁힘을 검사로 되살리면 검사가 가드와
/// 갈라진다. 그래서 이 스위트는 `Tests/` 를 스캔하지 않는다 — 이 파일 자신이 그 리터럴을
/// 담고 있는 것도 같은 경계 덕분이다.
struct EngineLegacyKeyGateTests {
    /// 유일하게 그 리터럴이 허용되는 엔진 파일. 아직 존재하지 않으며, 만들어질 때 이 경로여야
    /// 가드의 carve-out 과 이 검사가 동시에 통과한다.
    private static let carveOutPath = "Sources/CCLaneKit/Generation/LegacyGenerationProbe.swift"
    private static let legacyKey = "ccSwapGeneration"

    @Test func engineSourcesCarryNoLegacyGenerationKeyOutsideTheCarveOut() throws {
        let engineRoot = DifferentialFixtures.repositoryRoot
            .appendingPathComponent("Sources/CCLaneKit", isDirectory: true)
        let files = try Self.swiftFiles(under: engineRoot)
        #expect(!files.isEmpty, "엔진 소스를 하나도 찾지 못했다 — 스캔 배선이 끊겼다")

        var offenders: [String] = []
        for file in files {
            let relative = Self.relativePath(file)
            guard relative != Self.carveOutPath else { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.contains(Self.legacyKey) {
                offenders.append("\(relative):\(number + 1)")
            }
        }
        #expect(offenders.isEmpty,
                "엔진 소스가 레거시 generation 키를 담고 있다: \(offenders.joined(separator: ", "))")
    }

    /// 엔진이 쓰는 키는 레거시 키의 부분열이 아니다 — 위 검사가 레인 키를 오탐으로 세지 않는다는
    /// 사실을 고정한다. 두 이름이 접두를 공유하므로 순진한 부분열 검사가 뒤집힐 수 있는 자리다.
    @Test func theLaneKeyIsNotMatchedByTheLegacyLiteral() {
        #expect(!LaneGenerationWriter.laneKey.contains(Self.legacyKey))
        #expect(LaneGenerationWriter.laneKey != Self.legacyKey)
    }

    /// 엔진 소스가 실제로 레인 키를 담고 있다 — 위 게이트가 「엔진에 generation 코드가 아예
    /// 없어서」 통과하는 것이 아님을 보인다. 공허하게 통과하는 게이트는 게이트가 아니다.
    @Test func theGateIsNotVacuous() throws {
        let writerPath = DifferentialFixtures.repositoryRoot
            .appendingPathComponent("Sources/CCLaneKit/Vault/LaneGenerationWriter.swift")
        let text = try String(contentsOf: writerPath, encoding: .utf8)
        #expect(text.contains(LaneGenerationWriter.laneKey))
        #expect(!text.contains(Self.legacyKey))
    }

    private static func swiftFiles(under root: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil
        ) else {
            return []
        }
        return enumerator.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.path < $1.path }
    }

    private static func relativePath(_ url: URL) -> String {
        let root = DifferentialFixtures.repositoryRoot.path
        guard url.path.hasPrefix(root + "/") else { return url.path }
        return String(url.path.dropFirst(root.count + 1))
    }
}
