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
    case borrowTimer
    case configWatcher
    /// 대화형 레인 칸. 조립에 실패해 강등된 칸도 쥔 것으로 센다 — 칸이 있다는 것은 델리게이트가 조립을
    /// 시도했고 그 결과를 쥐고 있다는 뜻이다.
    case interactiveLane
    case noticeQueue
}

/// 기동 시점에 델리게이트가 자기 보유를 보고한 것.
struct OwnershipReport: Equatable, Sendable {
    /// 보고한 객체의 타입 이름.
    let ownerType: String
    /// 보고자가 애플리케이션 델리게이트인가. 델리게이트는 `ApplicationDelegateRegistry` 로 판정해 넘긴다.
    let ownerIsApplicationDelegate: Bool
    /// 실제로 쥐고 있는 것. 타이머는 무장(resume)된 경우에만 쥔 것으로 센다.
    let held: Set<OwnedComponent>
    /// 레인 칸의 상태 — `running`·`core_only`·`unavailable`. 칸이 없으면 `nil`.
    let laneSlot: String?

    init(ownerType: String, ownerIsApplicationDelegate: Bool, held: Set<OwnedComponent>, laneSlot: String? = nil) {
        self.ownerType = ownerType
        self.ownerIsApplicationDelegate = ownerIsApplicationDelegate
        self.held = held
        self.laneSlot = laneSlot
    }
}

/// 애플리케이션 델리게이트의 정체성.
///
/// SwiftUI 앱 수명주기에서 `NSApp.delegate` 는 `@NSApplicationDelegateAdaptor` 가 만든 인스턴스가
/// 아니라 SwiftUI 의 전달용 델리게이트일 수 있어, 그것과의 정체성 비교로는 소유자를 가릴 수 없다.
/// 대신 델리게이트가 `init` 에서 자신을 여기 한 번 등록한다. 앱 소스에서 델리게이트를 직접 만드는
/// 코드는 `Scripts/check-app-ownership.sh` 가 막으므로, 등록이 정확히 하나이고 그 등록자가
/// 보고자이면 보고자는 어댑터가 만든 그 델리게이트다.
@MainActor
final class ApplicationDelegateRegistry {
    static let shared = ApplicationDelegateRegistry()

    private weak var registrant: AnyObject?
    private var registrations = 0

    init() {}

    func register(_ delegate: AnyObject) {
        registrations += 1
        if registrations == 1 { registrant = delegate }
    }

    /// 등록이 정확히 한 번이었고 그 등록자가 `candidate` 인가. 두 번째 등록은 소유자가 둘이라는 뜻이다.
    func isSoleRegistrant(_ candidate: AnyObject) -> Bool {
        registrations == 1 && registrant === candidate
    }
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
        var fields: [String: AuditValue] = [
            "owner": .string(report.ownerType),
            "components": .array(OwnedComponent.allCases.map { .string($0.rawValue) }),
        ]
        if let laneSlot = report.laneSlot { fields["lane_slot"] = .string(laneSlot) }
        return AuditEvent(event: auditEventName, actor: .menubar, fields: fields)
    }
}
