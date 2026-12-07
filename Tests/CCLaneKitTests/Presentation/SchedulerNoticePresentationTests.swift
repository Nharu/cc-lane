import Testing
import Foundation
@testable import CCLaneKit

// 대화형 레인 알림의 표면 배정 — 래치·실패는 배너와 메뉴, 정상 스왑과 창마다 한 번 알림은 메뉴만.
@Suite struct SchedulerNoticePresentationTests {
    private static let incident = UUID()

    /// 배정 표. 모든 사례가 한 번씩 나온다.
    private static let table: [(LaneNotice, NoticeSurface)] = [
        (.interactive(.swapApplied(from: "a", to: "b")), .menuOnly),
        (.interactive(.swapRolledBack(target: "b")), .bannerAndMenu),
        (.interactive(.swapRefusedDrift(target: "b")), .bannerAndMenu),
        (.interactive(.postSwapViolation(target: "b")), .bannerAndMenu),
        (.interactive(.laneLockHeldLong), .bannerAndMenu),
        (.interactive(.latched(incident: incident, kind: .stuckMutation)), .bannerAndMenu),
        (.interactive(.stillLatched(incident: incident, kind: .sealedOutcome)), .bannerAndMenu),
        (.interactive(.latchNotPersisted(incident: incident)), .bannerAndMenu),
        (.interactive(.pendingStalled(target: "b")), .bannerAndMenu),
        (.interactive(.noCandidate), .menuOnly),
        (.interactive(.sessionOpen), .menuOnly),
        (.interactive(.laneBoundToUnreserved(slug: "x")), .menuOnly),
        (.interactive(.identityMismatch(slug: "x")), .menuOnly),
        (.interactive(.storeUnwritable), .menuOnly),
        (.interactive(.accountMoveContractBroken(version: "2.1.7")), .bannerAndMenu),
        (.interactive(.accountMoveApprovalsDropped(lane: "cc")), .bannerAndMenu),
        (.interactive(.accountMoveApprovalFailed(lane: "cc")), .bannerAndMenu),
        (.runtimeUnavailable(reason: "scheduler_directory_unavailable"), .bannerAndMenu),
        (.tickSilent(elapsedSeconds: 125), .bannerAndMenu),
    ]

    @Test func everyNoticeHasItsSurface() {
        for (notice, surface) in Self.table {
            #expect(SchedulerNoticePresentation.surface(notice) == surface, "\(notice)")
            let text = SchedulerNoticePresentation.text(notice)
            #expect(text.surface == surface)
            // 배너는 배너+메뉴일 때만 있고, 그 식별자는 메뉴 항목의 바탕과 같다.
            #expect((text.banner != nil) == (surface == .bannerAndMenu))
            #expect(text.key.hasPrefix("scheduler."))
            #expect(!text.title.isEmpty && !text.body.isEmpty)
        }
    }

    /// 조립 실패의 본문은 실패한 사례의 이름을 싣고, 침묵의 본문은 경과 초를 싣는다.
    @Test func bodiesNameTheirCause() {
        let unavailable = SchedulerNoticePresentation.text(.runtimeUnavailable(reason: "legacy_field_rejected"))
        #expect(unavailable.body.contains("legacy_field_rejected"))
        #expect(unavailable.kind == .runtimeUnavailable)
        let silent = SchedulerNoticePresentation.text(.tickSilent(elapsedSeconds: 125))
        #expect(silent.body.contains("125초"))
        let latched = SchedulerNoticePresentation.text(.interactive(.latched(incident: Self.incident,
                                                                             kind: .rollbackStateUnknown)))
        #expect(latched.key == "scheduler.latched.\(Self.incident.uuidString)")
        #expect(latched.kind == .latched)
    }

    /// 계정 이동 승인 알림은 한 종류로 묶이고, 키는 사유와 버전·레인을 싣는다.
    @Test func accountMoveNoticesCarryTheirKeys() {
        let cases: [(InteractiveNotice, String)] = [
            (.accountMoveContractBroken(version: "2.1.7"), "scheduler.account_move_contract_broken.2.1.7"),
            (.accountMoveApprovalsDropped(lane: "cc"), "scheduler.account_move_approvals_dropped.cc"),
            (.accountMoveApprovalFailed(lane: "cc"), "scheduler.account_move_approval_failed.cc"),
        ]
        for (notice, key) in cases {
            let text = SchedulerNoticePresentation.text(.interactive(notice))
            #expect(text.kind == .accountMoveApproval, "\(notice)")
            #expect(text.key == key)
            #expect(text.banner?.identifier == key)
        }
    }

    /// 해제 결과: 해제됨은 메뉴만, 거부·실패는 양쪽, 래치 아님·낡은 사건은 조용하다.
    @Test func releaseResultsFollowTheirSurfaces() {
        let id = UUID()
        #expect(SchedulerNoticePresentation.release(.released, incident: id)?.surface == .menuOnly)
        #expect(SchedulerNoticePresentation.release(.notLatched, incident: id) == nil)
        #expect(SchedulerNoticePresentation.release(.staleIncident(current: UUID()), incident: id) == nil)
        for result in [LatchRelease.refusedEvidencePersists(.stalledTick), .unreadableLatch, .writeFailed] {
            let text = SchedulerNoticePresentation.release(result, incident: id)
            #expect(text?.surface == .bannerAndMenu, "\(result)")
            #expect(text?.banner != nil)
        }
    }

    /// 버린 수의 메뉴 줄은 메뉴에만 있다.
    @Test func droppedLineIsMenuOnly() {
        let line = SchedulerNoticePresentation.dropped(4)
        #expect(line.surface == .menuOnly)
        #expect(line.body.contains("4건"))
    }
}
