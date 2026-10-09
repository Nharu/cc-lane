import Darwin
import Foundation

// 상주 수명 잠금. 한 사용자에 상주 판정 프로세스가 하나만 있게 한다.
//
// 잠금 파일을 close-on-exec 으로 열고 배타 `flock` 을 비차단으로 예산 동안 다시 시도한다. 얻은 기술자는
// 수명 끝까지 쥔다 — 프로세스가 끝나면 커널이 놓는다. 자식에게 상속되면 자식이 잠금을 쥔 채 남아 다음
// 수명을 막으므로 close-on-exec 은 여는 순간에 건다.

final class LoginFeedLock: Sendable {
    let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    static let retryInterval: Duration = .milliseconds(100)

    /// 예산 안에 얻으면 잠금, 못 얻거나 열지 못하면 nil.
    static func acquire(at url: URL, budget: Duration = LoginFeedSchedule.lockBudget,
                        clock: () -> Duration, sleep: (Duration) -> Void) -> LoginFeedLock? {
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let start = clock()
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return LoginFeedLock(descriptor: fd)
            }
            let failure = errno
            guard failure == EWOULDBLOCK || failure == EINTR, clock() - start < budget else {
                close(fd)
                return nil
            }
            sleep(retryInterval)
        }
    }

    /// 프로덕션 시계와 잠자기로 얻는다.
    static func acquire(at url: URL, budget: Duration = LoginFeedSchedule.lockBudget) -> LoginFeedLock? {
        let origin = ContinuousClock.now
        return acquire(at: url, budget: budget, clock: { origin.duration(to: .now) },
                       sleep: { usleep(useconds_t(loginInterval($0) * 1_000_000)) })
    }

    /// 시험이 같은 프로세스 안에서 잠금을 놓을 때 쓴다. 프로덕션은 놓지 않는다.
    func release() {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
