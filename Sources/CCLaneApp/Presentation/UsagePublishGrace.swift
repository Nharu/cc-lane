import Foundation

/// 앱 시작이나 잠자기 복귀 뒤 새 발행을 기다리는 유예. 순수 값이고, 시계는 인자로 받는다.
///
/// 그 직후의 사용량 파일은 없거나 옛것이기 쉽고 발행기는 곧 새로 쓴다. 유예 동안에는 새 발행으로 풀릴 수 있는 사유의
/// 낡음 안내를 세우지 않고, 정규 틱(30초)을 기다리지 않도록 짧은 간격으로 다시 읽는다. 파일을 한 번 읽었다고 일찍
/// 끝나지 않는다 — 옛 파일은 읽힌 몇 초 뒤에 낡음 문턱을 넘을 수 있다.
struct UsagePublishGrace: Equatable, Sendable {
    /// 다음 확인까지의 간격.
    static let checkInterval: TimeInterval = 5
    /// 새 발행을 기다리는 상한.
    static let limit: TimeInterval = 60

    /// 다음 발행이 파일을 통째로 바꾸면 풀릴 수 있는 사유. `pathUnresolved` 는 읽을 경로 자체가 없어 발행이 끝나도
    /// 풀리지 않으므로 뺀다.
    static let awaitedReasons: Set<UsageUnknownReason> = [
        .fileStale, .fileMissing, .readFailed, .parseFailed, .schemaMismatch, .envelopeMalformed,
    ]

    let startedAt: Date

    /// 상한이 지났는가. 차의 절댓값으로 재어, 벽시계가 크게 뒤로 가도 유예가 끝없이 이어지지 않는다.
    func isOver(at now: Date) -> Bool {
        elapsed(at: now) >= Self.limit
    }

    /// 다음 확인까지의 간격. 더 확인할 것이 없으면 `nil` 이다. 마지막 확인은 상한에 맞춘다.
    func nextCheck(after failure: UsageUnknownReason?, now: Date) -> TimeInterval? {
        guard !isOver(at: now), let failure, Self.awaitedReasons.contains(failure) else { return nil }
        return min(Self.checkInterval, Self.limit - elapsed(at: now))
    }

    private func elapsed(at now: Date) -> TimeInterval {
        abs(now.timeIntervalSince(startedAt))
    }
}
