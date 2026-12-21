import Darwin
import Foundation

/// 락 프리미티브 실패 타입.
package enum LockError: Error, Equatable, Sendable {
    case openFailed(errno: Int32)
    case flockFailed(errno: Int32)
    case daemonAlreadyHeld(errno: Int32)
}

package enum LaneLockProbe: Sendable, Equatable { case free, heldByOther }

/// 유계 취득의 결말. **경합은 에러가 아니다** — `flock`은 경합을 `EWOULDBLOCK`으로 알리므로
/// 예산 소진을 throw로 만들면 "락 프리미티브가 고장났다"와 "다른 프로세스가 쥐고 있다"가
/// 한 채널로 뭉개진다. 호출자가 홀더 사이드카를 읽어 실질 fault를 만든다.
package enum LaneLockAcquisition: Sendable, Equatable { case acquired, timedOut }

/// 락 취득 예산이 소진됐을 때 호출자에게 전달되는 홀더 관측값.
/// 전부 **홀더 사이드카에서 읽은 값**이며 우리가 추정한 것이 없다 — 사이드카가 없거나
/// 읽히지 않으면 이 타입 대신 예산 소진 자체를 보고한다(값을 지어내지 않는다).
package struct LaneLockContention: Sendable, Equatable {
    /// 사이드카가 기록한 홀더 pid. **보고 전용이며 시그널 대상이 아니다** —
    /// 사이드카를 읽는 시점에 그 프로세스가 이미 죽어 pid가 재사용됐을 수 있다.
    package let holderPid: pid_t
    /// 홀더가 락을 잡은 시각(사이드카 기록값).
    package let heldSince: Date
    /// 우리가 기다린 예산. 이 값과 `heldSince`의 차이가 곧 "얼마나 오래 막혀 있었는가"다.
    package let waitedFor: Duration

    package init(holderPid: pid_t, heldSince: Date, waitedFor: Duration) {
        self.holderPid = holderPid
        self.heldSince = heldSince
        self.waitedFor = waitedFor
    }
}

/// flock(2) 기반 배제 락. 인스턴스마다 락 경로를 한 번 open()하고 그 open file description을 홀로
/// 소유한다. flock 충돌은 fd가 아니라 open file description 단위이므로, 서로 다른 인스턴스는 다른
/// 프로세스에서든 한 프로세스 안에서든 서로를 막는다. 한 인스턴스를 나눠 쓰는 쪽끼리는 막지 못한다 —
/// 같은 description의 재취득은 성공하는 no-op이라, 그 배제는 인스턴스를 가진 액터의 몫이다.
///
/// 변형 코디네이터는 인스턴스 하나를 오래 두고 변형마다 취득하고, 사용량 수집기의 토큰 갱신은
/// 갱신마다 새 인스턴스를 연다.
package final class LaneLock {
    private let fd: Int32
    private let path: String

    /// 이 락이 보유한 open file description의 기술자.
    ///
    /// **회귀 방어가 이 값을 요구한다.** close-on-exec이 실제로 걸렸는지는 자식이 그 번호를 직접
    /// 들여다봐야 판정되고, 판정 주체가 자식이어야 하는 이유는 상속이 exec 경계에서만 일어나기
    /// 때문이다. 부모에서 `F_GETFD`를 읽는 형태는 플래그가 세워졌다는 것만 말하고 자식이 무엇을
    /// 물려받았는지는 말하지 않는다.
    ///
    /// **시그널 대상도 조작 대상도 아니다** — 자식에게 번호를 건네 상속 여부를 되묻는 용도뿐이다.
    /// 이 fd에 `close`나 `flock`을 직접 거는 것은 락의 수명 계약을 밖에서 깨는 것이다.
    package var descriptor: Int32 { fd }

    /// 이 인스턴스가 보유할 description을 여는 유일한 open(). 없으면 0600 생성. 락을 취득하지는 않는다.
    /// O_CLOEXEC는 open(2) 플래그로 직접 지정한다(fcntl 후처리 아님) — 없으면 락 보유 중 spawn된
    /// 자식이 description을 상속해 부모 사망 후에도 flock이 해제되지 않아 crash-exact가 깨진다.
    package init(vaultDirectory: URL) throws {
        let path = vaultDirectory.appendingPathComponent("cc-lane.lock").path
        let opened = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if opened < 0 { throw LockError.openFailed(errno: errno) }
        self.fd = opened
        self.path = path
    }

    /// 예산 안에서 LOCK_EX를 시도한다. 변형마다 취득한다(프로세스 수명 동안 붙들면 CLI가 영영 변형 못 함).
    ///
    /// **무바운드 취득 API는 두지 않는다.** 두면 watchdog의 데드라인 밖에서 무한히 기다리는 경로가
    /// 남고, 그 대기는 미러에도 감사 로그에도 나타나지 않아 "아무 일도 일어나지 않는" 정체가 된다.
    /// 경합은 `EWOULDBLOCK`이므로 예산 소진은 throw가 아니라 `.timedOut`이고, 그 밖의 errno는
    /// 프리미티브 고장이므로 그대로 던져 호출자가 둘을 가를 수 있게 한다.
    @discardableResult
    package func acquireExclusive(within budget: Duration,
                                  pollInterval: Duration = .milliseconds(20)) throws -> LaneLockAcquisition {
        let deadline = Date().addingTimeInterval(budget.asTimeInterval)
        let sleepMicroseconds = UInt32(max(1, min(pollInterval.asTimeInterval * 1_000_000, 1_000_000)))
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return .acquired }
            let captured = errno
            if captured == EINTR { continue }
            // EAGAIN과 EWOULDBLOCK은 Darwin에서 같은 값이지만, 이름을 둘 다 적어 두는 편이
            // "경합만 유계 대기로 흡수하고 나머지는 던진다"는 의도를 코드에서 읽히게 한다.
            guard captured == EWOULDBLOCK || captured == EAGAIN else {
                throw LockError.flockFailed(errno: captured)
            }
            if Date() >= deadline { return .timedOut }
            usleep(sleepMicroseconds)
        }
    }

    /// LOCK_UN.
    package func release() throws {
        if flock(fd, LOCK_UN) != 0 { throw LockError.flockFailed(errno: errno) }
    }

    /// LOCK_EX|LOCK_NB 탐침 = 진실. 취득 성공 시 즉시 놓고 .free, EWOULDBLOCK이면 .heldByOther.
    ///
    /// 반드시 **fresh open file description**으로 탐침한다. 보유 중인 fd를 재사용하면 같은
    /// description에 대한 재취득이라 rc=0 no-op으로 "성공"하고, 이어지는 LOCK_UN이 **진짜 락을
    /// 해제한다** — 탐침이 자기 락을 조용히 풀어버린다.
    package func probe() -> LaneLockProbe {
        let probeFd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if probeFd < 0 { return .heldByOther }   // 판정 불가 시 보수적으로 점유로 본다
        defer { close(probeFd) }
        if flock(probeFd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(probeFd, LOCK_UN)
            return .free
        }
        return .heldByOther
    }

    /// best-effort close. flock은 crash-exact라 reaper 불요(커널이 홀더 사망 시 해제).
    deinit { close(fd) }
}

package enum DaemonLiveness: Sendable, Equatable { case alive, down }

/// 앱 데몬 단일성 락. 앱은 취득 후 프로세스 수명 동안 보유하고, CLI는 non-blocking 진실 탐침만 한다.
package final class DaemonLock {
    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    /// 앱: 취득 후 프로세스 수명 동안 보유. LOCK_EX|LOCK_NB 실패 시 다른 라이브 데몬 존재 → 두 번째 writer 거부.
    /// fd는 O_CLOEXEC 필수 — 앱 수명 보유 중 자식이 상속하면 kill -9 후에도 락 유지되어 죽은 앱을 .alive로 오보.
    package static func acquireHeld(vaultDirectory: URL) throws -> DaemonLock {
        let path = vaultDirectory.appendingPathComponent("daemon.lock").path
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if fd < 0 { throw LockError.openFailed(errno: errno) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let captured = errno
            close(fd)
            throw LockError.daemonAlreadyHeld(errno: captured)
        }
        return DaemonLock(fd: fd)
    }

    /// CLI: non-blocking 진실 탐침. NB 취득 성공 ⇒ 앱 죽음 ⇒ "마지막 스냅샷, 데몬 다운".
    /// 락 파일을 열 수 없으면 진실을 판정할 수 없으므로 보수적으로 .alive(스냅샷을 최신으로 오인하지 않음).
    package static func probe(vaultDirectory: URL) -> DaemonLiveness {
        let path = vaultDirectory.appendingPathComponent("daemon.lock").path
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if fd < 0 { return .alive }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return .down
        }
        return .alive
    }

    deinit { close(fd) }
}
