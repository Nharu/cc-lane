import Foundation

// 모든 기록자의 `login` 을 만드는 함수 하나. 상주 루프와 수동 발행이 같은 함수를 부른다.
//
// 인벤토리 행마다, 같은 id 의 항목이 있고 그 항목의 축자 `config_dir` 이 행과 바이트로 같고 판정 나이가
// 창 안이면 그 토큰을 싣는다. 아니면 싣지 않아 그 계정의 `login` 은 `null` 이다. 조립 실패가 확정됐거나
// 조립이 던진 뒤 아직 회복하지 못한 수명은 모든 계정이 `null` 이다.

enum LoginFeedSnapshot {
    static func source(subjects: [LoginSubject], entries: [String: LoginFeedEntry], now: Date,
                       allNull: Bool) -> UsageLoginSource {
        guard !allNull else { return .judged([]) }
        return .judged(subjects.compactMap { subject in
            guard let entry = entries[subject.id],
                  LoginFeedLedger.sameBytes(entry.configDir, subject.configDir),
                  LoginFeedSchedule.isFresh(observedAt: entry.observedAt, now: now),
                  let token = LoginToken(rawValue: entry.record.token) else { return nil }
            return UsageLoginEntry(subject: LoginSubject(id: subject.id, configDir: entry.configDir), token: token)
        })
    }
}
