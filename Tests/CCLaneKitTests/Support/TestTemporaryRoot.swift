import Foundation

/// 테스트가 임시 픽스처를 만드는 뿌리 디렉터리.
///
/// macOS 의 `FileManager.default.temporaryDirectory` 는 `TMPDIR` 를 따르지 않고 사용자별
/// `/var/folders/…/T` 를 돌려준다. 같은 사용자로 도는 모든 프로세스 — 같은 맥의 자기호스트 CI 러너와
/// 다른 작업 트리에서 도는 테스트 — 가 그 한 디렉터리를 나눠 쓰므로, 그 디렉터리를 세는 누수 가드는
/// 남의 픽스처가 생기고 지워지는 것까지 센다. 환경변수 `CC_LANE_TEST_TMPDIR` 가 비어 있지 않으면 그
/// 디렉터리를 뿌리로 쓰고(없으면 만든다), 없으면 앞과 같이 `FileManager.default.temporaryDirectory`
/// 를 쓴다 — 변수가 없는 로컬 실행의 거동은 바뀌지 않는다.
///
/// **테스트 타깃 셋이 모듈을 공유하지 않아 같은 정의를 타깃마다 한 벌씩 둔다. 셋을 함께 고친다.**
/// 테스트 소스에서 `FileManager.default.temporaryDirectory` 를 직접 부르는 것은 CI 가 막는다 — 한
/// 곳이라도 직접 부르면 그 픽스처가 격리 밖으로 나가 가드가 다시 공유 디렉터리를 보게 된다.
let testTemporaryRoot: URL = {
    guard let path = ProcessInfo.processInfo.environment["CC_LANE_TEST_TMPDIR"], !path.isEmpty else {
        return FileManager.default.temporaryDirectory
    }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    // 심볼릭 링크를 한 번 풀어 둔다. `/private/tmp/…` 같은 경로를 그대로 두면 `standardizedFileURL`
    // 이 실재하는 경로에서만 `/private` 를 떼어, 한 픽스처 안의 경로들이 서로 다른 접두로 갈린다.
    return root.resolvingSymlinksInPath()
}()
