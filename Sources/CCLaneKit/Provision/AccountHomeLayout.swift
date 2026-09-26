import Foundation

/// 계정 디렉터리와 공유 원본의 경로 대수. I/O 가 없다.
///
/// 홈은 주입받는다 — 엔진은 자기 루트를 스스로 해석하지 않는다(``EngineEnv`` 와 같은 이유).
/// 시험은 임시 디렉터리를 홈으로 넘기므로 어떤 준비 경로도 사용자의 실제 설정 디렉터리에 닿지
/// 않는다.
///
/// 공유 원본이 홈 바로 아래 `.claude-shared` 인 것은 배치 선택이 아니라 보안 성질이다 — 형제
/// 디렉터리 보호가 `.claude*` 이름 글롭으로 걸려 있어서, 원본이 그 글롭 밖에 있으면 링크를 타고
/// 들어간 쓰기가 보호 밖에 착지한다.
struct AccountHomeLayout: Sendable, Equatable {
    let home: URL

    init(home: URL) {
        self.home = home
    }

    /// 모든 계정 디렉터리가 링크로 가리키는 공유 원본.
    var sharedRoot: URL { home.appendingPathComponent(Self.sharedDirectoryName, isDirectory: true) }

    /// 계정 디렉터리. id 를 문자열이 아니라 ``AccountDirID`` 로 받는다 — `appendingPathComponent`
    /// 는 `..` 를 정규화하지 않으므로 검증되지 않은 문자열은 홈 밖을 겨눌 수 있다.
    func accountDirectory(_ id: AccountDirID) -> URL {
        home.appendingPathComponent(Self.accountDirectoryPrefix + id.rawValue, isDirectory: true)
    }

    /// 공유 항목의 원본 경로.
    func source(_ item: SharedItem) -> URL {
        sharedRoot.appendingPathComponent(item.fileName)
    }

    /// 계정 디렉터리 안에서 그 항목이 놓일 자리.
    func linkLocation(_ item: SharedItem, in id: AccountDirID) -> URL {
        accountDirectory(id).appendingPathComponent(item.fileName)
    }

    /// 링크가 담아야 하는 대상 문자열. **원본의 절대 경로다** — 상대 경로 링크는 계정 디렉터리가
    /// 옮겨지면 조용히 다른 것을 가리키게 되고, 드리프트 판정이 축자 비교라 절대 경로 하나로
    /// 고정해야 판정이 한 가지 뜻을 갖는다.
    func linkTarget(_ item: SharedItem) -> String {
        source(item).path
    }

    static let sharedDirectoryName = ".claude-shared"
    static let accountDirectoryPrefix = ".claude-"
    /// 계정 디렉터리 모드. 그 안에 계정별 설정 문서와 세션 기록이 쌓이므로 소유자 전용이다.
    static let directoryMode = 0o700
}

/// 계정 디렉터리들이 공유 원본에서 링크로 받는 항목. 닫힌 열거다 — 목록 밖의 이름을 링크로
/// 만드는 경로가 없어야 계정별로 남아야 할 파일(설정 문서, 세션 기록)이 공유되는 일이 없다.
enum SharedItem: String, CaseIterable, Sendable {
    case claudeMD
    case skills
    case commands
    case agents
    case plugins
    case settingsJSON

    /// 디렉터리 안의 이름.
    var fileName: String {
        switch self {
        case .claudeMD:     return "CLAUDE.md"
        case .skills:       return "skills"
        case .commands:     return "commands"
        case .agents:       return "agents"
        case .plugins:      return "plugins"
        case .settingsJSON: return "settings.json"
        }
    }
}
