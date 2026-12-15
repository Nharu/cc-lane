import Foundation
import CCLaneKit

/// 계정 카드의 리셋권 배지. 알림 조건과 같은 조건으로 서고, 중복 억제 없이 조건이 성립하는 동안 보인다.
enum ResetPassBadge: String, Equatable, Sendable {
    case pressNow = "지금 누르세요"
    case expiringSoon = "만료 임박"
}

/// 리셋권 알림 하나와 그것이 세우는 배지.
struct ResetPassAlert: Equatable, Sendable {
    let account: String
    let badge: ResetPassBadge
    let content: NotificationContent
}

/// 리셋권 기록과 틱의 사용량에서 카드 요약 줄·배지·알림을 만드는 순수 함수들.
///
/// 시각은 주입된 지금(epoch 초)과 달력으로만 계산한다. 라우터가 종류를 모르는 리셋권을 세지 않는 것과 달리,
/// 여기서는 종류를 모르는 리셋권도 사람이 눌러 볼 수 있도록 알린다 — 본문이 종류부터 확인하라고 적는다.
enum ResetPassPresentation {
    /// 주간 창이 이만큼 차면 주간 리셋권을 누를 때다.
    static let weeklyPressUtilization = 0.95
    /// 5시간 창이 이만큼 차면 5시간 리셋권을 누를 때다. 출처는 실행 속도 제한의
    /// `RUN_PACE_SESSION_WINDOW_PCT_MAX=80` — 그 값을 넘으면 실행이 멈추므로 그 전에 비운다.
    static let sessionPressUtilization = 0.80
    /// 주간 창 리셋이 이보다 가까우면 기다리는 편이 낫다. 리셋권이 그 전에 만료되면 예외다.
    static let weeklyResetMarginSeconds: Int64 = 86_400
    /// 5시간 창 리셋이 이보다 가까우면 기다리는 편이 낫다. 리셋권이 그 전에 만료되면 예외다.
    static let sessionResetMarginSeconds: Int64 = 7_200
    /// 만료가 이만큼 안으로 들어오면 만료 임박이다.
    static let expirySoonSeconds: Int64 = 259_200
    /// 리셋권을 사용 표시한 뒤 이만큼은 그 리셋권이 비운 창의 판독을 리셋 전 값일 수 있다고 본다. 창 판독은
    /// 관측 시각을 싣지 않고 마지막 성공 수집 관측은 출처 TTL 동안 known 으로 남으므로, 사용 시각보다 앞서
    /// 관측된 판독이 남을 수 있는 최대 시간이 TTL 이다.
    static let pressedReadingStaleSeconds = Int64(UsageSnapshotReader.sourceTTL.values.max() ?? 0)
    static let unknownKindText = "종류를 모릅니다 \u{2014} 설정 > 사용량 > Resets 에서 확인 후 누르세요"
    static let unreadableLine = "리셋권 기록을 읽지 못했습니다"

    /// 리셋권 메뉴를 쓸 수 있는가. 기록 경로를 풀지 못했으면 쓰지 않는다.
    static func menuEnabled(resetPassFile: URL?) -> Bool { resetPassFile != nil }

    /// 종류의 표시 이름. 사람이 고르는 두 종류는 Resets 화면의 칸 이름 그대로고, 라우터가 세지 않는 종류는
    /// 그 사실을 함께 적는다. cc-cmds 가 없는 기기에서는 셀 라우터가 없으므로 그 꼬리를 떼고 「모름」 또는 원시
    /// 종류 값만 적는다.
    static func kindText(_ kind: ResetPassKind, ccCmds: CCCmdsPresence) -> String {
        switch (kind, ccCmds) {
        case (.both, _): return "전체 초기화"
        case (.fiveHour, _): return "5시간 초기화"
        case (.sevenDay, _): return "주간"
        case (.unknown, .present): return "모름(라우터 미반영)"
        case (.unknown, .absent): return "모름"
        case (.other(let raw), .present): return "\(raw)(라우터 미반영)"
        case (.other(let raw), .absent): return raw
        }
    }

    /// 카드 요약 줄 `리셋권 N장 · 다음 만료 MM/DD HH:mm (D-n) · <다음 만료 리셋권의 종류>`. 보유가 없으면 `nil`.
    static func summaryLine(held: [ResetPass], now: Int64, calendar: Calendar, ccCmds: CCCmdsPresence) -> String? {
        guard let next = held.min(by: ResetPass.byExpiry) else { return nil }
        let expiry = Date(timeIntervalSince1970: TimeInterval(next.expiresAtEpoch))
        let days = AccountPresentation.dayDistance(from: Date(timeIntervalSince1970: TimeInterval(now)), to: expiry,
                                                   calendar: calendar)
        return "리셋권 \(held.count)장 \u{00B7} 다음 만료 \(stamp(next.expiresAtEpoch, calendar: calendar)) (D-\(days))"
            + " \u{00B7} \(kindText(next.kind, ccCmds: ccCmds))"
    }

    /// 지금 누를 리셋권과 만료가 가까운 리셋권의 알림 전부. 지금 누르세요가 앞이다.
    static func alerts(record: ResetPassRecord, usage: UsageSnapshot, now: Int64, calendar: Calendar,
                       ccCmds: CCCmdsPresence) -> [ResetPassAlert] {
        pressAlerts(record: record, usage: usage, now: now, calendar: calendar)
            + expiryAlerts(record: record, now: now, calendar: calendar, ccCmds: ccCmds)
    }

    /// 계정·종류 묶음마다 만료가 가장 이른 보유 리셋권 하나를 보고, 그 창을 지금 비울 때인지 판정한다.
    ///
    /// 주간 조건과 5시간 조건은 주간 사용률 문턱의 양쪽이라 한 리셋권에서 함께 서지 않는다. 방금 사용 표시된
    /// 리셋권이 비운 창은 판독이 아직 리셋 전 값일 수 있으므로 판정하지 않는다 — 그러지 않으면 같은 종류의 다음
    /// 리셋권이 이미 비운 창을 위해 눌리라고 안내된다.
    static func pressAlerts(record: ResetPassRecord, usage: UsageSnapshot, now: Int64,
                            calendar: Calendar) -> [ResetPassAlert] {
        var alerts: [ResetPassAlert] = []
        for account in Set(record.passes.map(\.account)).sorted() {
            let pressed = recentlyPressedWindows(record: record, account: account, now: now)
            var earliest: [String: ResetPass] = [:]
            var kinds: [String] = []
            for pass in record.held(account: account, now: now) where earliest[pass.kind.rawValue] == nil {
                earliest[pass.kind.rawValue] = pass
                kinds.append(pass.kind.rawValue)
            }
            let reading = usage.usage(for: account)
            for kind in kinds {
                guard let pass = earliest[kind] else { continue }
                for window in candidateWindows(pass.kind) where !pressed.contains(window) {
                    guard let reset = pressReset(window, reading: reading, expiresAt: pass.expiresAtEpoch, now: now)
                    else { continue }
                    alerts.append(pressAlert(pass, window: window, reset: reset, reading: reading, calendar: calendar))
                }
            }
        }
        return alerts
    }

    /// 보유 리셋권 하나하나, 종류와 무관하게 만료가 72시간 안이면. 식별자는 종류 문구를 싣지 않으므로 판정이
    /// 바뀌어도 같은 리셋권의 알림이 다시 나가지 않는다.
    static func expiryAlerts(record: ResetPassRecord, now: Int64, calendar: Calendar,
                             ccCmds: CCCmdsPresence) -> [ResetPassAlert] {
        record.passes
            .filter { $0.isHeld(now: now) && $0.expiresAtEpoch - now <= expirySoonSeconds }
            .sorted { ($0.account, $0.expiresAtEpoch, $0.id) < ($1.account, $1.expiresAtEpoch, $1.id) }
            .map { pass in
                ResetPassAlert(account: pass.account, badge: .expiringSoon, content: NotificationContent(
                    identifier: "resetpass.expiry.\(pass.id)",
                    title: "리셋권 만료 임박 \u{2014} \(pass.account)",
                    body: "\(pass.id)(\(kindText(pass.kind, ccCmds: ccCmds)))가 \(stamp(pass.expiresAtEpoch, calendar: calendar))에"
                        + " 만료됩니다. 쓰지 않으면 사라집니다."))
            }
    }

    /// 한 계정의 배지. 지금 누르세요가 앞이고 같은 배지는 하나다.
    static func badges(account: String, alerts: [ResetPassAlert]) -> [ResetPassBadge] {
        let present = Set(alerts.filter { $0.account == account }.map(\.badge))
        return [ResetPassBadge.pressNow, .expiringSoon].filter(present.contains)
    }

    // MARK: - 판정

    /// 그 종류에서 볼 창. 종류를 모르면 두 창을 다 본다.
    private static func candidateWindows(_ kind: ResetPassKind) -> [ResetPassWindow] {
        switch kind {
        case .fiveHour: return [.fiveHour]
        case .sevenDay: return [.sevenDay]
        case .both, .unknown, .other: return [.sevenDay, .fiveHour]
        }
    }

    /// 그 계정에서 사용 표시된 지 `pressedReadingStaleSeconds` 가 안 된 리셋권이 비웠을 창. 종류를 모르는 리셋권은
    /// 어느 창을 비웠는지 모르므로 두 창 다다.
    private static func recentlyPressedWindows(record: ResetPassRecord, account: String,
                                               now: Int64) -> Set<ResetPassWindow> {
        record.passes.filter { $0.account == account }.reduce(into: []) { windows, pass in
            guard let used = pass.usedAtEpoch, now - used < pressedReadingStaleSeconds else { return }
            windows.formUnion(candidateWindows(pass.kind))
        }
    }

    /// 조건이 서면 그 창의 리셋 epoch, 아니면 `nil`.
    private static func pressReset(_ window: ResetPassWindow, reading: AccountUsage, expiresAt: Int64,
                                   now: Int64) -> Int64? {
        guard case .known(let u7, let r7) = reading.sevenDay else { return nil }
        switch window {
        case .sevenDay:
            guard u7 >= weeklyPressUtilization, let r7 else { return nil }
            let reset = Int64(r7.rounded(.down))
            return reset - now >= weeklyResetMarginSeconds || expiresAt <= reset ? reset : nil
        case .fiveHour:
            guard u7 < weeklyPressUtilization, case .known(let u5, let r5?) = reading.fiveHour,
                  u5 >= sessionPressUtilization else { return nil }
            let reset = Int64(r5.rounded(.down))
            return reset - now >= sessionResetMarginSeconds || expiresAt <= reset ? reset : nil
        }
    }

    private static func pressAlert(_ pass: ResetPass, window: ResetPassWindow, reset: Int64, reading: AccountUsage,
                                   calendar: Calendar) -> ResetPassAlert {
        let windowName = window == .sevenDay ? "주간" : "5시간"
        let utilization = (window == .sevenDay ? reading.sevenDay : reading.fiveHour).knownUtilization ?? 0
        var body = "\(windowName) 창 \(AccountPresentation.percentValue(utilization))% \u{00B7} 리셋"
            + " \(stamp(reset, calendar: calendar)). 리셋권 \(pass.id)(만료 \(stamp(pass.expiresAtEpoch, calendar: calendar)))"
            + "로 지금 비우세요."
        if pass.kind.coveredWindows.isEmpty { body += "\n\(unknownKindText)" }
        return ResetPassAlert(account: pass.account, badge: .pressNow, content: NotificationContent(
            identifier: "resetpass.press.\(pass.id).\(window.rawValue).\(reset)",
            title: "리셋권을 지금 누르세요 \u{2014} \(pass.account)",
            body: body))
    }

    /// `MM/dd HH:mm`, 24시간.
    static func stamp(_ epoch: Int64, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.month, .day, .hour, .minute],
                                            from: Date(timeIntervalSince1970: TimeInterval(epoch)))
        return String(format: "%02d/%02d %02d:%02d", parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0,
                      parts.minute ?? 0)
    }
}
