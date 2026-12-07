import Foundation
import os

/// 대화형 스케줄러와 watchdog 이 사람에게 보이는 알림.
package enum InteractiveNotice: Sendable, Equatable {
    // 결과 배너.
    case swapApplied(from: String, to: String)
    case swapRolledBack(target: String)
    case swapRefusedDrift(target: String)
    /// 사후 재확인에서 레인 루트나 대상이 한가하지 않았다. 되돌리지 않는다.
    case postSwapViolation(target: String)
    /// 다른 프로세스가 레인 락을 오래 쥐고 있다.
    case laneLockHeldLong

    // 래치 배너.
    case latched(incident: UUID, kind: LatchKind)
    /// 걸린 채로 load 되었다. 프로세스마다 한 번.
    case stillLatched(incident: UUID, kind: LatchKind)
    /// 사건을 디스크에 남기지 못했다. 사건마다 한 번.
    case latchNotPersisted(incident: UUID)
    /// 받아들인 요청이 시작하지 않거나 결과가 오지 않는다. pending id 마다 한 번.
    case pendingStalled(target: String)

    // 한 창에 한 번.
    case noCandidate
    case sessionOpen
    case laneBoundToUnreserved(slug: String)
    case identityMismatch(slug: String)
    case storeUnwritable

    // 계정 이동 승인. 프로세스마다 (사유, 열쇠) 한 번.
    /// 설치된 Claude Code 가 승인을 읽지 않는다. 실행 파일 열쇠마다 한 번.
    case accountMoveContractBroken(version: String)
    /// 지난번에 쓴 승인이 레인 문서에서 사라져 다시 썼다.
    case accountMoveApprovalsDropped(lane: String)
    /// 승인을 쓰지 못했다. 교체는 그대로 진행했다.
    case accountMoveApprovalFailed(lane: String)
}

/// 알림을 받는 쪽. 합성 루트가 구현한다.
///
/// **게시는 큐에 넣기만 하고 막지 않는다.** 래치 engage 가 게이트 잠금 아래에서 게시하므로, 여기서
/// 막히면 게이트가 함께 막힌다.
package protocol InteractiveNoticeSink: Sendable {
    func post(_ notice: InteractiveNotice)
}

/// 「한 창에 한 번」의 창 하나.
struct NoticeWindow: Sendable, Equatable {
    let account: String
    /// 창 종류 이름(`five_hour`·`seven_day`).
    let kind: String
    /// 리셋 시각을 모를 때의 미끄럼 주기(초).
    let lengthSeconds: Int64
    /// 알려진 리셋 시각. 모르면 `nil`.
    let resetsAt: Int64?

    init(account: String, kind: String, lengthSeconds: Int64, resetsAt: Int64?) {
        self.account = account
        self.kind = kind
        self.lengthSeconds = lengthSeconds
        self.resetsAt = resetsAt
    }
}

/// 알림의 문지기. 결과·래치 배너는 그대로 통과시키고, 창 단위 알림은 원장으로 거른다.
///
/// 원장 열쇠는 리셋 시각이 알려지면 `(알림, 계정, 창 종류, resets_at)` 이고, 모르면 `(알림, 계정,
/// 창 종류)` 마다 창 길이의 미끄럼 주기다. 리셋이 알려지는 순간 앞의 열쇠로 바뀌므로 배너가 많아야
/// 한 번 더 난다. 원장은 봉투에 실려 디스크에 남는다.
final class NoticeGate: Sendable {
    private struct State: Sendable {
        var ledger: [String: Int64] = [:]
        var latched = false
        /// 마지막으로 원장이 바뀐 뒤 아직 저장하지 않았는가.
        var dirty = false
    }

    private let sink: any InteractiveNoticeSink
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(sink: any InteractiveNoticeSink) {
        self.sink = sink
    }

    /// 결과·래치 배너. 거르지 않는다.
    func post(_ notice: InteractiveNotice) {
        sink.post(notice)
    }

    /// 래치가 걸려 있는 동안 창 단위 알림을 내지 않는다.
    func setLatched(_ latched: Bool) {
        state.withLock { $0.latched = latched }
    }

    var isLatched: Bool { state.withLock { $0.latched } }

    /// 창 단위 알림. 게시했으면 true.
    @discardableResult
    func postOncePerWindow(_ notice: InteractiveNotice, name: String, window: NoticeWindow, now: Int64) -> Bool {
        let posted: Bool = state.withLock { s in
            if s.latched { return false }
            let slideKey = "\(name)|\(window.account)|\(window.kind)|slide"
            if let resetsAt = window.resetsAt {
                let resetKey = "\(name)|\(window.account)|\(window.kind)|reset:\(resetsAt)"
                if s.ledger[resetKey] != nil { return false }
                s.ledger[resetKey] = now
                s.ledger[slideKey] = now
                Self.prune(&s.ledger, now: now)
                s.dirty = true
                return true
            }
            guard let anchor = s.ledger[slideKey] else {
                s.ledger[slideKey] = now
                s.dirty = true
                return true
            }
            if now < anchor {
                // 벽시계가 뒤로 갔다. 게시하지 않고 다시 잡는다.
                s.ledger[slideKey] = now
                s.dirty = true
                return false
            }
            guard now - anchor >= window.lengthSeconds else { return false }
            s.ledger[slideKey] = now
            s.dirty = true
            return true
        }
        if posted { sink.post(notice) }
        return posted
    }

    /// 지난 리셋 열쇠를 지운다. 7일보다 오래된 리셋은 다시 볼 일이 없다.
    private static func prune(_ ledger: inout [String: Int64], now: Int64) {
        let horizon = now - 7 * 86400
        for (key, _) in ledger {
            guard let range = key.range(of: "|reset:"),
                  let resetsAt = Int64(key[range.upperBound...]),
                  resetsAt < horizon else { continue }
            ledger[key] = nil
        }
    }

    /// 봉투에 실을 원장.
    func ledger() -> [String: Int64] { state.withLock { $0.ledger } }

    /// 저장해야 할 변경이 있으면 원장을 돌려주고 표지를 지운다.
    func takeDirtyLedger() -> [String: Int64]? {
        state.withLock { s in
            guard s.dirty else { return nil }
            s.dirty = false
            return s.ledger
        }
    }

    /// 봉투에서 읽은 원장으로 시작한다.
    func restore(_ ledger: [String: Int64]) {
        state.withLock { s in
            s.ledger = ledger
            s.dirty = false
        }
    }
}
