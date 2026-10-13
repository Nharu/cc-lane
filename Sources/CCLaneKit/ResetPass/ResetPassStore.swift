import Darwin
import Foundation

/// 리셋권 기록 판독·변형의 실패.
///
/// 어떤 케이스도 자격 정보나 조직 식별자를 싣지 않는다 — 싣는 것은 경로·id·사유 토큰뿐이다.
package enum ResetPassError: Error, Equatable, Sendable {
    /// 기록 파일을 읽지 못했거나 JSON 이 아니다.
    case unreadable(path: String, reason: String)
    /// 기록이 검사를 통과하지 못한다. 어떤 변형도 얹지 않는다.
    case invalid(path: String, violations: [ResetPassViolation])
    /// 변형 결과가 검사를 통과하지 못해 쓰지 않았다. 파일은 그대로다.
    case wouldViolate([ResetPassViolation])
    /// 다른 프로세스가 기록 락을 쥐고 놓지 않았다.
    case lockTimedOut(path: String)
    case lockFailed(path: String, errno: Int32)
    case store(path: String, StoreError)
    case directoryUnavailable(path: String, reason: String)
    /// 그 id 의 리셋권이 기록에 없다.
    case unknownPass(String)
    /// 그 계정에 고를 수 있는 보유 리셋권이 없다. 종류로 좁혔으면 그 종류를 싣는다.
    case noHeldPass(account: String, kind: String?)
    /// 지정한 리셋권이 이미 쓰였거나 만료됐다.
    case passNotHeld(String)
    /// 지정한 리셋권이 다른 계정의 것이다.
    case passAccountMismatch(pass: String, account: String)
    /// 겹치지 않는 새 id 를 만들지 못했다.
    case idExhausted
}

/// 리셋권 기록 파일 판독의 결과.
package enum ResetPassRead: Equatable, Sendable {
    /// 파일이 없다. 사람이 아직 리셋권을 하나도 적지 않은 정상 상태다.
    case absent
    /// 읽었고 검사를 통과했다.
    case present(ResetPassRecord)
    /// 읽지 못했거나 JSON 이 아니거나 검사를 통과하지 못했다.
    case unreadable(reason: String)
}

/// 리셋권 기록 파일(`reset-passes.json`)의 판독과 원자적 기록.
///
/// ``InventoryStore`` 의 패턴을 그대로 따른다. 읽기-변형-쓰기 전체를 같은 디렉터리의 락 파일에 대한 `flock`
/// 아래에서 한다 — 메뉴바와 CLI 가 동시에 표시해도 서로의 변경을 지우지 않게. 쓰기 직전에 결과 문서를 검사하고
/// 위반이 하나라도 있으면 쓰지 않는다. 판독(``read()``)은 락을 잡지 않는다 — 쓰기가 원자적이라 늘 온전한
/// 파일을 읽는다.
///
/// 쓸 때마다 사용되었거나 만료된 지 90일이 지난 항목을 정리한다.
package struct ResetPassStore: Sendable {
    package let file: URL
    var lockBudget: Duration = .seconds(5)
    /// 새 리셋권 id 의 생성기. 시험이 고정 값을 넣는다.
    var makeID: @Sendable () -> String = ResetPassStore.randomID

    package init(file: URL) {
        self.file = file
    }

    init(file: URL, lockBudget: Duration = .seconds(5), makeID: @escaping @Sendable () -> String) {
        self.file = file
        self.lockBudget = lockBudget
        self.makeID = makeID
    }

    var lockFile: URL { file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).lock") }

    /// 끝난 항목을 지우기까지의 유예(초).
    static let retentionSeconds: Int64 = 90 * 86_400
    /// 겹치지 않는 id 를 찾는 시도 횟수.
    static let idAttempts = 16

    // MARK: 판독

    package func read() -> ResetPassRead {
        let data: Data
        do {
            guard let read = try StoreIO.readData(at: file) else { return .absent }
            data = read
        } catch {
            return .unreadable(reason: "읽기 실패: \(error)")
        }
        let root: JSONValue
        do {
            root = try CanonJSON.parse(data)
        } catch {
            return .unreadable(reason: "JSON 이 아니다: \(error.reason) @\(error.byteOffset)")
        }
        let violations = ResetPassValidator.violations(of: root)
        guard violations.isEmpty, let draft = ResetPassDraft(root) else {
            return .unreadable(reason: "검사 위반: " + violations.map(\.reason).joined(separator: ","))
        }
        return .present(ResetPassRecord(passes: draft.typed))
    }

    // MARK: 변형

    /// 새 리셋권을 적는다.
    @discardableResult
    package func add(account: String, kind: ResetPassKind, expiresAtEpoch: Int64, note: String?,
                     now: Int64) throws(ResetPassError) -> ResetPass {
        try mutate(now: now) { (draft: inout ResetPassDraft) throws(ResetPassError) -> ResetPass in
            let taken = Set(draft.typed.map(\.id))
            var id: String?
            for _ in 0..<Self.idAttempts {
                let candidate = makeID()
                if !taken.contains(candidate) {
                    id = candidate
                    break
                }
            }
            guard let id else { throw .idExhausted }
            let pass = ResetPass(id: id, account: account, kind: kind, expiresAtEpoch: expiresAtEpoch,
                                 addedAtEpoch: now, usedAtEpoch: nil, note: note)
            draft.passes.append(pass.object)
            return pass
        }
    }

    /// 그 계정의 보유 리셋권 하나를 사용 표시한다.
    ///
    /// id 를 주면 그 리셋권이어야 하고, 주지 않으면 보유 리셋권 가운데 만료가 가장 이른 것(종류를 주면 그
    /// 종류 가운데서)을 고른다.
    @discardableResult
    package func use(account: String, passID: String?, kind: ResetPassKind?,
                     now: Int64) throws(ResetPassError) -> ResetPass {
        try mutate(now: now) { (draft: inout ResetPassDraft) throws(ResetPassError) -> ResetPass in
            let chosen: ResetPass
            if let passID {
                guard let pass = draft.typed.first(where: { $0.id == passID }) else { throw .unknownPass(passID) }
                guard pass.account == account else { throw .passAccountMismatch(pass: passID, account: account) }
                guard pass.isHeld(now: now) else { throw .passNotHeld(passID) }
                if let kind, kind != pass.kind { throw .noHeldPass(account: account, kind: kind.rawValue) }
                chosen = pass
            } else {
                let held = ResetPassRecord(passes: draft.typed).held(account: account, now: now)
                    .filter { pass in kind.map { $0 == pass.kind } ?? true }
                guard let first = held.first else { throw .noHeldPass(account: account, kind: kind?.rawValue) }
                chosen = first
            }
            guard let index = draft.index(of: chosen.id) else { throw .unknownPass(chosen.id) }
            draft.passes[index].set(ResetPassField.usedAt, .mint(now))
            return ResetPass(id: chosen.id, account: chosen.account, kind: chosen.kind,
                             expiresAtEpoch: chosen.expiresAtEpoch, addedAtEpoch: chosen.addedAtEpoch,
                             usedAtEpoch: now, note: chosen.note)
        }
    }

    /// 리셋권의 종류를 바꾼다.
    @discardableResult
    package func setKind(passID: String, kind: ResetPassKind, now: Int64) throws(ResetPassError) -> ResetPass {
        try mutate(now: now) { (draft: inout ResetPassDraft) throws(ResetPassError) -> ResetPass in
            guard let index = draft.index(of: passID), let pass = ResetPass(draft.passes[index]) else {
                throw .unknownPass(passID)
            }
            draft.passes[index].set(ResetPassField.kind, .mint(kind.rawValue))
            return ResetPass(id: pass.id, account: pass.account, kind: kind, expiresAtEpoch: pass.expiresAtEpoch,
                             addedAtEpoch: pass.addedAtEpoch, usedAtEpoch: pass.usedAtEpoch, note: pass.note)
        }
    }

    /// 리셋권 항목을 지운다.
    @discardableResult
    package func remove(passID: String, now: Int64) throws(ResetPassError) -> ResetPass {
        try mutate(now: now) { (draft: inout ResetPassDraft) throws(ResetPassError) -> ResetPass in
            guard let index = draft.index(of: passID), let pass = ResetPass(draft.passes[index]) else {
                throw .unknownPass(passID)
            }
            draft.passes.remove(at: index)
            return pass
        }
    }

    /// 락 아래에서 현재 문서를 변형해 쓴다. 파일이 없으면 빈 문서에서 시작한다.
    ///
    /// `body` 가 던지면 아무것도 쓰지 않는다. `body` 뒤에 끝난 지 90일이 지난 항목을 정리하고, 결과가 검사를
    /// 통과할 때만 쓴다.
    func mutate<T>(now: Int64,
                   _ body: (inout ResetPassDraft) throws(ResetPassError) -> T) throws(ResetPassError) -> T {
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

        var draft: ResetPassDraft
        switch currentDraft() {
        case .absent:
            draft = .empty()
        case .unreadable(let reason):
            throw .unreadable(path: file.path, reason: reason)
        case .invalid(let violations):
            throw .invalid(path: file.path, violations: violations)
        case .present(let existing):
            draft = existing
        }
        let result = try body(&draft)
        Self.prune(&draft, now: now)
        let root = draft.root
        let violations = ResetPassValidator.violations(of: root)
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

    /// 사용되었거나 만료된 지 90일이 지난 항목을 뺀다. 타입으로 읽히지 않는 항목은 건드리지 않는다.
    static func prune(_ draft: inout ResetPassDraft, now: Int64) {
        draft.passes.removeAll { object in
            guard let pass = ResetPass(object), let ended = pass.endedAtEpoch(now: now) else { return false }
            return now - ended >= retentionSeconds
        }
    }

    private enum DraftRead {
        case absent
        case unreadable(String)
        case invalid([ResetPassViolation])
        case present(ResetPassDraft)
    }

    private func currentDraft() -> DraftRead {
        let data: Data
        do {
            guard let read = try StoreIO.readData(at: file) else { return .absent }
            data = read
        } catch {
            return .unreadable("읽기 실패: \(error)")
        }
        let root: JSONValue
        do {
            root = try CanonJSON.parse(data)
        } catch {
            return .unreadable("JSON 이 아니다: \(error.reason) @\(error.byteOffset)")
        }
        let violations = ResetPassValidator.violations(of: root)
        guard violations.isEmpty, let draft = ResetPassDraft(root) else { return .invalid(violations) }
        return .present(draft)
    }

    private func acquire(_ fd: Int32, path: String) throws(ResetPassError) {
        let deadline = Date().addingTimeInterval(lockBudget.resetPassSeconds)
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

    /// `rp-` 뒤에 무작위 소문자 16진 8자리.
    @Sendable static func randomID() -> String {
        let value = UInt32.random(in: .min ... .max)
        let hex = String(value, radix: 16)
        return ResetPassValidator.idPrefix + String(repeating: "0", count: 8 - hex.count) + hex
    }
}

private extension Duration {
    var resetPassSeconds: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
