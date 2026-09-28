import Testing
import Foundation
@testable import CCLaneKit

private struct FixedAuthorizer: NotificationAuthorizing {
    let status: NotificationAuthorization
    func authorizationStatus() async -> NotificationAuthorization { status }
    func requestAuthorization() async -> Bool { false }
}

// 표현 계층의 상태 파일 역할 반전 — 앱이 유일한 writer 이고, durable 만 되읽으며 derived 는
// export 전용이다. 그리고 잠자기 복귀의 사용량 무효화.
@MainActor
@Suite struct EngineStateTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func state(_ status: NotificationAuthorization = .authorized) -> EngineState {
        EngineState(notifications: NotificationGate(authorizer: FixedAuthorizer(status: status)))
    }

    private func knownTick(_ utilization: Double = 0.4, keychain: KeychainLockDisplay = .unlocked) -> TickResult {
        TickResult(usage: UsageSnapshot(fileFailure: nil, accounts: [
            "a": AccountUsage(id: "a", fiveHour: .known(utilization: utilization, resetsAtEpoch: 1_800_003_600),
                              sevenDay: .resetElapsed, exhaustedUntilEpoch: nil, status: "allowed"),
        ]), keychain: keychain)
    }

    @Test func beforeFirstTickEverythingIsUnknown() {
        let s = state()
        #expect(s.usage.fileFailure == .notYetRead)
        #expect(s.health == .usageUnknown)
    }

    @Test func wakeInvalidatesCachedUsage() {
        let s = state()
        s.applyConfig(PolicyConfig(priorityByLane: ["cc": ["a"]], menuBarToggles: [:]))
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.health == .ok)
        s.invalidateUsageOnWake()
        #expect(s.rows.allSatisfy { $0.usage.fiveHour == .unknown(.invalidatedOnWake) })
        #expect(s.health == .usageUnknown)
    }

    @Test func lockedKeychainOrConfigProblemDegradesHealth() {
        let s = state()
        s.applyTick(knownTick(keychain: .locked), at: Self.now)
        #expect(s.health == .degraded)
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.health == .ok)
        s.applyConfigProblem("설정을 읽지 못했습니다")
        #expect(s.health == .degraded)
        s.applyConfig(.empty)
        #expect(s.health == .ok)
    }

    /// derived 는 세 상태를 섞지 않고 내보내며, unknown 창에는 수치를 싣지 않는다.
    @Test func derivedExportSeparatesKnownResetAndUnknown() async throws {
        let s = state(.denied)
        await s.notifications.checkAtLaunch()
        s.applyConfig(PolicyConfig(priorityByLane: ["cc": ["a", "b"]], menuBarToggles: ["b": false]))
        s.applyTick(knownTick(1.2), at: Self.now)
        let derived = s.derived(at: Self.now)
        let a = try #require(derived.accounts.first { $0.id == "a" })
        #expect(a.fiveHour.state == "known")
        #expect(a.fiveHour.utilization == 1.2)
        #expect(a.sevenDay.state == "reset_elapsed")
        let b = try #require(derived.accounts.first { $0.id == "b" })
        #expect(b.fiveHour.state == "unknown")
        #expect(b.fiveHour.utilization == nil)
        #expect(b.fiveHour.unknownReason == UsageUnknownReason.accountAbsent.rawValue)
        #expect(!b.showInMenuBar)
        #expect(derived.health == "ok")
        #expect(derived.notificationsDenied)
    }

    /// 앱이 쓴 상태 파일에서 되읽히는 것은 durable 뿐이다. derived 는 되읽기 API 가 없어 이전
    /// 실행의 health 가 부활하지 않는다.
    @Test func stateFileRoundTripsOnlyDurable() throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = EngineEnv(vaultRoot: dir, runStateRoot: dir, laneConfigRoots: [:])
        let store = StateStore<AppDurableState, AppDerivedState>(path: env.vault.stateFile)
        #expect(try store.loadDurable() == nil)

        let s = state()
        s.applyConfigProblem("설정을 읽지 못했습니다")
        let durable = AppDurableState.initial.launched(at: Self.now)
        try store.write(durable: durable, derived: s.derived(at: Self.now))

        #expect(try store.loadDurable() == durable)
        let raw = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: env.vault.stateFile))
            as? [String: Any])
        #expect(Set(raw.keys) == ["schema", "durable", "derived"])
        #expect((raw["derived"] as? [String: Any])?["health"] as? String == "degraded")

        let relaunched = try #require(try store.loadDurable()).launched(at: Self.now.addingTimeInterval(60))
        #expect(relaunched.launchCount == 2)
    }
}
