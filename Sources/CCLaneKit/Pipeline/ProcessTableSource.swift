import Darwin

/// 커널 프로세스 표의 판독 경계. 센서스의 분류 핵심은 이 프로토콜만 보므로, 시험은 가짜 표로
/// 경합(판독 사이 종료, pid 재사용, 권한 거부)을 결정적으로 만든다.
///
/// 모든 메서드는 실패를 **값으로** 돌려준다. 던지는 경계는 소비자 쪽 접기 한 번으로 실패를
/// 「아무것도 없음」으로 바꾸고, 여기서 그 방향은 살아 있는 디렉터리를 유휴로 읽는 쪽이다.
protocol ProcessTableSource: Sendable {
    /// 표 전체를 한 번에 읽는다. 원자적인 목록이라 「나열된 뒤 첫 판독 전에 사라짐」이 없다.
    func snapshot() -> SnapshotRead
    /// pid 하나의 커널 항목을 다시 읽는다. 판독 사이의 종료·좀비·pid 재사용·exec 를 잡는다.
    func kernelEntry(_ pid: pid_t) -> KernelEntryRead
    /// 해석된 실행 이미지 경로. 다른 사용자의 프로세스에도 동작한다.
    func imagePath(_ pid: pid_t) -> PathRead
    /// 실행 시점의 인자 영역(argc, exec_path, argv, 환경). 같은 사용자의 프로세스만 읽힌다.
    func argumentArea(_ pid: pid_t) -> ArgumentAreaRead
}

/// 프로세스 시작 시각. 재확인이 pid 재사용을 가르는 데 쓰므로 초와 마이크로초를 함께 둔다.
struct ProcessStartTime: Sendable, Equatable {
    let seconds: Int64
    let microseconds: Int32
}

/// 스냅숏의 한 항목.
struct ProcessTableEntry: Sendable, Equatable {
    let pid: pid_t
    /// 커널이 해석된 이미지 이름에서 정한 `p_comm`. argv0 이나 심볼릭 링크 이름이 아니다.
    let imageName: String
    /// 실효 uid(`e_ucred.cr_uid`). 다른 사용자인지는 errno 가 아니라 이 값으로 정한다.
    let uid: uid_t
    let isZombie: Bool
    let start: ProcessStartTime
}

enum SnapshotRead: Sendable, Equatable {
    case entries([ProcessTableEntry])
    case failed(errno: Int32)
}

enum KernelEntryRead: Sendable, Equatable {
    /// 항목이 없다 — 이미 거둬졌다.
    case absent
    /// 끝났고 아직 거둬지지 않았다.
    case zombie
    case alive(imageName: String, start: ProcessStartTime)
    case failed(errno: Int32)
}

enum PathRead: Sendable, Equatable {
    case path(String)
    case failed(errno: Int32)
}

enum ArgumentAreaRead: Sendable, Equatable {
    case bytes(ArgumentArea)
    case failed(errno: Int32)
}

/// 절대 경로를 정규 경로로 푸는 경계. 질의와 프로세스의 설정 디렉터리를 같은 열쇠로 묶는다.
protocol PathResolving: Sendable {
    func resolve(_ absolutePath: String) -> PathResolution
}

enum PathResolution: Sendable, Equatable {
    case resolved(String)
    /// 없는 끝 구성 요소나 없는 부모(`ENOENT`), 또는 일반 파일을 지나는 경로(`ENOTDIR`).
    case nonexistent
    /// 그 밖의 errno(`EACCES`, `ELOOP` 등).
    case failed(errno: Int32)
}

/// 다른 프로세스의 인자 영역 바이트. 환경 전체가 들어 있으므로 어떤 렌더링에도 내용을 보이지
/// 않는다 — 빈 `Mirror` 가 `dump` 와 반영 경로를 막고, 문자열 표현은 바이트 수만 보인다.
struct ArgumentArea: Sendable, Equatable, CustomReflectable, CustomStringConvertible, CustomDebugStringConvertible {
    let bytes: [UInt8]

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    var customMirror: Mirror { Mirror(self, children: [:]) }
    var description: String { "ArgumentArea(\(bytes.count) bytes)" }
    var debugDescription: String { description }
}
