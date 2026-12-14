import Foundation

/// 늦게 채우는 계정 홈 자리. 레인 핵심은 계정 홈을 스스로 조회하지 않으므로 신호에는 이 자리를 주고, 계정 홈을
/// 받는 쪽이 채운다. 비어 있으면 계약 검사는 실행 파일을 찾지 않는다.
final class AccountMoveHomeSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var home: String?

    init() {}

    func install(_ home: String) {
        lock.withLock { self.home = home }
    }

    var current: String? { lock.withLock { home } }
}

/// 늦게 채우는 알림 자리. 비어 있으면 받은 알림을 버린다.
final class AccountMoveNoticeSlot: InteractiveNoticeSink, @unchecked Sendable {
    private let lock = NSLock()
    private var sink: (any InteractiveNoticeSink)?

    init() {}

    func install(_ sink: any InteractiveNoticeSink) {
        lock.withLock { self.sink = sink }
    }

    var isInstalled: Bool { lock.withLock { sink != nil } }

    /// 게시는 잠금 밖에서 한다.
    func post(_ notice: InteractiveNotice) {
        let sink = lock.withLock { self.sink }
        sink?.post(notice)
    }
}

/// 레인 문서의 계정 이동 승인 쓰기와 설치된 Claude Code 의 승인 계약 검사, 그 감사 기록과 알림을 묶는다.
///
/// 던지지 않는다 — 승인 쓰기가 실패해도 키체인 교체는 그대로 두고 실패만 기록한다. 감사 행에는 토큰, 계정·조직
/// uuid, 경로를 싣지 않는다. 행위자는 조립 지점이 고정한다. 값 복사본은 같은 상태 상자를 나눈다.
struct AccountMoveApprovalSignal: Sendable {
    /// 승인 쓰기의 감사 이벤트 이름.
    static let approvalEvent = "account_move_approval"
    /// 계약 검사의 감사 이벤트 이름.
    static let contractEvent = "account_move_contract"

    /// 아무것도 하지 않는다. 기전의 기본값이다.
    static let disabled = AccountMoveApprovalSignal(sink: nil)

    /// 승인 쓰기 한 번의 결과.
    enum Outcome: String, Sendable, Equatable {
        /// 새 승인을 썼다.
        case written
        /// 바꿀 것이 없었거나 레인 문서가 없다.
        case unchanged
        /// 지난번에 쓴 승인이 사라져 있어 다시 썼다.
        case restored
        /// 볼트 목록이나 레인 문서를 읽지 못했거나 쓰지 못했다.
        case failed
    }

    /// 알림 열쇠 집합과 빈 홈 기록 여부. 프로세스 수명 동안 산다.
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var notified: Set<String> = []
        private var emptyHomeRecorded = false

        /// 처음이면 열쇠를 넣고 true.
        func claim(_ key: String) -> Bool {
            lock.withLock { notified.insert(key).inserted }
        }

        func claimEmptyHome() -> Bool {
            lock.withLock {
                if emptyHomeRecorded { return false }
                emptyHomeRecorded = true
                return true
            }
        }
    }

    private struct Sink: Sendable {
        let snapshots: @Sendable () throws(VaultError) -> [AccountSnapshot]
        let audit: any AuditLogWriting
        let actor: AuditActor
        let home: AccountMoveHomeSlot
        let notices: AccountMoveNoticeSlot?
        let probe: AccountMoveContractProbe
        let queue: DispatchQueue
        let state: State
    }

    private let sink: Sink?

    private init(sink: Sink?) {
        self.sink = sink
    }

    /// - Parameters:
    ///   - snapshots: 볼트의 계정 사본 전부. 목록을 못 읽으면 던진다.
    ///   - home: 계약 검사가 실행 파일 후보를 찾을 계정 홈 자리.
    ///   - notices: 알림 자리. CLI 는 알림을 내지 않으므로 `nil` 이다.
    ///   - probe: 실행 파일 판정기. 판정 기억이 이 인스턴스에 산다.
    ///   - queue: 계약 검사를 돌리는 전용 직렬 큐. 실행 파일을 훑는 동안 그 큐를 쓴다.
    init(snapshots: @escaping @Sendable () throws(VaultError) -> [AccountSnapshot], audit: any AuditLogWriting,
         actor: AuditActor, home: AccountMoveHomeSlot, notices: AccountMoveNoticeSlot?,
         probe: AccountMoveContractProbe = AccountMoveContractProbe(),
         queue: DispatchQueue = DispatchQueue(label: "cc-lane.account-move-contract")) {
        self.init(sink: Sink(snapshots: snapshots, audit: audit, actor: actor, home: home, notices: notices,
                             probe: probe, queue: queue, state: State()))
    }

    // MARK: - 승인 쓰기

    /// 볼트 사본 사이의 모든 순서쌍 승인을 레인 문서에 병합한다. 레인 라이브 슬롯 쓰기 직전에 부른다.
    @discardableResult
    func ensure(lane: LaneID, documentURL: URL) -> Outcome? {
        guard let sink else { return nil }
        let result = Self.apply(snapshots: sink.snapshots, documentURL: documentURL)
        var fields: [String: AuditValue] = [
            "lane": .string(lane.rawValue), "outcome": .string(result.outcome.rawValue), "pairs": .int(result.pairs),
        ]
        if result.outcome == .restored { fields["missing"] = .int(result.missing) }
        sink.audit.append(event: Self.approvalEvent, actor: sink.actor, fields: fields)
        switch result.outcome {
        case .restored:
            notifyOnce(sink, .accountMoveApprovalsDropped(lane: lane.rawValue), key: "dropped|\(lane.rawValue)")
        case .failed:
            notifyOnce(sink, .accountMoveApprovalFailed(lane: lane.rawValue), key: "failed|\(lane.rawValue)")
        case .written, .unchanged:
            break
        }
        return result.outcome
    }

    private static func apply(snapshots: @Sendable () throws(VaultError) -> [AccountSnapshot], documentURL: URL)
        -> (outcome: Outcome, pairs: Int, missing: Int)
    {
        let keys: [String]
        do {
            keys = AccountMoveApprovals.pairKeys(try snapshots())
        } catch {
            return (.failed, 0, 0)
        }
        // 문서가 없는 레인은 로그인 전이다. 떠 있는 세션도 없으므로 쓸 자리가 없다.
        guard FileManager.default.fileExists(atPath: documentURL.path) else { return (.unchanged, keys.count, 0) }
        let document: JSONObject
        do {
            document = try LaneDocumentIO.read(documentURL)
        } catch {
            return (.failed, keys.count, 0)
        }
        let merged = AccountMoveApprovals.merge(into: document, keys: keys)
        guard merged.document != document else { return (.unchanged, keys.count, 0) }
        do {
            try LaneDocumentIO.write(merged.document, to: documentURL)
        } catch {
            return (.failed, keys.count, 0)
        }
        return (merged.missing > 0 ? .restored : .written, keys.count, merged.missing)
    }

    /// 알림 자리가 채워져 있을 때만 (사유, 레인) 열쇠를 쓰고 게시한다 — 자리가 비어 있던 동안의 실패는 채운 뒤
    /// 다시 일어날 때 알린다.
    private func notifyOnce(_ sink: Sink, _ notice: InteractiveNotice, key: String) {
        guard let notices = sink.notices, notices.isInstalled, sink.state.claim(key) else { return }
        notices.post(notice)
    }

    // MARK: - 계약 검사

    /// 설치된 Claude Code 가 승인을 읽는지 검사를 요청한다. 기다리지 않는다.
    ///
    /// 홈 자리가 비어 있으면 실행 파일을 찾지 않고 `unreadable` 행을 프로세스당 한 번 남긴다. 홈이 있으면 전용
    /// 큐에서 훑고, 판정 기억 열쇠가 처음일 때만 행을 남긴다. `broken` 은 그때 알림을 낸다.
    func requestContractCheck() {
        guard let sink else { return }
        guard let home = sink.home.current, !home.isEmpty else {
            if sink.state.claimEmptyHome() {
                sink.audit.append(event: Self.contractEvent, actor: sink.actor,
                                  fields: Self.contractFields(verdict: .unreadable, version: "unknown"))
            }
            return
        }
        sink.queue.async {
            let check = sink.probe.check(home: home)
            guard check.isFirstSight else { return }
            sink.audit.append(event: Self.contractEvent, actor: sink.actor,
                              fields: Self.contractFields(verdict: check.verdict, version: check.version))
            switch check.verdict {
            case .broken:
                sink.notices?.post(.accountMoveContractBroken(version: check.version))
            case .intact, .holdAbsent, .unreadable, .undetermined:
                break
            }
        }
    }

    /// 요청한 계약 검사가 모두 끝날 때까지 호출한 스레드를 멈춘다. 협력 풀 위에서 부르지 않는다.
    func waitForContractChecks() {
        sink?.queue.sync {}
    }

    static func contractFields(verdict: AccountMoveContractVerdict, version: String) -> [String: AuditValue] {
        ["verdict": .string(verdict.rawValue), "version": .string(version)]
    }
}
