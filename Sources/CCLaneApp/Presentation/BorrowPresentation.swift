import Foundation
import CCLaneKit

/// 차용 컨트롤러의 틱 보고를 `BorrowDisplay`·`MenuNotice`·`NotificationContent` 로 옮기는 코어와 배너 원장.
///
/// 원장은 앱 메모리에만 있다. 앱이 켜진 뒤 첫 틱에 `borrowed` 기록이 보이면 그 차용을 한 번 알린다. 일회성 사건은
/// 키마다 한 번, 조건 사건은 조건이 새로 설 때 한 번 낸다. 사건은 배너를 먼저 시도하고, 게이트가 게시하지 않은
/// 것과 배너가 아닌 사건만 최근 알림 목록에 들어간다.
struct BorrowPresentation {
    /// 최근 알림 목록이 지니는 수.
    static let noticeLimit = 5
    /// 일회성 최근 알림이 남는 시간.
    static let oneShotLifetime: TimeInterval = 60 * 60
    /// 배선 불가 최근 알림의 id. 배선이 없는 컨트롤러는 끝까지 그대로라 조건으로 남긴다.
    static let wiringUnavailableID = "wiringUnavailable"
    /// 기록 손상 최근 알림의 id. 손상 기록에는 nonce 가 없다.
    static let recordCorruptID = "recordCorrupt"
    /// 정체 조건 표시의 문면. 기간·계정·원인은 싣지 않는다.
    static let stalledTitle = "차용 정체"
    static let stalledBody = "차용 단계가 오래 진행되지 않아 다음 차용이 막혀 있습니다"

    /// 사건 하나.
    struct Event: Equatable, Sendable {
        let notice: MenuNotice
        /// 배너. `nil` 이면 최근 알림만 내는 사건이다.
        let banner: NotificationContent?
        /// 조건 사건이면 참이다. 조건이 서 있는 동안 최근 알림에 남는다.
        let isCondition: Bool
    }

    /// 보고 하나를 옮긴 결과. 사건은 게시를 거친 뒤 `settle` 로 최근 알림이 된다.
    struct Ingest: Equatable, Sendable {
        let display: BorrowDisplay?
        let interactiveAccountID: String?
        let events: [Event]
    }

    private struct Entry {
        let notice: MenuNotice
        let isCondition: Bool
    }

    /// 이미 알린 일회성 키.
    private var announced: Set<String> = []
    /// 지금 서 있는 조건 키.
    private var standing: Set<String> = []
    /// 앞 틱의 기록이 `returning/*` 이었으면 그 nonce.
    private var returningNonce: String?
    /// ACL 사전 점검에서 거부된 뒤 아직 다른 결과를 보지 못한 기증자.
    private var aclRefusedDonors: Set<String> = []
    private var wiringUnavailable = false
    private var entries: [Entry] = []

    // MARK: 보고

    mutating func ingest(_ report: BorrowTickReport, now: Date) -> Ingest {
        var events: [Event] = []
        var stood: Set<String> = []
        let record: BorrowRecord?
        if case .valid(let held) = report.recordAtEnd { record = held } else { record = nil }
        let tickKey = "tick-\(Int64(now.timeIntervalSince1970))"
        let key = record?.nonce ?? tickKey
        let outcome = report.submitted?.outcome
        var borrowDonorID: String?
        if case .borrow(_, let donor)? = report.submitted?.intent { borrowDonorID = donor.id }

        func oneShot(_ kind: MenuNotice.Kind, id: String, title: String, body: String, banner: Bool) {
            guard announced.insert(id).inserted else { return }
            events.append(Self.event(kind, id: id, title: title, body: body, banner: banner, condition: false,
                                     now: now))
        }

        func condition(_ kind: MenuNotice.Kind, id: String, title: String, body: String, banner: Bool) {
            stood.insert(id)
            guard !standing.contains(id) else { return }
            events.append(Self.event(kind, id: id, title: title, body: body, banner: banner, condition: true,
                                     now: now))
        }

        // 체인 하나는 배너 하나다 — 체인 행이 선 틱에는 그 새 nonce 의 차용을 알린 것으로 적는다.
        var chainedRow = false
        if report.submitted?.chained == true, case .borrowTransitioned? = outcome { chainedRow = true }
        if chainedRow {
            announced.insert("borrowed.\(key)")
            oneShot(.chained, id: "chained.\(key)", title: "차용 연쇄",
                    body: "다음 기증 계정 \(borrowDonorID ?? record?.donor?.id ?? "") 로 옮겼습니다", banner: true)
        }
        if let record, case .borrowed = record.phase, !chainedRow {
            oneShot(.borrowed, id: "borrowed.\(record.nonce)", title: "차용 시작",
                    body: "cc 가 \(record.donor?.id ?? "기증 계정") 를 빌려 씁니다", banner: true)
        }

        switch report.recordAtEnd {
        case .absent:
            announceReturn(into: &events, now: now)
        case .valid(let held):
            if held.phase == .none { announceReturn(into: &events, now: now) }
            if case .returning = held.phase { returningNonce = held.nonce } else { returningNonce = nil }
        case .corrupt:
            // 손상 사이에 낀 반환은 다음 판독까지 판단을 미룬다.
            condition(.recordCorrupt, id: Self.recordCorruptID, title: "차용 기록 손상",
                      body: "기록을 읽지 못해 차용을 판단하지 않습니다", banner: false)
        }

        if report.steadyHold == .noCandidate {
            condition(.exhausted, id: "exhausted.\(key)", title: "더 빌릴 계정 없음", body: "이 차용을 유지합니다",
                      banner: true)
        }

        switch outcome {
        case .fault(.rollbackFailedStateUnknown)?:
            oneShot(.safeIdle, id: "safeIdle.\(key)", title: "차용 중단",
                    body: "롤백에 실패해 상태를 알 수 없습니다. 자격증명 작업을 멈췄습니다", banner: true)
        case .fault(.borrowSlotDisputed)?:
            oneShot(.slotDisposition, id: "slotDisposition.\(key)", title: "슬롯 대조",
                    body: "슬롯에 예상 밖의 항목이 있어 아무것도 쓰지 않고 기록을 보존했습니다", banner: true)
        case .autoRolledBack?:
            oneShot(.refused, id: "refused.rolledBack.\(key)", title: "차용이 되돌려졌습니다",
                    body: "차용 단계가 실패해 자동으로 되돌렸습니다", banner: false)
        default:
            break
        }

        // ACL 거부는 같은 기증자에게 다른 결과가 나거나 그 기증자로 차용 중이 될 때까지 서 있다.
        if let borrowDonorID {
            if outcome == .fault(.borrowRefused(.keychainAccessDenied)) {
                aclRefusedDonors.insert(borrowDonorID)
            } else {
                aclRefusedDonors.remove(borrowDonorID)
            }
        }
        if let record, case .borrowed = record.phase, let donor = record.donor?.id {
            aclRefusedDonors.remove(donor)
        }
        for donor in aclRefusedDonors.sorted() {
            condition(.refused, id: "refused.acl.\(donor)", title: "차용 거부",
                      body: "\(donor) 키체인 접근이 거부되었습니다", banner: true)
        }

        if report.steadyHold == .usageUnknown {
            condition(.refused, id: "refused.usageUnknown", title: "차용 거부",
                      body: "사용량을 알 수 없어 차용하지 않습니다", banner: true)
        }
        if Self.flagOffRefusal(report) {
            condition(.refused, id: "refused.flagOff", title: "차용 거부",
                      body: "자동 차용이 꺼져 있거나 인터록이 닫혀 차용하지 않습니다", banner: true)
        }

        if report.publishOverdue {
            oneShot(.publishOverdue, id: "publishOverdue.\(key)", title: "반환이 확인되지 않음",
                    body: "사용량 발행기(LaunchAgent)가 도는지 확인하세요", banner: true)
        }
        if report.stalled {
            condition(.stalled, id: "stalled.\(key)", title: Self.stalledTitle, body: Self.stalledBody, banner: false)
        }

        standing = stood
        return Ingest(display: Self.display(report, now: now), interactiveAccountID: report.interactiveAccountID,
                      events: events)
    }

    /// 앞 틱에 `returning/*` 이던 nonce 가 있으면 반환을 알린다.
    private mutating func announceReturn(into events: inout [Event], now: Date) {
        defer { returningNonce = nil }
        guard let nonce = returningNonce else { return }
        let id = "returned.\(nonce)"
        guard announced.insert(id).inserted else { return }
        events.append(Self.event(.returned, id: id, title: "반환 완료", body: "cc 가 홈 계정으로 돌아왔습니다",
                                 banner: true, condition: false, now: now))
    }

    /// 배선이 없는 컨트롤러의 틱. 배너 없이 최근 알림 하나만 세운다.
    mutating func wiringUnavailable(now: Date) -> [Event] {
        guard !wiringUnavailable else { return [] }
        wiringUnavailable = true
        return [Self.event(.wiringUnavailable, id: Self.wiringUnavailableID, title: "차용 배선 불가",
                           body: "입력을 쓸 수 없어 차용이 꺼져 있습니다", banner: false, condition: true, now: now)]
    }

    // MARK: 최근 알림

    /// 게시를 거친 사건을 최근 알림 목록에 넣고, 목록 정책을 적용한 목록 전체를 돌려준다.
    ///
    /// 배너가 아닌 사건과 게이트가 게시하지 않은 사건만 들어간다. 일회성 항목은 `postedAt` 60분 뒤 떨어지고,
    /// 조건 항목은 조건이 서 있는 동안 남으며, 목록은 조건 항목을 먼저 두고 최신순으로 다섯까지 지닌다.
    mutating func settle(_ events: [Event], unposted: [NotificationContent], now: Date) -> [MenuNotice] {
        let unpostedIDs = Set(unposted.map(\.identifier))
        for event in events where event.banner.map({ unpostedIDs.contains($0.identifier) }) ?? true {
            entries.removeAll { $0.notice.id == event.notice.id }
            entries.append(Entry(notice: event.notice, isCondition: event.isCondition))
        }
        entries.removeAll { entry in
            entry.isCondition
                ? !(standing.contains(entry.notice.id)
                    || (wiringUnavailable && entry.notice.id == Self.wiringUnavailableID))
                : now.timeIntervalSince(entry.notice.postedAt) >= Self.oneShotLifetime
        }
        let conditions = entries.filter(\.isCondition).sorted { $0.notice.postedAt > $1.notice.postedAt }
        let oneShots = entries.filter { !$0.isCondition }.sorted { $0.notice.postedAt > $1.notice.postedAt }
        entries = Array((conditions + oneShots).prefix(Self.noticeLimit))
        return entries.map(\.notice)
    }

    // MARK: 술어와 사상

    /// 플래그 꺼짐이나 인터록 닫힘으로 차용하지 못한 틱.
    static func flagOffRefusal(_ report: BorrowTickReport) -> Bool {
        let gateBlocked = report.blocked == .disabled || report.blocked == .interlockClosed
        return (report.newBorrowTriggerStood && gateBlocked) || report.steadyHold == .gateClosed
    }

    /// 표시 사상. 기록이 `none`·없음·손상이면 차용 없음이다.
    static func display(_ report: BorrowTickReport, now: Date) -> BorrowDisplay? {
        guard case .valid(let record) = report.recordAtEnd, let donor = record.donor else { return nil }
        let stage: BorrowDisplay.Stage
        switch record.phase {
        case .none: return nil
        case .intent: stage = .borrowing
        case .borrowed: stage = .borrowed
        case .returning: stage = .returning
        }
        let window: BorrowDisplay.ResetWindow?
        switch report.homeResetWindow {
        case .fiveHour?: window = .fiveHour
        case .sevenDay?: window = .sevenDay
        case .manual?, .rejected?, nil: window = nil
        }
        return BorrowDisplay(stage: stage, donorID: donor.id,
                             donorFiveHour: donorReading(report.donorFiveHour, now: now),
                             homeResetsAt: report.homeResetsAtEpoch.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                             homeResetWindow: window,
                             since: Date(timeIntervalSince1970: TimeInterval(record.sinceEpoch)),
                             exhausted: report.steadyHold == .noCandidate,
                             publishOverdue: report.publishOverdue)
    }

    /// 기증자 5시간 창. 행이 없거나 사용률을 모르면 모름이고, 리셋 시각이 지났으면 리셋 경과다.
    static func donorReading(_ reading: BorrowWindowReading?, now: Date) -> WindowReading {
        guard let reading else { return .unknown(.accountAbsent) }
        guard let basisPoints = reading.utilizationBP else { return .unknown(.windowAbsent) }
        if let resetsAt = reading.resetsAtEpoch, TimeInterval(resetsAt) <= now.timeIntervalSince1970 {
            return .resetElapsed
        }
        return .known(utilization: Double(basisPoints) / 10_000, resetsAtEpoch: reading.resetsAtEpoch.map(TimeInterval.init))
    }

    private static func event(_ kind: MenuNotice.Kind, id: String, title: String, body: String, banner: Bool,
                              condition: Bool, now: Date) -> Event {
        Event(notice: MenuNotice(id: id, kind: kind, title: title, body: body, postedAt: now),
              banner: banner ? NotificationContent(identifier: "borrow.\(id)", title: title, body: body) : nil,
              isCondition: condition)
    }
}
