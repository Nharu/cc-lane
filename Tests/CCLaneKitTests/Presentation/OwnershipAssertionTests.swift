import Testing
import Foundation
@testable import CCLaneKit

// 기동 소유 단언이 위반에서 실패하고, 통과하면 감사 행을 구성하는지.
@Suite struct OwnershipAssertionTests {
    private static let everything = Set(OwnedComponent.allCases)

    @Test func fullOwnershipByTheDelegateYieldsAuditEvent() throws {
        let event = try OwnershipAssertion.check(OwnershipReport(
            ownerType: "AppDelegate", ownerIsApplicationDelegate: true, held: Self.everything))
        #expect(event.event == OwnershipAssertion.auditEventName)
        #expect(event.actor == .menubar)
        #expect(event.fields["owner"] == .string("AppDelegate"))
        #expect(event.fields["components"] == .array(OwnedComponent.allCases.map { .string($0.rawValue) }))
    }

    /// 타이머를 쥐지 않은 델리게이트 — 메뉴 콘텐츠가 타이머를 가진 형태 — 는 실패한다.
    @Test func missingTimerFails() {
        let report = OwnershipReport(ownerType: "AppDelegate", ownerIsApplicationDelegate: true,
                                     held: Self.everything.subtracting([.tickTimer]))
        #expect(throws: OwnershipViolation(ownerType: "AppDelegate", ownerIsApplicationDelegate: true,
                                           missing: [.tickTimer])) {
            try OwnershipAssertion.check(report)
        }
    }

    /// 차용 타이머를 쥐지 않은 델리게이트도 실패한다 — 차용 틱은 메뉴 표시와 무관하게 돌아야 한다.
    @Test func missingBorrowTimerFails() {
        let report = OwnershipReport(ownerType: "AppDelegate", ownerIsApplicationDelegate: true,
                                     held: Self.everything.subtracting([.borrowTimer]))
        #expect(throws: OwnershipViolation(ownerType: "AppDelegate", ownerIsApplicationDelegate: true,
                                           missing: [.borrowTimer])) {
            try OwnershipAssertion.check(report)
        }
    }

    /// 대화형 레인 칸을 쥐지 않은 델리게이트는 실패한다 — 스케줄러 틱이 메뉴 표시와 무관하게 돌아야 한다.
    @Test func missingInteractiveLaneFails() {
        let report = OwnershipReport(ownerType: "AppDelegate", ownerIsApplicationDelegate: true,
                                     held: Self.everything.subtracting([.interactiveLane]), laneSlot: nil)
        #expect(throws: OwnershipViolation(ownerType: "AppDelegate", ownerIsApplicationDelegate: true,
                                           missing: [.interactiveLane])) {
            try OwnershipAssertion.check(report)
        }
    }

    /// 조립에 실패해 강등된 칸도 쥔 것이다. 감사 행에 칸 상태가 실린다.
    @Test(arguments: ["running", "core_only", "unavailable"])
    func degradedLaneSlotStillPasses(_ slot: String) throws {
        let event = try OwnershipAssertion.check(OwnershipReport(
            ownerType: "AppDelegate", ownerIsApplicationDelegate: true, held: Self.everything, laneSlot: slot))
        #expect(event.fields["lane_slot"] == .string(slot))
        #expect(event.fields["components"]
            == .array(OwnedComponent.allCases.map { .string($0.rawValue) }))
    }

    @Test func everyMissingComponentIsReported() {
        let report = OwnershipReport(ownerType: "AppDelegate", ownerIsApplicationDelegate: true,
                                     held: [.engineState])
        do {
            _ = try OwnershipAssertion.check(report)
            Issue.record("위반인데 통과했다")
        } catch {
            #expect(error.missing == OwnedComponent.allCases.filter { $0 != .engineState })
        }
    }

    /// 전부 쥐었어도 보고자가 애플리케이션 델리게이트가 아니면 실패한다 — 뷰나 씬이 소유자인 형태다.
    @Test func ownerThatIsNotTheApplicationDelegateFails() {
        let report = OwnershipReport(ownerType: "MenuContentModel", ownerIsApplicationDelegate: false,
                                     held: Self.everything)
        #expect(throws: OwnershipViolation.self) { try OwnershipAssertion.check(report) }
    }

    /// 정체성 판정은 `NSApp.delegate` 가 아니라 init 등록에 기댄다. 유일한 등록자만 델리게이트다.
    @MainActor
    @Test func soleRegistrantIsTheApplicationDelegate() {
        let registry = ApplicationDelegateRegistry()
        let delegate = NSObject()
        let stranger = NSObject()
        #expect(!registry.isSoleRegistrant(delegate), "등록 전에는 누구도 델리게이트가 아니다")
        registry.register(delegate)
        #expect(registry.isSoleRegistrant(delegate))
        #expect(!registry.isSoleRegistrant(stranger))
    }

    /// 두 번째 등록은 소유자가 둘이라는 뜻이다 — 먼저 등록한 쪽도 더는 유일한 소유자가 아니다.
    @MainActor
    @Test func secondRegistrationRevokesSoleOwnership() {
        let registry = ApplicationDelegateRegistry()
        let first = NSObject()
        let second = NSObject()
        registry.register(first)
        registry.register(second)
        #expect(!registry.isSoleRegistrant(first))
        #expect(!registry.isSoleRegistrant(second))
    }

    /// 감사 로그 경로를 앱이 조립하는 값은 엔진의 vault 경로 대수가 아는 값과 같다.
    @Test func appAuditLogPathMatchesTheEngineLayout() {
        let env = EngineEnv(vaultRoot: URL(fileURLWithPath: "/fixture/vault"),
                            runStateRoot: URL(fileURLWithPath: "/fixture/run"),
                            laneConfigRoots: [:])
        #expect(AppLayout.auditLogFile(env: env) == env.vault.logFile)
    }

    /// 감사 행이 실제 감사 로그에 기록된다 — 기동 단언의 산출물이 버려지지 않는다.
    @Test func assertionEventLandsInTheAuditLog() throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent(AppLayout.auditLogFileName)
        let log = AuditLog(path: path)
        log.append(try OwnershipAssertion.check(OwnershipReport(
            ownerType: "AppDelegate", ownerIsApplicationDelegate: true, held: Self.everything)))
        let line = try #require(String(decoding: Data(contentsOf: path), as: UTF8.self)
            .split(separator: "\n").first)
        let record = try JSONDecoder().decode(AuditRecord.self, from: Data(line.utf8))
        #expect(record.actor == .menubar)
        #expect(record.event == OwnershipAssertion.auditEventName)
    }
}
