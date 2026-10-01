import Darwin
import Foundation
import CCLaneKit

extension AuditLog {
    /// 회전을 일시적 락 보유자가 사라질 때까지 유계로 다시 부른다.
    ///
    /// `rotateIfNeeded()`는 락 파일을 `LOCK_NB`로 한 번만 시도하고 경합이면 건너뛴다. 그런데 같은
    /// 프로세스의 다른 스레드가 자식을 띄우는 순간에는 **아무도 회전하지 않는데도 경합이 난다** —
    /// `posix_spawn`이 커널 안에서 fd 테이블을 복사한 뒤 exec 에서 닫기까지 자식이 락 파일의 open
    /// file description 을 함께 붙잡으므로, 직전 `append`가 fd 를 닫아도 flock 이 아직 풀리지 않은
    /// 것으로 보인다. `O_CLOEXEC`도 `POSIX_SPAWN_CLOEXEC_DEFAULT`도 이 창을 없애지 못하고, 스위트가
    /// 병렬로 자식을 띄우는 동안 회전 단언이 드물게 빨개진다.
    ///
    /// 그래서 한 번의 호출로 회전이 일어났다고 단언하지 않고, 현재 로그가 임계 아래로 내려갈 때까지
    /// 짧게 다시 부른다. **영구 skip 은 여전히 잡힌다** — 회전이 자기 자신과 충돌하는 결함이면 모든
    /// 재시도가 같은 이유로 건너뛰어 크기가 그대로 남는다.
    func rotateRidingOutTransientHolders(path: URL, threshold: Int, attempts: Int = 50) {
        for _ in 0..<attempts {
            rotateIfNeeded()
            var info = stat()
            let size = stat(path.path, &info) == 0 ? Int(info.st_size) : 0
            if size < threshold { return }
            usleep(2_000)
        }
    }
}
