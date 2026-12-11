import Darwin
import Foundation

/// 인벤토리 판독·변형의 실패.
///
/// 어떤 케이스도 자격 정보나 조직 식별자를 싣지 않는다 — 싣는 것은 경로·id·사유 토큰·계보 이름뿐이다.
package enum InventoryError: Error, Equatable, Sendable {
    /// 인벤토리 파일을 읽지 못했거나 JSON 이 아니다.
    case unreadable(path: String, reason: String)
    /// 인벤토리가 불변식을 어긴다. 구조 위반이면 어떤 변형도 얹지 않고, 목록도 내지 않는다.
    case invalid(path: String, violations: [InventoryViolation])
    /// 변형 결과가 불변식을 어겨 쓰지 않았다. 파일은 그대로다.
    case wouldViolate([InventoryViolation])
    /// 다른 `cc-lane` 프로세스가 인벤토리 락을 쥐고 놓지 않았다.
    case lockTimedOut(path: String)
    case lockFailed(path: String, errno: Int32)
    case store(path: String, StoreError)
    /// 인벤토리 디렉터리를 만들 수 없다.
    case directoryUnavailable(path: String, reason: String)
    case unknownAccount(String)
    /// `--config-dir` 없이 추가하려는데 id 가 계정 디렉터리 이름으로 쓸 수 없는 값이다.
    case invalidAccountID(String)
    /// 지정한 `config_dir` 가 이미 있는 디렉터리가 아니다(링크 포함).
    case configDirNotADirectory(String)
    /// 계정 디렉터리 준비가 실패했다. 인벤토리는 쓰지 않았다.
    case provisionFailed(path: String, reason: String)
    case nothingToSet
    case retireReserved(String)
    /// 은퇴는 새 임대를 먼저 끊은(`draining`) 계정에만 허용한다.
    case retireNotDraining(id: String, state: String)
    /// 살아 있는 임대나 대기 예약이 그 디렉터리를 겨냥한다. 런과 계보는 임대 기록의 필드다.
    case retireLiveLease(id: String, configDir: String, run: String, lineage: String)
    /// cc-lane 의 살아 있는 실행 임대가 그 계정을 쥐고 있다. `lease` 는 실행 임대 id, `label` 은 그 임대에
    /// 사람이 붙인 이름이다.
    case retireLiveRunnerLease(id: String, configDir: String, lease: String, label: String?)
    /// 임대 표를 판정할 수 없어 은퇴를 거부한다.
    case retireUndecidable(id: String, configDir: String, reason: String)
}

/// 인벤토리 파일의 판독과 원자적 기록.
///
/// 읽기-변형-쓰기 전체를 같은 디렉터리의 락 파일에 대한 `flock` 아래에서 한다 — 동시에 두 번 부른
/// CLI 가 서로의 변경을 지우지 않게. 취득은 유계다(``LaneLock`` 과 같은 이유 — 무계 대기는 멈춘
/// 홀더 앞에서 아무것도 보고하지 않는 정체가 된다).
///
/// **쓰기 직전에 결과 문서를 검사하고 위반이 하나라도 있으면 쓰지 않는다.** 이 기록자가 깨진 인벤토리를
/// 만드는 경로가 없다는 것이 이 타입의 계약이다. 기존 문서가 구조적으로 깨졌으면 어떤 변형도 거부하고,
/// 구조는 멀쩡한데 불변식만 어긴 문서는 변형 결과가 전부 통과할 때만 쓴다 — 예약 계정을 `disabled` 로
/// 되돌리는 변형이 그런 문서의 회복 경로가 된다.
struct InventoryStore: Sendable {
    let file: URL
    let prefix: String
    var lockBudget: Duration = .seconds(5)

    var lockFile: URL { file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).lock") }

    func read() -> InventoryRead {
        let data: Data
        do {
            guard let read = try StoreIO.readData(at: file) else { return .absent }
            data = read
        } catch {
            return .unreadable(reason: "읽기 실패: \(error)")
        }
        do {
            return .present(try CanonJSON.parse(data))
        } catch {
            return .unreadable(reason: "JSON 이 아니다: \(error.reason) @\(error.byteOffset)")
        }
    }

    /// 락 아래에서 현재 문서를 변형해 쓴다. 파일이 없으면 빈 문서에서 시작한다.
    ///
    /// `body` 가 던지면 아무것도 쓰지 않는다. `body` 는 쓰기 전에 되돌릴 수 없는 일(디렉터리 준비)을
    /// 할 수 있으므로, 그런 일을 하기 전에 ``InventoryValidator`` 로 결과를 먼저 검사해야 한다.
    func mutate<T>(_ body: (inout InventoryDraft) throws(InventoryError) -> T) throws(InventoryError) -> T {
        let directory = file.deletingLastPathComponent()
        do {
            try StoreIO.ensureDirectory(at: directory)
        } catch {
            throw .directoryUnavailable(path: directory.path, reason: error.localizedDescription)
        }
        let lockPath = lockFile.path
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if fd < 0 { throw .lockFailed(path: lockPath, errno: errno) }
        defer { close(fd) }
        try acquire(fd, path: lockPath)
        defer { _ = flock(fd, LOCK_UN) }

        var draft: InventoryDraft
        switch read() {
        case .absent:
            draft = .empty()
        case .unreadable(let reason):
            throw .unreadable(path: file.path, reason: reason)
        case .present(let root):
            let structural = InventoryValidator.violations(of: root, prefix: prefix).filter(\.reason.isStructural)
            guard structural.isEmpty, let existing = InventoryDraft(root) else {
                throw .invalid(path: file.path, violations: structural)
            }
            draft = existing
        }
        let result = try body(&draft)
        let root = draft.root
        let violations = InventoryValidator.violations(of: root, prefix: prefix)
        guard violations.isEmpty else { throw .wouldViolate(violations) }
        var bytes = CanonJSON.encode(root, .pretty)
        bytes.append(0x0A)
        do {
            try StoreIO.writeAtomic(Data(bytes), to: file, permissions: .ownerReadWrite)
        } catch let error as StoreError {
            throw .store(path: file.path, error)
        } catch {
            throw .store(path: file.path, .writeFailed(errno: EIO))
        }
        return result
    }

    private func acquire(_ fd: Int32, path: String) throws(InventoryError) {
        let deadline = Date().addingTimeInterval(lockBudget.inventorySeconds)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return }
            let captured = errno
            if captured == EINTR { continue }
            guard captured == EWOULDBLOCK || captured == EAGAIN else {
                throw .lockFailed(path: path, errno: captured)
            }
            if Date() >= deadline { throw .lockTimedOut(path: path) }
            usleep(20_000)
        }
    }
}

private extension Duration {
    var inventorySeconds: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
