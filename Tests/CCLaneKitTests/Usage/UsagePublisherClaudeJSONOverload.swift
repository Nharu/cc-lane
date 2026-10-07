import Foundation
@testable import CCLaneKit

/// 시험 타깃 전용으로 옛 호출 모양 `publishOnce(now:)` 를 `.claudeJSON` 모드로 지킨다.
///
/// 프로덕션 타깃에는 이 오버로드가 없어 모든 기록자가 `login:` 을 명시해야 컴파일된다. 시험에서 판정
/// 모드를 확인하는 곳은 `login:` 을 명시한다.
extension UsagePublisher {
    @discardableResult
    func publishOnce(now: Date) throws(UsagePublishError) -> UsagePublishReport {
        try publishOnce(now: now, login: .claudeJSON)
    }
}
