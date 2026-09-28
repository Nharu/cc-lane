import Darwin

/// 설정 디렉터리 하나의 생존 판정.
///
/// **읽는 규칙: `.idle` 만 허용하고 `.live` 와 `.undeterminable` 은 거부한다.** 판정불가는
/// 「0 이 증명되지 않음」이며 절대 0 이 아니다. 그래서 이 타입에는 수치 접근자가 없고, 수에 닿는
/// 길은 `switch` 로 `.live` 나 `.undeterminable` 안의 `counted` 에 이르는 것뿐이다.
enum DirLiveness: Sendable, Equatable {
    /// 표를 읽었고, 범위 안의 모든 프로세스가 귀속됐으며, 이 경로로 해석되는 센 프로세스가 없다.
    case idle(resolvedPath: String)
    /// 범위 안의 모든 프로세스가 귀속됐고 `counted.count > 0` 개가 이 경로로 해석된다.
    case live(resolvedPath: String, counted: DirUsage)
    /// 0 이 증명되지 않았다 — 표를 읽지 못했거나, 범위 안의 프로세스 하나 이상을 읽거나 귀속하지
    /// 못했거나, 질의 자체를 정규화하지 못했다. **`counted` 는 하한이며 0 과 비교하지 않는다.**
    /// `causes` 는 비어 있지 않다.
    case undeterminable(resolvedPath: String?, counted: DirUsage, causes: [UndeterminedReason])

    /// 디렉터리를 건드려도 된다는 유일한 증명. `.idle` 일 때만 참이다.
    var isProvenIdle: Bool {
        switch self {
        case .idle:
            return true
        case .live, .undeterminable:
            return false
        }
    }
}

/// 한 디렉터리를 쓰는 프로세스의 원문 철자별 내역.
struct DirUsage: Sendable, Equatable {
    /// 철자마다 pid 오름차순. 보고·대조용이며 신호 대상이 아니다. pid 는 한 번만 나타난다.
    let bySpelling: [ConfigDirSpelling: [pid_t]]

    var count: Int {
        bySpelling.values.reduce(0) { $0 + $1.count }
    }

    static let empty = DirUsage(bySpelling: [:])
}

/// 프로세스가 그 디렉터리에 이른 철자.
enum ConfigDirSpelling: Hashable, Sendable {
    /// 환경 블록에 적힌 그대로의 `CLAUDE_CONFIG_DIR`. 키체인 슬롯 접미사가 가공되지 않은 원문
    /// 경로에서 나오므로 다듬지 않고 NFC 정규화도 하지 않는다.
    case explicit(String)
    /// 변수가 없어 기본 디렉터리에 귀속됐다.
    case defaulted
}

enum UndeterminedReason: Sendable, Equatable {
    /// 스냅숏을 읽지 못했다. 센서스 전체에 걸린다.
    case processTableUnreadable(errno: Int32)
    /// 범위 안의 프로세스 하나를 읽거나 귀속하지 못했다. 센서스 전체에 걸린다.
    case process(UndeterminedProcess)
    /// 질의가 절대 경로가 아니다. 이 질의에만 걸린다.
    case queryNotAbsolute
    /// 질의 경로가 없다. 정규화할 수 없는 경로는 철자를 가로질러 유휴임을 증명할 수 없다.
    case queryNonexistent
    /// 질의의 정규화가 `ENOENT`/`ENOTDIR` 이외의 errno 로 실패했다.
    case queryUnresolvable(errno: Int32)
}

struct UndeterminedProcess: Sendable, Equatable {
    let pid: pid_t
    /// 스냅숏의 `p_comm`. 거부 메시지용이다.
    let imageName: String
    let cause: UndeterminedCause
}

enum UndeterminedCause: Sendable, Equatable {
    /// 스냅숏에서 살아 있었고 재확인에서 없음·좀비·시작 시각 변경·`p_comm` 변경.
    case exitedDuringRead
    /// 재확인 자체가 실패했다.
    case kernelEntryUnreadable(errno: Int32)
    /// 후보인데 쓸 수 있는 이미지 경로가 없다. errno 는 언제나 이미지 경로 판독의 것이다.
    case identityUnreadable(errno: Int32)
    /// 다른 사용자의 claude 이미지. 환경을 읽을 수 없다.
    case environmentDenied(uid: uid_t)
    /// 다른 사용자의 node 이미지. claude 인지 가를 argv 를 읽을 수 없다.
    case argumentsDenied(uid: uid_t)
    /// 같은 사용자인데 인자 영역 판독이 실패했고 프로세스는 아직 살아 있다.
    case argumentAreaUnreadable(errno: Int32)
    /// argv 뒤에 아무것도 없다.
    case environmentHidden
    case argumentAreaMalformed
    /// 값이 비었거나 절대 경로가 아니거나 문자 그대로의 `~` 로 시작한다. 기본 귀속에서는 상대
    /// `HOME` 이나 상대 계정 홈.
    case relativeConfigDir
    /// `CLAUDE_CONFIG_DIR` 이나 `HOME` 이 서로 다른 값으로 두 번 나왔다.
    case conflictingDuplicate
    /// 두 키 중 하나의 값이 UTF-8 이 아니다.
    case undecodableValue
    /// 설정 디렉터리의 정규화가 `ENOENT`/`ENOTDIR` 이외의 errno 로 실패했다.
    case resolutionFailed(errno: Int32)
}
