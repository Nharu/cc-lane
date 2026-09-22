import Foundation
@testable import CCLaneKit

/// 차등 하네스의 픽스처 로더와 격리 루트 헬퍼.
///
/// `#filePath` 상대로 데이터 파일을 찾는다 — Swift 6 언어 모드에서 `#file` 은 축약 문자열이라
/// 파일시스템 경로가 아니다. 코퍼스는 **읽기만 한다**: 그 디렉터리는 CanonJSON 슬라이스가
/// 소유하며 이 타깃은 소비자다.
enum DifferentialFixtures {
    /// `Tests/` 디렉터리.
    private static let testsRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // Tests/DifferentialTests
        .deletingLastPathComponent()   // Tests

    /// 레포 루트. 소스 레벨 게이트가 엔진 트리를 훑는 데 쓴다.
    static let repositoryRoot: URL = testsRoot.deletingLastPathComponent()

    /// CanonJSON 코퍼스 루트.
    static let canonRoot: URL = testsRoot
        .appendingPathComponent("CCLaneKitTests/Fixtures/CanonJSON", isDirectory: true)

    /// 계정 키 픽스처 루트.
    static let accountKeysRoot: URL = testsRoot
        .appendingPathComponent("CCLaneKitTests/Fixtures/AccountKeys", isDirectory: true)

    /// 커밋된 픽스처 개수의 **하한**.
    ///
    /// **이 타깃에 자체로 둔다.** 개수를 든 `CanonJSONFixtureCounts` 는 다른 테스트 타깃 소속이라
    /// 여기 링크되지 않으므로 재저작이 아니라 필연이다. 하한을 두는 이유는 아래 로더가 실패해도
    /// 던지지 않기 때문이다 — 코퍼스가 사라져도 스윕이 조용히 초록이 된다. 잡아야 하는 사건은
    /// 코퍼스가 줄어드는 한쪽 방향뿐이라 하한이 이 성질의 정확한 형태다.
    enum Counts {
        static let compactCorpus = 51
        static let prettyCorpus = 51
    }

    /// 디렉터리 안의 확장자 일치 파일을 이름순으로.
    static func files(in directory: URL, ext: String) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        return items
            .filter { $0.pathExtension == ext }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func corpusFiles(_ subdirectory: String) -> [URL] {
        files(in: canonRoot.appendingPathComponent(subdirectory, isDirectory: true), ext: "json")
    }

    static func canonText(_ relativePath: String) -> String {
        let data = (try? Data(contentsOf: canonRoot.appendingPathComponent(relativePath))) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// 레인 generation 쓰기 테스트의 기준 문서 바이트.
    static func laneBaseDocumentBytes() throws -> Data {
        try Data(contentsOf: accountKeysRoot.appendingPathComponent("lane-base.claude.json"))
    }

    /// 기준 문서를 파싱한 객체.
    static func laneBaseDocument() throws -> JSONObject {
        guard case .object(let obj) = try CanonJSON.parse(try laneBaseDocumentBytes()) else {
            throw FixtureError.laneBaseNotAnObject
        }
        return obj
    }

    // MARK: - 격리 루트

    /// 픽스처 레인 이름. 어느 레인이 어떤 소비자인지는 정책이라 픽스처가 정하지 않는다 —
    /// 여기서 필요한 것은 **둘 이상의 서로 다른 레인**이라는 사실뿐이다.
    static let fixtureLanes = ["cc", "cci"]

    /// 임시 루트 아래를 겨눈 `EngineEnv` 와 그 정리 클로저.
    ///
    /// **모든 vault 테스트가 이 헬퍼를 거친다.** 그래야 어떤 테스트도 사용자의 실제 자격증명
    /// 디렉터리를 겨눌 수 없다 — 엔진 쪽 방어(루트를 해석하지 않고 주입받는다)를 테스트 쪽에서도
    /// 규율이 아니라 구조로 만든다.
    ///
    /// **세 루트가 전부 한 임시 루트 아래에 있다.** 레인 설정 디렉터리까지 포함해야 위 문단이
    /// 약속하는 격리가 실제로 성립한다 — 그 루트가 봉투 밖에 있으면 그것을 쓰는 코드는 경로를
    /// 따로 받아야 하고, 그 순간 격리는 다시 호출부의 규율이 된다.
    static func makeFixtureEnv(
        lanes: [String] = fixtureLanes
    ) -> (env: EngineEnv, cleanup: () -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-diff-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lanesRoot = root.appendingPathComponent("lanes", isDirectory: true)
        var laneConfigRoots: [String: URL] = [:]
        for lane in lanes {
            laneConfigRoots[lane] = lanesRoot.appendingPathComponent(lane, isDirectory: true)
        }
        let env = EngineEnv(
            vaultRoot: root.appendingPathComponent("vault", isDirectory: true),
            runStateRoot: root.appendingPathComponent("run", isDirectory: true),
            laneConfigRoots: laneConfigRoots
        )
        return (env, { try? FileManager.default.removeItem(at: root) })
    }

    static func withFixtureEnv<T>(
        lanes: [String] = fixtureLanes,
        _ body: (EngineEnv) throws -> T
    ) rethrows -> T {
        let (env, cleanup) = makeFixtureEnv(lanes: lanes)
        defer { cleanup() }
        return try body(env)
    }

    /// 테스트가 쓰는 검증된 slug. 리터럴이 값역을 통과한다는 사실 자체를 한 자리에 고정한다.
    static let workSlug = AccountSlug("work")!

    enum FixtureError: Error, Equatable {
        case laneBaseNotAnObject
    }
}
