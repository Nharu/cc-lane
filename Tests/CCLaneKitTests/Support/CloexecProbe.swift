import Darwin
import Foundation

/// 자식이 특정 기술자를 상속했는지 **자식 안에서** 판정하는 python3 헬퍼.
///
/// 부모에서 `F_GETFD`를 읽는 형태로는 이 성질을 잴 수 없다 — 그것은 플래그가 세워졌다는 사실만
/// 말하고 exec 경계 너머에 무엇이 남았는지는 말하지 않는다.
///
/// **자식을 Foundation `Process`로 띄우면 이 판정은 원리적으로 실패할 수 없다.** Darwin의
/// `Process`는 `posix_spawn`에 `POSIX_SPAWN_CLOEXEC_DEFAULT`를 걸어 표준 스트림 밖의 모든 fd를
/// 자식에서 닫으므로 상속 자체가 일어나지 않고, 그러면 `O_CLOEXEC`을 전량 지워도 초록인 테스트가
/// 된다. `ProcessGroupSpawner`도 같은 플래그를 세우므로 그 스포너로 띄워도 마찬가지다. 기술자
/// 자신의 `FD_CLOEXEC`을 재려면 상속을 막지 않는 테스트 전용 경로 `InheritingSpawn`으로 띄우고,
/// 프로덕션 스포너가 상속을 막는다는 성질은 그 스포너로 띄워 따로 잰다 — 앞의 것이 대조군이다.
///
/// 판정은 두 단계다. `F_GETFD`가 실패하면 그 번호는 자식에 없다(주 단언). 성공하면 번호가 살아
/// 있다는 뜻일 뿐 — 무관한 파일이 같은 번호를 차지했을 수 있다 — 이므로 `fstat`의
/// `st_dev`/`st_ino` 쌍으로 그것이 우리 락 파일인지 확인한다(오탐 방어). `F_GETPATH` 문자열
/// 비교는 쓰지 않는다.
enum CloexecProbe {
    /// 판정 결과 어휘. 자식이 stdout 한 줄로 낸다.
    static let notInherited = "NOT_INHERITED"
    static let inherited = "INHERITED"
    static let otherFile = "OTHER_FILE"

    static let script = """
    import sys, os, fcntl
    fd = int(sys.argv[1]); dev = int(sys.argv[2]); ino = int(sys.argv[3])
    try:
        fcntl.fcntl(fd, fcntl.F_GETFD)
    except OSError:
        sys.stdout.write("NOT_INHERITED\\n"); sys.stdout.flush(); sys.exit(0)
    st = os.fstat(fd)
    if st.st_dev == dev and st.st_ino == ino:
        sys.stdout.write("INHERITED\\n")
    else:
        sys.stdout.write("OTHER_FILE\\n")
    sys.stdout.flush()
    """

    /// 스크립트를 tmp에 실체화한다. `trash`에 등록해 스위트가 끝나면 함께 지운다 —
    /// 등록하지 않으면 실행마다 파일이 하나씩 쌓인다.
    static func materialize(trash: FixtureTrash? = nil) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-cloexec-\(UUID().uuidString).py")
        try Data(script.utf8).write(to: url)
        trash?.track(url)
        return url
    }

    /// 경로의 `st_dev`/`st_ino`를 십진 문자열로. 자식이 같은 번호에서 본 파일이 이 파일인지
    /// 대조하는 기준값이며, 그대로 argv에 실린다.
    static func identity(ofPath path: String) -> (dev: String, ino: String)? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return (String(info.st_dev), String(info.st_ino))
    }

    /// 열린 기술자의 `st_dev`/`st_ino`. 경로가 없는 파이프를 대조할 때 쓴다.
    static func identity(ofDescriptor fd: Int32) -> (dev: String, ino: String)? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        return (String(info.st_dev), String(info.st_ino))
    }
}
