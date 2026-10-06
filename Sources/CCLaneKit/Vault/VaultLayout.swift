import Foundation

/// vault 아래 경로를 계산하는 순수 대수. `EngineEnv` 하나만 받고 I/O 를 하지 않는다.
///
/// 경로 이름은 동결 도구와의 소유권 분리표에서 온다 — 두 도구는 서로의 영역을 건드리지 않으며,
/// 그 분리는 위생 문제가 아니라 세 가지 독립적 부패 경로를 막는 것이다.
/// **타입만 `package` 이고 멤버는 하나만 넓다.** 접근 수준 규칙이 「두 실행 타깃이 불러야 하는
/// 시그니처에 등장하는 심벌만 `package`」이므로 넓히는 집합은 설계가 실제로 지명한 소비자에서
/// 온다 — 상태 봉투(`state.json`)의 writer 는 앱이고 reader 는 최소 CLI 와 사람이며, 그 경로를
/// 아는 자리가 이 타입의 ``stateFile`` 하나다. 나머지 경로(풀 파일·계정 스냅샷·백업·락 둘·로그)의
/// 소비자는 전부 엔진 안이고, 이니셜라이저도 넓히지 않는다 — 실행 타깃은 이 값을 스스로 만들지
/// 않고 ``EngineEnv/vault`` 봉투에서 받는다. 전부 넓히면 이 슬라이스가 방금 세운 소유권 분리가
/// 그 자리에서 사라진다.
package struct VaultLayout: Sendable, Equatable {
    let env: EngineEnv

    init(_ env: EngineEnv) {
        self.env = env
    }

    /// vault 루트. `0700` 으로 생성된다.
    var root: URL { env.vaultRoot }
    /// 풀 파일 — 신원·자격증명 핸들·라이브 바인딩 인덱스.
    var poolFile: URL { root.appendingPathComponent("pool.json") }
    /// 계정 스냅샷 디렉터리.
    var accountsDir: URL { root.appendingPathComponent("accounts", isDirectory: true) }
    /// 엔진 소유 백업 디렉터리. **이름을 상수로 조립한다** — 동결 도구가 같은 이름의 자기
    /// 디렉터리를 갖고 있어 그 경로 문면은 엔진 소스에서 금지돼 있고, 금지의 진단문이 지시하는
    /// 형태가 정확히 이 조립이다.
    var backupDir: URL { root.appendingPathComponent(Self.backupDirName, isDirectory: true) }
    /// 레인 변형 전 구간을 감싸는 락 파일.
    var laneLockFile: URL { root.appendingPathComponent("cc-lane.lock") }
    /// 데몬 단일 인스턴스 락 파일.
    var daemonLockFile: URL { root.appendingPathComponent("daemon.lock") }
    /// 감사 로그.
    var logFile: URL { root.appendingPathComponent("cc-lane.log.jsonl") }
    /// 차용의 홈 슬러그 파일. 차용 바인딩만 남고 기록이 사라졌을 때 복구가 홈을 여기서 찾는다.
    var homeAdoptionFile: URL { root.appendingPathComponent("borrow-home.json") }
    /// 표현 계층이 읽는 상태 봉투. `0600`.
    ///
    /// 이 타입에서 유일하게 `package` 인 멤버다 — 이 파일의 writer(앱)와 reader(최소 CLI, 사람)가
    /// 둘 다 실행 타깃이라 그 경로가 엔진 밖에서 보여야 하고, 보이지 않으면 실행 타깃이 경로를
    /// 직접 적게 되어 이 타입이 존재하는 이유가 규율로 내려앉는다.
    package var stateFile: URL { root.appendingPathComponent("state.json") }

    /// 계정 스냅샷 파일. 17키 스냅샷 하나가 계정 하나에 대응한다.
    ///
    /// slug 를 문자열이 아니라 ``AccountSlug`` 로 받는다 — `appendingPathComponent` 는 `..` 를
    /// 정규화하지 않으므로, 검증되지 않은 문자열을 받으면 이 함수가 vault 밖을 겨눌 수 있다.
    func snapshotFile(slug: AccountSlug) -> URL {
        accountsDir.appendingPathComponent("\(slug.rawValue).keys.json")
    }

    /// 부트스트랩이 만드는 디렉터리 전부. **순서가 계약이다** — 루트를 먼저 만들어야 자식이
    /// 중간 디렉터리로 딸려 생성되면서 기본 모드를 물려받는 일이 없다.
    var directories: [URL] { [root, accountsDir, backupDir] }

    static let backupDirName = "backups"
    /// 디렉터리 모드. vault 는 시크릿이 아닌 자료만 담지만 그 자료가 어느 계정이 어느 레인에
    /// 묶여 있는지를 드러내므로 소유자 전용으로 둔다.
    static let directoryMode = 0o700
    /// 파일 모드.
    static let fileMode = 0o600
}
