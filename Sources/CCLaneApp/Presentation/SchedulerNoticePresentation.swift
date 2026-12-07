import Foundation
import CCLaneKit

/// 알림이 닿는 표면.
enum NoticeSurface: Equatable, Sendable {
    /// 배너와 드롭다운의 최근 알림 양쪽.
    case bannerAndMenu
    /// 드롭다운의 최근 알림에만.
    case menuOnly
}

/// 대화형 레인 알림 하나의 표시.
struct SchedulerNoticeText: Equatable, Sendable {
    let surface: NoticeSurface
    let kind: MenuNotice.Kind
    /// 배너 식별자이자 메뉴 항목 id 의 바탕. `scheduler.<사유>[.<키>]` 꼴이다.
    let key: String
    let title: String
    let body: String

    /// 배너. 메뉴 전용이면 `nil`.
    var banner: NotificationContent? {
        switch surface {
        case .bannerAndMenu: return NotificationContent(identifier: key, title: title, body: body)
        case .menuOnly: return nil
        }
    }
}

/// 대화형 레인 알림의 표면 배정과 운영 문구.
///
/// 래치·실패(되돌림·거부·지연)는 배너와 메뉴 양쪽에, 정상 스왑과 창마다 한 번 알림은 메뉴에만 둔다.
/// `switch` 에 `default` 를 두지 않는다 — Kit 이 알림을 하나 더하면 여기서 컴파일 오류가 나 배정을 정하게 된다.
enum SchedulerNoticePresentation {
    static func surface(_ notice: LaneNotice) -> NoticeSurface {
        switch notice {
        case .interactive(let interactive): return surface(interactive)
        case .tickSilent, .runtimeUnavailable: return .bannerAndMenu
        }
    }

    static func surface(_ notice: InteractiveNotice) -> NoticeSurface {
        switch notice {
        case .swapRolledBack, .swapRefusedDrift, .postSwapViolation, .laneLockHeldLong,
             .latched, .stillLatched, .latchNotPersisted, .pendingStalled,
             .accountMoveContractBroken, .accountMoveApprovalsDropped, .accountMoveApprovalFailed:
            return .bannerAndMenu
        case .swapApplied, .noCandidate, .sessionOpen, .laneBoundToUnreserved, .identityMismatch, .storeUnwritable:
            return .menuOnly
        }
    }

    static func text(_ notice: LaneNotice) -> SchedulerNoticeText {
        let surface = surface(notice)
        func make(_ kind: MenuNotice.Kind, _ key: String, _ title: String, _ body: String) -> SchedulerNoticeText {
            SchedulerNoticeText(surface: surface, kind: kind, key: "scheduler.\(key)", title: title, body: body)
        }
        switch notice {
        case .tickSilent(let elapsed):
            return make(.tickSilent, "tick_silent", "스케줄러 틱 멈춤",
                        "자동 스왑 스케줄러의 틱이 \(elapsed)초 동안 시작되지 않았습니다. 앱을 다시 시작해 보세요")
        case .runtimeUnavailable(let reason):
            return make(.runtimeUnavailable, "runtime_unavailable.\(reason)", "자동 스왑을 시작하지 못함",
                        "대화형 레인을 조립하지 못했습니다(\(reason)). 자동 스왑이 꺼져 있습니다")
        case .interactive(let interactive):
            switch interactive {
            case .swapApplied(let from, let to):
                return make(.swapApplied, "swap_applied.\(to)", "자동 스왑", "cc 가 \(from) 에서 \(to) 로 옮겼습니다")
            case .swapRolledBack(let target):
                return make(.swapProblem, "swap_rolled_back.\(target)", "자동 스왑 되돌림",
                            "\(target) 로 옮기다 실패해 원래 계정으로 되돌렸습니다")
            case .swapRefusedDrift(let target):
                return make(.swapProblem, "swap_refused_drift.\(target)", "자동 스왑 되돌림 거부",
                            "\(target) 로 옮기던 중 레인이 바깥에서 바뀌어 되돌리지 않았습니다")
            case .postSwapViolation(let target):
                return make(.swapProblem, "post_swap_violation.\(target)", "스왑 뒤 사용 중 감지",
                            "\(target) 로 옮긴 뒤 레인이나 대상 계정이 쓰이고 있었습니다. 되돌리지 않습니다")
            case .laneLockHeldLong:
                return make(.swapDelayed, "lane_lock_held_long", "레인 잠금 대기",
                            "다른 프로세스가 레인 잠금을 오래 쥐고 있어 자동 스왑이 기다립니다")
            case .latched(let incident, let kind):
                return make(.latched, "latched.\(incident.uuidString)", "자동 스왑 정지",
                            "\(latchKindName(kind)) — 확인 전까지 자격증명 작업을 멈춥니다. 메뉴에서 해제하세요")
            case .stillLatched(let incident, let kind):
                return make(.latched, "still_latched.\(incident.uuidString)", "자동 스왑 정지 중",
                            "\(latchKindName(kind)) — 앞선 정지가 풀리지 않았습니다. 메뉴에서 해제하세요")
            case .latchNotPersisted(let incident):
                return make(.latched, "latch_not_persisted.\(incident.uuidString)", "정지 기록 실패",
                            "자동 스왑 정지를 디스크에 남기지 못했습니다. 앱을 다시 시작하면 정지가 사라집니다")
            case .pendingStalled(let target):
                return make(.swapDelayed, "pending_stalled.\(target)", "자동 스왑 지연",
                            "\(target) 로의 스왑 요청이 시작되지 않거나 결과가 오지 않습니다")
            case .noCandidate:
                return make(.swapHeld, "no_candidate", "옮길 계정 없음", "자동 스왑할 후보 계정이 없습니다")
            case .sessionOpen:
                return make(.swapHeld, "session_open", "세션 사용 중", "레인이 쓰이고 있어 자동 스왑을 미룹니다")
            case .laneBoundToUnreserved(let slug):
                return make(.swapHeld, "lane_bound_to_unreserved.\(slug)", "예약 밖 계정에 묶임",
                            "cc 가 대화형 예약이 아닌 \(slug) 에 묶여 있어 자동 스왑하지 않습니다")
            case .identityMismatch(let slug):
                return make(.swapHeld, "identity_mismatch.\(slug)", "계정 정체 불일치",
                            "\(slug) 의 레인 문서와 스냅숏 계정이 달라 자동 스왑하지 않습니다")
            case .storeUnwritable:
                return make(.storeUnwritable, "store_unwritable", "스케줄러 상태 저장 실패",
                            "스케줄러 타이밍 봉투를 쓰지 못했습니다")
            case .accountMoveContractBroken(let version):
                return make(.accountMoveApproval, "account_move_contract_broken.\(version)", "계정 이동 승인 깨짐",
                            "설치된 Claude Code 가 계정 이동 승인을 읽지 않습니다. "
                                + "차용 교체 때 떠 있는 세션에 계정 확인 창이 뜰 수 있습니다")
            case .accountMoveApprovalsDropped(let lane):
                return make(.accountMoveApproval, "account_move_approvals_dropped.\(lane)", "계정 이동 승인 복구",
                            "Claude Code 가 cc-lane 의 계정 이동 승인을 지웠습니다. 다시 써 넣었습니다")
            case .accountMoveApprovalFailed(let lane):
                return make(.accountMoveApproval, "account_move_approval_failed.\(lane)", "계정 이동 승인 쓰기 실패",
                            "계정 이동 승인을 쓰지 못했습니다. "
                                + "이번 교체 뒤 떠 있는 세션에 계정 확인 창이 뜰 수 있습니다")
            }
        }
    }

    /// 래치 해제의 결과. 해제됨은 메뉴에만, 거부와 실패는 양쪽에 둔다. 래치가 아니거나 낡은 사건은 조용히
    /// 넘기므로 `nil` 이다.
    static func release(_ result: LatchRelease, incident: UUID) -> SchedulerNoticeText? {
        let key = "scheduler.release.\(incident.uuidString)"
        switch result {
        case .released:
            return SchedulerNoticeText(surface: .menuOnly, kind: .latchReleased, key: key, title: "자동 스왑 정지 해제",
                                       body: "정지를 풀었습니다. 자동 스왑이 다시 돕니다")
        case .notLatched, .staleIncident:
            return nil
        case .refusedEvidencePersists(let kind):
            return SchedulerNoticeText(surface: .bannerAndMenu, kind: .latched, key: key, title: "해제 거부",
                                       body: "\(latchKindName(kind)) — 증거가 이 프로세스에 남아 있어 풀 수 없습니다")
        case .unreadableLatch:
            return SchedulerNoticeText(surface: .bannerAndMenu, kind: .latched, key: key, title: "해제 실패",
                                       body: "정지 기록 파일을 읽지 못해 풀지 않았습니다")
        case .writeFailed:
            return SchedulerNoticeText(surface: .bannerAndMenu, kind: .latched, key: key, title: "해제 실패",
                                       body: "정지 기록 파일을 지우지 못해 풀지 않았습니다")
        }
    }

    /// 넘쳐서 버린 알림의 메뉴 줄.
    static func dropped(_ count: Int) -> SchedulerNoticeText {
        SchedulerNoticeText(surface: .menuOnly, kind: .noticesDropped, key: "scheduler.notice_dropped",
                            title: "알림 일부 생략", body: "알림이 몰려 \(count)건을 버렸습니다")
    }

    static func latchKindName(_ kind: LatchKind) -> String {
        switch kind {
        case .stuckMutation: return "변형이 멈췄습니다"
        case .sealedOutcome: return "조정자가 봉인됐습니다"
        case .rollbackStateUnknown: return "되돌림 뒤 상태를 알 수 없습니다"
        case .stalledTick: return "스케줄러 틱이 멈췄습니다"
        case .unreadableStore: return "정지 기록을 읽지 못했습니다"
        case .interruptedMutation: return "끊긴 스왑을 판정하지 못했습니다"
        }
    }
}
