import Foundation
import CCLaneKit

/// 앱 시작 때의 사용량 발행 에이전트 확인. 확인 대상인지 가르는 판정, 주입받은 등록기로 `ensure()` 를
/// 부르는 한 단계, 그 결과를 드롭다운 줄·감사 이벤트로 옮기는 매핑을 둔다.
///
/// 홈 디렉토리 API 와 `NSApp` 을 쓰지 않는다 — 이 파일은 테스트 타깃에도 컴파일되므로, 시험이 가짜
/// launchctl 과 임시 홈으로 만든 등록기를 넘겨 앱 시작의 확인 경로를 그대로 돌린다.
enum PublishAgentNotice {
    static let problemPrefix = "발행 에이전트를 등록하지 못했습니다 \u{2014} "
    /// 등록기를 만들지 못했을 때의 사유.
    static let launchAgentsUnresolved = "HOME 이 절대 경로가 아니고 계정 홈도 조회하지 못해 LaunchAgents 를 찾을 수 없음"
    /// launchd 쪽 값이 앱이 뜬 뒤 바뀐 경우의 앱용 처방.
    static let stateHomePrescription =
        "launchd 의 XDG_STATE_HOME 이 앱이 뜬 뒤 바뀌었으면 앱을 다시 띄웁니다. 앱이 다시 뜰 때 다시 확인합니다."

    /// `.app` 번들이고 `.build` 아래가 아닐 때만 확인한다(`CLILinkHealer` 와 같은 판정). 개발 실행에는 번들
    /// CLI 가 없어 등록기가 늘 거부한다.
    static func isApplicable(bundleURL: URL) -> Bool {
        bundleURL.pathExtension == "app"
            && !bundleURL.standardizedFileURL.pathComponents.contains(".build")
    }

    /// 번들 안 CLI 의 실제 경로. 구하지 못하면 nil 이고, 등록기가 그 사유로 거부한다.
    static func executablePath(bundleURL: URL) -> String? {
        let candidate = bundleURL.path + "/Contents/MacOS/cc-lane"
        guard let resolved = realpath(candidate, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// 확인 대상이 아니면 등록기를 만들지도 부르지도 않고 nil 이다. 등록기를 만들지 못하면 실패다.
    static func check(bundleURL: URL,
                      makeRegistrar: () -> PublishAgentRegistrar?) -> PublishAgentEnsureOutcome? {
        guard isApplicable(bundleURL: bundleURL) else { return nil }
        guard let registrar = makeRegistrar() else {
            return .failed(reason: launchAgentsUnresolved,
                           lines: [PublishAgentRegistrar.unchanged, launchAgentsUnresolved])
        }
        return registrar.ensure()
    }

    /// 드롭다운의 실패 줄. 등록이 실패했을 때만 있다 — 확인만 실패했으면 에이전트는 올라와 있다.
    static func problemLine(_ outcome: PublishAgentEnsureOutcome) -> String? {
        guard case .failed(let reason, _) = outcome else { return nil }
        return problemPrefix + reason
    }

    /// 감사 이벤트 이름. 구성이 맞았으면 남기지 않는다.
    static func auditEvent(_ outcome: PublishAgentEnsureOutcome) -> String? {
        switch outcome {
        case .current: return nil
        case .registered: return "publish_agent_registered"
        case .registeredUnconfirmed: return "publish_agent_register_unconfirmed"
        case .skipped: return "publish_agent_register_skipped"
        case .failed: return "publish_agent_register_failed"
        }
    }

    /// 감사 상세.
    static func auditFields(_ outcome: PublishAgentEnsureOutcome) -> [String: AuditValue] {
        switch outcome {
        case .current, .skipped:
            return [:]
        case .registered(let trackerDefect):
            return ["tracker_defect": .bool(trackerDefect)]
        case .registeredUnconfirmed(let reason, let lines), .failed(let reason, let lines):
            return ["reason": .string(reason), "lines": .array(lines.map { .string($0) })]
        }
    }
}
