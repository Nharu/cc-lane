import Testing
import Foundation
@testable import CCLaneKit

private struct SilentAuthorizer: NotificationAuthorizing {
    func authorizationStatus() async -> NotificationAuthorization { .authorized }
    func requestAuthorization() async -> Bool { false }
}

/// 앱 시작 때의 발행 에이전트 확인. 가짜 launchctl 과 임시 홈으로 만든 등록기를 앱 단계에 넘겨, 확인 →
/// 등록 → 실패 줄의 경로를 그대로 돌린다. 본문은 모두 동기다.
@Suite struct PublishAgentNoticeTests {
    private let trash = FixtureTrash()
    private static let app = URL(fileURLWithPath: "/Applications/cc-lane.app", isDirectory: true)

    private func fixture() throws -> RunnerFixture { try RunnerFixture(trash: trash) }

    @Test func registersWhenTheAgentIsMissing() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl(onBootstrap: fixture.standardRun())
        let outcome = try #require(PublishAgentNotice.check(bundleURL: Self.app) {
            fixture.registrar(launchctl: launchctl)
        })
        #expect(outcome == .registered(trackerDefect: false))
        #expect(PublishAgentNotice.problemLine(outcome) == nil)
        #expect(PublishAgentNotice.auditEvent(outcome) == "publish_agent_registered")
        #expect(PublishAgentNotice.auditFields(outcome) == ["tracker_defect": .bool(false)])
    }

    @Test func homeMismatchShowsTheFailureLine() throws {
        let fixture = try fixture()
        let launchctl = FakeLaunchctl(onBootstrap: fixture.standardRun())
        let outcome = try #require(PublishAgentNotice.check(bundleURL: Self.app) {
            fixture.registrar(launchctl: launchctl, accountHome: { .value("/Users/someone-else") })
        })
        #expect(PublishAgentNotice.problemLine(outcome)
                == "발행 에이전트를 등록하지 못했습니다 \u{2014} 셸의 HOME 이 계정 홈과 다름")
        #expect(PublishAgentNotice.auditEvent(outcome) == "publish_agent_register_failed")
        #expect(!launchctl.calls.contains { $0.first == "bootstrap" })
    }

    @Test func matchingConfigurationLeavesNoLineAndNoEvent() throws {
        let fixture = try fixture()
        let program = try fixture.makeProgram()
        let spec = try fixture.spec(programPath: program)
        try fixture.writePlist(spec)
        try StoreIO.ensureDirectory(at: try fixture.log().directory)
        let launchctl = FakeLaunchctl(serviceLoaded: true)
        let outcome = try #require(PublishAgentNotice.check(bundleURL: Self.app) {
            fixture.registrar(launchctl: launchctl, executablePath: program, isExecutable: { access($0, X_OK) == 0 })
        })
        #expect(outcome == .current)
        #expect(PublishAgentNotice.problemLine(outcome) == nil)
        #expect(PublishAgentNotice.auditEvent(outcome) == nil)
        #expect(!launchctl.calls.contains { $0.first == "bootout" || $0.first == "bootstrap" })
    }

    @Test func developmentBundlesAreNotChecked() {
        for path in ["/Users/fixture/repo/.build/debug/CCLaneApp", "/Users/fixture/repo/.build/cc-lane.app",
                     "/Applications/cc-lane"] {
            var made = 0
            let outcome = PublishAgentNotice.check(bundleURL: URL(fileURLWithPath: path)) {
                made += 1
                return nil
            }
            #expect(outcome == nil, "\(path)")
            #expect(made == 0, "\(path)")
        }
        #expect(PublishAgentNotice.isApplicable(bundleURL: Self.app))
    }

    @Test func unresolvedRegistrarIsAFailure() throws {
        let outcome = try #require(PublishAgentNotice.check(bundleURL: Self.app) { nil })
        #expect(PublishAgentNotice.problemLine(outcome)
                == PublishAgentNotice.problemPrefix + PublishAgentNotice.launchAgentsUnresolved)
    }

    @Test func mappingForEachOutcome() {
        let lines = ["등록은 유지됨", "사유"]
        let cases: [(PublishAgentEnsureOutcome, String?, String?)] = [
            (.current, nil, nil),
            (.registered(trackerDefect: true), nil, "publish_agent_registered"),
            (.registeredUnconfirmed(reason: "사유", lines: lines), nil, "publish_agent_register_unconfirmed"),
            (.skipped, nil, "publish_agent_register_skipped"),
            (.failed(reason: "사유", lines: lines), "발행 에이전트를 등록하지 못했습니다 \u{2014} 사유",
             "publish_agent_register_failed"),
        ]
        for (outcome, line, event) in cases {
            #expect(PublishAgentNotice.problemLine(outcome) == line, "\(outcome)")
            #expect(PublishAgentNotice.auditEvent(outcome) == event, "\(outcome)")
        }
        #expect(PublishAgentNotice.auditFields(.failed(reason: "사유", lines: lines))
                == ["reason": .string("사유"), "lines": .array(lines.map { .string($0) })])
        #expect(PublishAgentNotice.auditFields(.registered(trackerDefect: true)) == ["tracker_defect": .bool(true)])
        #expect(PublishAgentNotice.auditFields(.skipped).isEmpty)
    }

    @Test func reasonSkipsStatusWordsFoldsNewlinesAndDefaults() {
        let reason = PublishAgentRegistrar.failureReason([PublishAgentRegistrar.unchanged, "첫 줄\n이어짐"])
        #expect(PublishAgentNotice.problemLine(.failed(reason: reason, lines: []))
                == "발행 에이전트를 등록하지 못했습니다 \u{2014} 첫 줄 이어짐")
        #expect(PublishAgentRegistrar.failureReason([PublishAgentRegistrar.notRegistered]) == "사유 없음")
    }

    @MainActor
    @Test func failureLineReplacesTheStaleUsageNotice() {
        let state = EngineState(notifications: NotificationGate(authorizer: SilentAuthorizer()))
        state.applyTick(TickResult(usage: .unusable(.fileStale), keychain: .unlocked), at: Date())
        #expect(state.showsStaleUsageNotice)
        state.applyPublishAgentProblem(PublishAgentNotice.problemPrefix + "사유")
        #expect(state.publishAgentProblem == PublishAgentNotice.problemPrefix + "사유")
        #expect(!state.showsStaleUsageNotice)
        state.applyPublishAgentProblem(nil)
        #expect(state.showsStaleUsageNotice)
    }
}
