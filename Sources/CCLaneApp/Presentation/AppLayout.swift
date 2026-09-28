import Foundation
import CCLaneKit

/// 앱이 스스로 이름 짓는 파일들.
///
/// 감사 로그 경로는 엔진의 vault 경로 대수가 알지만 그 멤버는 엔진 밖에 열려 있지 않다. 앱은
/// 봉투의 vault 루트에서 같은 이름을 조립하고, 두 값이 같다는 것은 시험이 엔진 쪽 값과 대조해
/// 고정한다.
enum AppLayout {
    static let auditLogFileName = "cc-lane.log.jsonl"
    static let configFileName = "cc-swap.config.json"

    static func auditLogFile(env: EngineEnv) -> URL {
        env.vaultRoot.appendingPathComponent(auditLogFileName)
    }
}
