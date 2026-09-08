import Foundation

/// vault 아래 경로를 계산하는 순수 대수. `EngineEnv` 하나만 받고 I/O 를 하지 않는다.
///
/// 경로 이름은 동결 도구와의 소유권 분리표에서 온다 — 두 도구는 서로의 영역을 건드리지 않으며,
/// 그 분리는 위생 문제가 아니라 세 가지 독립적 부패 경로를 막는 것이다.
struct VaultLayout: Sendable, Equatable {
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
    /// 표현 계층이 읽는 상태 봉투. `0600`.
    var stateFile: URL { root.appendingPathComponent("state.json") }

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
