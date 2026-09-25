import Foundation
import CCLaneKit

/// 앱 델리게이트가 쥐어야 하는 것.
///
/// 메뉴바 씬의 내용은 메뉴가 열릴 때만 만들어지고 닫힐 때 헐린다. 그 안에서 만든 것은 수명이
/// 메뉴 표시에 묶여 메뉴가 닫힌 동안 틱이 돌지 않는다 — 그래서 아래 전부의 소유자는 델리게이트다.
enum OwnedComponent: String, CaseIterable, Sendable {
    case engineState
    case stateStore
    case auditLog
    case daemonLock
    case tickTimer
    case configWatcher
}

/// 기동 시점에 델리게이트가 자기 보유를 보고한 것.
struct OwnershipReport: Equatable, Sendable {
    /// 보고한 객체의 타입 이름.
    let ownerType: String
    /// 보고자가 애플리케이션 델리게이트인가. 이 판정은 AppKit 을 아는 쪽이 해서 넘긴다.
    let ownerIsApplicationDelegate: Bool
    /// 실제로 쥐고 있는 것. 타이머는 무장(resume)된 경우에만 쥔 것으로 센다.
    let held: Set<OwnedComponent>
}

struct OwnershipViolation: Error, Equatable, Sendable {
    let ownerType: String
    let ownerIsApplicationDelegate: Bool
    let missing: [OwnedComponent]
}

/// 기동 소유 단언. 위반이면 던지고, 통과하면 남길 감사 행을 돌려준다.
enum OwnershipAssertion {
    static let auditEventName = "app_ownership_asserted"

    static func check(_ report: OwnershipReport) throws(OwnershipViolation) -> AuditEvent {
        let missing = OwnedComponent.allCases.filter { !report.held.contains($0) }
        guard report.ownerIsApplicationDelegate, missing.isEmpty else {
            throw OwnershipViolation(ownerType: report.ownerType,
                                     ownerIsApplicationDelegate: report.ownerIsApplicationDelegate,
                                     missing: missing)
        }
        return AuditEvent(
            event: auditEventName,
            actor: .menubar,
            fields: [
                "owner": .string(report.ownerType),
                "components": .array(OwnedComponent.allCases.map { .string($0.rawValue) }),
            ])
    }
}
