import Foundation

/// 엔진이 쓰는 주입 루트.
///
/// **엔진은 자기 루트를 스스로 해석하지 않는다 — 주입받는다.** 실제 루트를 프로세스 환경에서
/// 읽는 일은 실행 타깃의 조립 지점에만 있고, `EngineGuards` 의 엔진 전용 패턴이 엔진 안에서
/// 그 조회를 막는다. 그래서 이 타입은 편의가 아니라 그 금지의 반대편이다 — 금지만 있고 받을
/// 그릇이 없으면 엔진은 루트를 얻을 방법이 없다.
///
/// 루트를 한 값으로 묶는 이유: 테스트가 임시 디렉터리 하나를 만들어 모든 루트를 그 아래로
/// 겨누면 어떤 엔진 코드도 사용자의 실제 자격증명을 만질 수 없다. 루트를 인자로 흩어 놓으면
/// 그 성질이 호출부마다 다시 지켜져야 하는 규율이 된다.
///
/// **레인 설정 디렉터리가 단일 URL 이 아니라 사상인 이유.** 레인의 정체성은 설정 디렉터리이고,
/// 풀의 바인딩 행은 레인을 이름으로 가리킨다. 이름으로 찾는 사상이면 모르는 이름의 행을 「디렉터리를
/// 모른다」로 답할 수 있고, `vaultRoot` 에서 레인 디렉터리를 거꾸로 유도하지 않아도 된다. 레인 개수는
/// 이 타입에 박히지 않는다.
///
/// 파생 경로는 ``VaultLayout`` 과 ``LaneConfigLayout`` 이 계산한다 — 경로 대수를 값 타입에
/// 넣으면 루트를 바꾸는 것과 레이아웃을 바꾸는 것이 같은 편집이 된다.
package struct EngineEnv: Sendable, Equatable {
    /// 비시크릿 store 의 루트. 프로덕션에서는 레인 설정 디렉터리 아래 `vault` 다.
    package let vaultRoot: URL
    /// 파이프라인 런 상태의 루트.
    package let runStateRoot: URL
    /// 레인 이름 → 그 레인의 설정 디렉터리. 프로덕션에서는 그 레인의 `CLAUDE_CONFIG_DIR` 값이다.
    package let laneConfigRoots: [String: URL]

    package init(vaultRoot: URL, runStateRoot: URL, laneConfigRoots: [String: URL]) {
        self.vaultRoot = vaultRoot
        self.runStateRoot = runStateRoot
        self.laneConfigRoots = laneConfigRoots
    }

    /// 계정 홈에서 레인 `cc` 의 설정 디렉터리 표를 만든다. 홈은 부르는 쪽이 넘긴다.
    ///
    /// 앱·차용 명령·사용량 수집·사용량 발행이 모두 이 표를 쓴다 — 자리마다 따로 만들면 한 자리만 레인이 빠지거나
    /// 어긋나도 드러나지 않고, 그 자리에서만 계정이 레인에 걸리지 않은 것으로 읽힌다.
    package static func laneConfigRoots(accountHome: URL) -> [String: URL] {
        [LaneID.cc.rawValue: accountHome.appendingPathComponent(FeatureSwitch.laneDirectoryName, isDirectory: true)]
    }

    /// 이 봉투가 아는 레인 이름. 이름순이라 열거가 결정적이다.
    package var lanes: [String] { laneConfigRoots.keys.sorted() }

    /// vault 루트의 경로 대수.
    ///
    /// 봉투에서 갈라지는 두 경로 대수를 같은 모양으로 내놓는다 — 레인 쪽만 실행 타깃에 보이면
    /// 상태 봉투의 writer·reader 로 지명된 실행 타깃이 그 파일 경로를 얻을 자리가 없어진다.
    /// 레인 쪽과 달리 이름으로 조회하지 않으므로 실패할 수 없고, 그래서 던지지 않는다.
    /// ``VaultLayout`` 자체는 멤버를 하나만 넓게 두므로 이 접근자가 vault 표면 전체를 여는 것은
    /// 아니다.
    package var vault: VaultLayout { VaultLayout(self) }

    /// 레인의 설정 디렉터리.
    ///
    /// 모르는 레인을 조용히 `nil` 로 흘리지 않고 시끄럽게 실패한다 — 조용한 `nil` 은 호출부가
    /// 기본 경로로 대체하게 만들고, 이 도메인에서 그 기본 경로는 사용자의 실제 홈이다.
    package func laneConfigRoot(_ lane: String) throws(EngineEnvError) -> URL {
        guard let root = laneConfigRoots[lane] else {
            throw .unknownLane(lane, known: lanes)
        }
        return root
    }

    /// 레인 설정 디렉터리의 경로 대수.
    package func laneConfig(_ lane: String) throws(EngineEnvError) -> LaneConfigLayout {
        LaneConfigLayout(root: try laneConfigRoot(lane))
    }
}

/// 주입 봉투에 대한 조회 실패.
package enum EngineEnvError: Error, Equatable, Sendable {
    /// 봉투가 담지 않은 레인을 조회했다. 아는 레인 목록을 함께 실어 진단이 자기완결적이다.
    case unknownLane(String, known: [String])
}

/// 레인 설정 디렉터리 아래 경로를 계산하는 순수 대수. I/O 가 없다.
///
/// ``VaultLayout`` 과 같은 형태로 둔다 — 두 루트 다 이름 계산은 대수가 하고 생성은 하지 않는다.
package struct LaneConfigLayout: Sendable, Equatable {
    /// 레인의 설정 디렉터리.
    package let root: URL

    package init(root: URL) {
        self.root = root
    }

    /// 그 레인의 설정 문서. 17개 계정 스코프 키와 레인 스코프 generation 키가 여기 산다.
    package var documentFile: URL { root.appendingPathComponent(".claude.json") }
}
