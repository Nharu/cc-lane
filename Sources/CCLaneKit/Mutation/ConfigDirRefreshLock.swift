import Dispatch
import Foundation

/// 설정 디렉터리 하나(레인이나 계정)의 CLI 갱신 잠금. 차용·재결속 메커니즘과 사용량 수집기의 토큰
/// 갱신기가 모두 이 헬퍼 하나로 쥐어, 레인 CLI 의 토큰 갱신과 같은 순서·같은 코드로 서로를 막는다.
///
/// 잠금은 두 디렉터리다. 새 잠금은 설정 디렉터리 안의 `.oauth_refresh.lock`, 옛 잠금은 그 디렉터리
/// 실경로 뒤에 `.lock` 을 붙인 것이다. CLI 와 같은 순서(새 → 옛)로 만들고, 해제는 옛 → 새 순이다. 어느
/// 잠금이든 얻지 못하면 이미 잡은 잠금을 푼 뒤 거부를 돌려준다. 자기가 만들지 않은 잠금은 지우지도
/// 인계하지도 않는다.
///
/// cc-lane 이 만든 잠금 디렉터리에는 보유자 표지(``lockHolderAttribute`` 확장 속성, 값은 pid 와 그
/// 프로세스의 시작 epoch 초)를 단다. 디렉터리 안에 파일을 두지 않으므로 레인 CLI 의 `rmdir` 인계는 그대로
/// 동작하고, 확장 속성은 mtime 을 바꾸지 않아 CLI 의 오래됨 판정도 그대로다. 각 잠금을 쥐기 직전, 그
/// 경로에 표지가 있고 보유자의 죽음이 증명되면(``lockHolderIsLive``) 지운다 — 판단 근거는 나이가 아니라
/// 보유자의 죽음이고, 표지가 없거나 해석할 수 없는 잠금은 건드리지 않는다. 남는 경우는 표지를 달기 전
/// 순간의 죽음과 레인 CLI 가 쥔 채 죽은 잠금이며, 이것은 CLI 의 다음 갱신이 인계한다.
enum ConfigDirRefreshLock {
    /// 잠금을 얻지 못한 까닭. 둘을 접지 않는다 — 수집기의 다음 시도 규칙이 둘을 다르게 다룬다.
    enum Refusal: Error, Equatable, Sendable {
        /// 잠금 디렉터리가 이미 있다(`EEXIST`). 레인 CLI 나 다른 cc-lane 변형이 쥐고 있다.
        case alreadyHeld
        /// 그 밖의 이유로 잠금 디렉터리를 만들 수 없다.
        case cannotCreate

        /// 차용 메커니즘의 단계 실패 문구. 경로를 싣지 않는다.
        var reason: String {
            switch self {
            case .alreadyHeld: return "레인 CLI 갱신 잠금이 쥐어져 있다"
            case .cannotCreate: return "레인 CLI 갱신 잠금을 만들 수 없다"
            }
        }
    }

    /// 보유 중 mtime 을 갱신하는 주기. CLI 잠금 라이브러리의 오래됨 판정과 갱신 주기에 맞춰 5초보다 짧다.
    static let keepAliveInterval: Duration = .seconds(4)

    /// 설정 디렉터리 하나의 두 잠금을 쥔다.
    static func acquire(configDir: String) -> Result<Holding, Refusal> {
        let fresh = URL(fileURLWithPath: configDir, isDirectory: true)
            .appendingPathComponent(".oauth_refresh.lock").path
        let legacy = realPath(configDir) + ".lock"
        let freshHold: HeldDirectory
        switch takeLock(fresh) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let hold): freshHold = hold
        }
        switch takeLock(legacy) {
        case .failure(let refusal):
            freshHold.release()
            return .failure(refusal)
        case .success(let legacyHold):
            return .success(Holding(fresh: freshHold, legacy: legacyHold))
        }
    }

    /// 두 잠금을 쥔 채 `body` 를 한다. 해제는 `body` 의 성공·실패와 무관하다. 얻지 못하면 `body` 를 하지 않고
    /// 거부를 돌려준다.
    static func withLock<T>(configDir: String,
                            _ body: (Holding) async throws -> T) async rethrows -> Result<T, Refusal> {
        switch acquire(configDir: configDir) {
        case .failure(let refusal):
            return .failure(refusal)
        case .success(let holding):
            defer { holding.release() }
            return .success(try await body(holding))
        }
    }

    /// 쥔 두 잠금. 해제는 한 번만 효과가 있다.
    final class Holding: @unchecked Sendable {
        private let fresh: HeldDirectory
        private let legacy: HeldDirectory
        private let lock = NSLock()
        private var released = false
        private var keepAlive: (any DispatchSourceTimer)?

        fileprivate init(fresh: HeldDirectory, legacy: HeldDirectory) {
            self.fresh = fresh
            self.legacy = legacy
        }

        /// 두 잠금 디렉터리의 mtime 을 지금으로 갱신한다. 경로가 아직 이 보유의 디렉터리일 때만 한다 —
        /// CLI 가 인계한 잠금의 시각을 바꾸지 않는다.
        func touch() {
            lock.lock()
            defer { lock.unlock() }
            guard !released else { return }
            fresh.touch()
            legacy.touch()
        }

        /// 해제 때까지 `interval` 마다 ``touch()`` 한다. 협력 스레드풀이 포화돼도 제 시각에 돌도록 자기 직렬
        /// 큐 위의 DispatchSource 타이머를 쓴다. 두 번째 호출은 아무것도 하지 않는다.
        func keepAlive(every interval: Duration = ConfigDirRefreshLock.keepAliveInterval) {
            lock.lock()
            defer { lock.unlock() }
            guard !released, keepAlive == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: ConfigDirRefreshLock.keepAliveQueue)
            let seconds = ConfigDirRefreshLock.seconds(interval)
            source.schedule(deadline: .now() + seconds, repeating: seconds)
            source.setEventHandler { [weak self] in self?.touch() }
            source.resume()
            keepAlive = source
        }

        /// 옛 → 새 순으로 푼다. 갱신 타이머도 멈춘다.
        func release() {
            lock.lock()
            defer { lock.unlock() }
            guard !released else { return }
            released = true
            keepAlive?.cancel()
            keepAlive = nil
            legacy.release()
            fresh.release()
        }

        deinit {
            keepAlive?.cancel()
        }
    }

    private static let keepAliveQueue = DispatchQueue(label: "cc-lane.refresh-lock.keepalive")

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    /// 쥔 잠금 디렉터리 하나. 만든 직후의 장치·inode 와 단 보유자 표지를 기억한다.
    fileprivate struct HeldDirectory {
        let path: String
        /// 만든 직후 `lstat` 으로 잰 장치와 inode. 재지 못했으면 `nil` 이고, 그때는 확인 없이 지운다.
        let identity: (device: dev_t, inode: ino_t)?
        let mark: String?

        /// 경로가 아직 이 보유의 디렉터리인가.
        var isOwn: Bool {
            guard let identity else { return true }
            var now = stat()
            return lstat(path, &now) == 0 && now.st_dev == identity.device && now.st_ino == identity.inode
                && ConfigDirRefreshLock.holderMark(path) == mark
        }

        func touch() {
            guard identity != nil, isOwn else { return }
            _ = utimes(path, nil)
        }

        /// 경로가 아직 이 보유의 디렉터리일 때만 지운다. 보유가 길어져 레인 CLI 가 잠금을 인계했으면 그
        /// 자리의 디렉터리는 CLI 의 것이라 지우지 않는다.
        func release() {
            guard isOwn else { return }
            _ = rmdir(path)
        }
    }

    /// 잠금 디렉터리를 만든다.
    private static func takeLock(_ path: String) -> Result<HeldDirectory, Refusal> {
        reclaimIfHolderDied(path)
        guard mkdir(path, 0o700) != 0 else {
            var made = stat()
            let identity = lstat(path, &made) == 0 ? (device: made.st_dev, inode: made.st_ino) : nil
            return .success(HeldDirectory(path: path, identity: identity, mark: markHolder(path)))
        }
        return .failure(errno == EEXIST ? .alreadyHeld : .cannotCreate)
    }

    /// cc-lane 이 만든 갱신 잠금의 보유자 표지 — 잠금 디렉터리의 확장 속성 이름.
    static let lockHolderAttribute = "cc-lane.app.refresh-lock-holder"

    /// 표지의 보유자가 살아 있는지. 죽었다고 판정하는 것은 pid 가 없거나, 시작 시각을 알 수 있고 표지의
    /// 것과 다를 때(pid 재사용)뿐이다. 표지를 해석할 수 없거나 시작 시각을 모르면 살아 있다 — 죽음을 증명할
    /// 근거가 없고, 틀리는 방향이 「쥐어진 잠금 아래에서 레인 슬롯을 씀」이다.
    static func lockHolderIsLive(_ mark: String, probe: any ProcessProbing) -> Bool {
        let fields = mark.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 2, let pid = pid_t(fields[0]), pid > 0, let started = Int64(fields[1]) else {
            return true
        }
        guard probe.isAlive(pid) else { return false }
        guard let actual = probe.startEpochSecond(of: pid) else { return true }
        return actual == started
    }

    /// 쥔 잠금에 이 프로세스를 보유자로 적고, 단 표지를 돌려준다. 실패해도 잠금은 쥔 것이므로 그대로 간다 —
    /// 그 잠금만 회수 대상이 되지 못하고, 돌려주는 값은 `nil` 이다.
    private static func markHolder(_ path: String) -> String? {
        let pid = getpid()
        guard let started = SystemProcessProbe().startEpochSecond(of: pid) else { return nil }
        let mark = "\(pid) \(started)"
        let value = Array(mark.utf8)
        guard setxattr(path, lockHolderAttribute, value, value.count, 0, XATTR_NOFOLLOW) == 0 else { return nil }
        return mark
    }

    /// 경로의 보유자 표지. 디렉터리가 없거나 표지가 없으면 `nil`.
    fileprivate static func holderMark(_ path: String) -> String? {
        var buffer = [UInt8](repeating: 0, count: 64)
        let size = getxattr(path, lockHolderAttribute, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return nil }
        return String(decoding: buffer.prefix(size), as: UTF8.self)
    }

    /// 보유자가 죽은 cc-lane 의 잠금을 지운다. 확인과 지우기 사이에 디렉터리가 바뀌었으면(inode·표지)
    /// 아무것도 하지 않는다. 비어 있지 않은 디렉터리는 `rmdir` 이 지우지 않는다.
    private static func reclaimIfHolderDied(_ path: String) {
        var before = stat()
        guard lstat(path, &before) == 0, before.st_mode & S_IFMT == S_IFDIR,
              let mark = holderMark(path), !lockHolderIsLive(mark, probe: SystemProcessProbe())
        else { return }
        var again = stat()
        guard lstat(path, &again) == 0, again.st_dev == before.st_dev, again.st_ino == before.st_ino,
              holderMark(path) == mark
        else { return }
        _ = rmdir(path)
    }

    /// POSIX 실경로. 얻지 못하면 주어진 경로다 — 레인 CLI 가 옛 잠금 경로를 정하는 방식과 같다.
    /// Foundation 의 심볼릭 링크 풀이는 `/private` 접두를 지워 실경로와 달라지므로 쓰지 않는다.
    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
