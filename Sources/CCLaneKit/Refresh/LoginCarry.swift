import Foundation

// 판정 사이의 기억. 호출자가 id 마다 메모리에 들고 다음 요청의 `previous` 로 돌려준다.
// 판정기는 직렬화하지 않고, 토큰에서 유도한 값을 담지 않는다.
// 아래 기록 형식은 조립 쪽이 carry 를 디스크에 남기고 되돌리는 입구이고, 부호화는 조립 쪽이 한다.

/// macOS 가 접근을 거부한 슬롯의 읽기를 `.presence` 로 낮추는 억제.
/// 해제 시계는 `LoginCarry.readFailingSince` 가 든다.
struct LoginReadSuspension: Sendable, Equatable {
    let slot: String
    let until: Date
}

package struct LoginCarry: Sendable, Equatable {
    /// 선 위에 싣는 유일한 값.
    package let token: LoginToken
    /// 원격 revoke 전용. 그 값이 곧 해제 시각(ms)이다.
    let revokedGeneration: Int64?
    let revokedByRemote: Bool
    let readSuspension: LoginReadSuspension?
    /// L2 읽기 실패가 이어지기 시작한 시각. 원격 아닌 revoke 의 해제 시계다.
    let readFailingSince: Date?
    /// 429 Retry-After 보류가 끝나는 시각.
    let remoteHeldUntil: Date?
    /// 계정별 원격 간격 하한의 기준.
    let lastRemoteAttemptAt: Date?
    /// 마지막 읽기 실패의 종류와 시각. 읽지 않은 판정은 앞의 값을 잇는다.
    let readFailureKind: CredentialReadFailureKind?
    let readFailureAt: Date?

    /// 억제도 이어지는 실패도 없으면 실패의 종류와 시각을 버린다. 어느 갈래에서 만들든 같다.
    init(token: LoginToken, revokedGeneration: Int64?, revokedByRemote: Bool,
         readSuspension: LoginReadSuspension?, readFailingSince: Date?,
         remoteHeldUntil: Date?, lastRemoteAttemptAt: Date?,
         readFailureKind: CredentialReadFailureKind? = nil, readFailureAt: Date? = nil) {
        let failing = readSuspension != nil || readFailingSince != nil
        self.readFailureKind = failing ? readFailureKind : nil
        self.readFailureAt = failing ? readFailureAt : nil
        self.token = token
        self.revokedGeneration = revokedGeneration
        self.revokedByRemote = revokedByRemote
        self.readSuspension = readSuspension
        self.readFailingSince = readFailingSince
        self.remoteHeldUntil = remoteHeldUntil
        self.lastRemoteAttemptAt = lastRemoteAttemptAt
    }

    /// 호출자가 재시작한 뒤 발행해 둔 토큰에서 carry 를 다시 세운다. 토큰만 옮기고 나머지 기억은 없다.
    package static func seeded(from published: LoginToken) -> LoginCarry {
        LoginCarry(token: published, revokedGeneration: nil, revokedByRemote: false,
                   readSuspension: nil, readFailingSince: nil,
                   remoteHeldUntil: nil, lastRemoteAttemptAt: nil)
    }

    /// 판정 하나와 이전 carry 에서 다음 carry 를 만드는 순수 함수. 시각은 `judgment.observedAt` 이고
    /// 판정의 `carry` 필드는 읽지 않는다. 기간 값은 모두 `policy` 에서 읽는다.
    static func next(after judgment: LoginJudgment, previous: LoginCarry?,
                     policy: LoginJudgePolicy) -> LoginCarry {
        let now = judgment.observedAt
        let prior = previous.map { $0.releasedByTime(at: now) }
        let priorToken = prior?.token ?? .ok
        let lastRemoteAttemptAt = judgment.remoteAttemptAt ?? prior?.lastRemoteAttemptAt

        switch judgment.verdict {
        case .misconfigured:
            return LoginCarry(token: .misconfigured, revokedGeneration: nil, revokedByRemote: false,
                              readSuspension: nil, readFailingSince: nil,
                              remoteHeldUntil: nil, lastRemoteAttemptAt: nil)
        case .loggedOut:
            return LoginCarry(token: .loggedOut, revokedGeneration: nil, revokedByRemote: false,
                              readSuspension: nil, readFailingSince: nil,
                              remoteHeldUntil: nil, lastRemoteAttemptAt: nil)
        case .revoked(let basis):
            let byRemote = basis == .remote401Confirmed
            return LoginCarry(token: .revoked,
                              revokedGeneration: byRemote ? judgment.generation : nil,
                              revokedByRemote: byRemote,
                              readSuspension: nil, readFailingSince: nil,
                              remoteHeldUntil: prior?.remoteHeldUntil,
                              lastRemoteAttemptAt: lastRemoteAttemptAt)
        case .ok(let basis):
            return nextAfterOk(basis, judgment: judgment, prior: prior, priorToken: priorToken,
                               lastRemoteAttemptAt: lastRemoteAttemptAt, policy: policy)
        case .unobserved(let reason):
            var token = priorToken
            if case .keychainWedged(let since) = reason,
               priorToken == .loggedOut || priorToken == .revoked,
               now.timeIntervalSince(since) >= loginInterval(policy.wedgeReleaseAfter) {
                token = .ok
            }
            return LoginCarry(token: token,
                              revokedGeneration: prior?.revokedGeneration,
                              revokedByRemote: prior?.revokedByRemote ?? false,
                              readSuspension: prior?.readSuspension(keptFor: judgment.slotService),
                              readFailingSince: prior?.readFailingSince,
                              remoteHeldUntil: prior?.remoteHeldUntil,
                              lastRemoteAttemptAt: lastRemoteAttemptAt,
                              readFailureKind: prior?.readFailureKind, readFailureAt: prior?.readFailureAt)
        }
    }

    private static func nextAfterOk(_ basis: OkBasis, judgment: LoginJudgment, prior: LoginCarry?,
                                    priorToken: LoginToken, lastRemoteAttemptAt: Date?,
                                    policy: LoginJudgePolicy) -> LoginCarry {
        let now = judgment.observedAt
        let liveRemote = prior.map { $0.revokedByRemote && $0.revokedGeneration != nil } ?? false
        var heldUntil = prior?.remoteHeldUntil

        switch basis {
        case .remoteConfirmed:
            return LoginCarry(token: .ok, revokedGeneration: nil, revokedByRemote: false,
                              readSuspension: nil, readFailingSince: nil,
                              remoteHeldUntil: heldUntil, lastRemoteAttemptAt: lastRemoteAttemptAt)
        case .localCredential(let limit, _):
            if case .remoteThrottled(let seconds) = limit {
                let hold = min(TimeInterval(seconds ?? 1800), loginInterval(policy.maxRetryAfterHold))
                heldUntil = now.addingTimeInterval(hold)
            }
            // 원격 revoke 는 판정된 토큰이 그대로 붙어 있는 동안 유지한다. 시드·CLI 표시 revoke 는
            // 자격 깊이의 증거가 우선하므로 지운다.
            if liveRemote, let generation = judgment.generation, prior?.revokedGeneration == generation {
                return LoginCarry(token: .revoked, revokedGeneration: generation, revokedByRemote: true,
                                  readSuspension: nil, readFailingSince: nil,
                                  remoteHeldUntil: heldUntil, lastRemoteAttemptAt: lastRemoteAttemptAt)
            }
            return LoginCarry(token: .ok, revokedGeneration: nil, revokedByRemote: false,
                              readSuspension: nil, readFailingSince: nil,
                              remoteHeldUntil: heldUntil, lastRemoteAttemptAt: lastRemoteAttemptAt)
        case .plaintextStore:
            // 평문에 떨어진 재로그인을 잘못 빼는 것보다 잘못된 ok 를 택한다.
            return LoginCarry(token: .ok, revokedGeneration: nil, revokedByRemote: false,
                              readSuspension: prior?.readSuspension(keptFor: judgment.slotService),
                              readFailingSince: nil,
                              remoteHeldUntil: heldUntil, lastRemoteAttemptAt: lastRemoteAttemptAt,
                              readFailureKind: prior?.readFailureKind, readFailureAt: prior?.readFailureAt)
        case .presenceOnly(let reason):
            var suspension = prior?.readSuspension(keptFor: judgment.slotService)
            var failingSince = prior?.readFailingSince
            var failureKind = prior?.readFailureKind
            var failureAt = prior?.readFailureAt
            switch reason {
            case .readFailed(let failure):
                let kind = CredentialReadFailureKind(failure)
                failureKind = kind
                failureAt = now
                failingSince = failingSince ?? now
                if kind.isDenial, let slot = judgment.slotService {
                    suspension = LoginReadSuspension(
                        slot: slot, until: now.addingTimeInterval(loginInterval(policy.readSuspensionPeriod)))
                }
            case .credentialUnrecognized:
                // 블롭을 투영했으므로 읽기는 성공했다.
                suspension = nil
                failingSince = nil
            case .depthRequested, .readSuspended:
                break
            }
            var token = LoginToken.ok
            if priorToken == .revoked {
                token = .revoked
                if !(prior?.revokedByRemote ?? false), let since = failingSince,
                   now.timeIntervalSince(since) >= loginInterval(policy.markedRevokeReleaseAfter) {
                    token = .ok
                }
            }
            return LoginCarry(token: token,
                              revokedGeneration: prior?.revokedGeneration,
                              revokedByRemote: prior?.revokedByRemote ?? false,
                              readSuspension: suspension, readFailingSince: failingSince,
                              remoteHeldUntil: heldUntil, lastRemoteAttemptAt: lastRemoteAttemptAt,
                              readFailureKind: failureKind, readFailureAt: failureAt)
        }
    }

    /// 원격 revoke 의 근거 토큰이 만료되면 그 revoke 를 버린다. 증거를 다시 관측할 수 없다.
    private func releasedByTime(at now: Date) -> LoginCarry {
        guard revokedByRemote, let generation = revokedGeneration,
              generation <= loginMilliseconds(now) else { return self }
        return LoginCarry(token: token == .revoked ? .ok : token,
                          revokedGeneration: nil, revokedByRemote: false,
                          readSuspension: readSuspension, readFailingSince: readFailingSince,
                          remoteHeldUntil: remoteHeldUntil, lastRemoteAttemptAt: lastRemoteAttemptAt,
                          readFailureKind: readFailureKind, readFailureAt: readFailureAt)
    }

    /// 사람이 다시 읽으라고 요청한 시각(ms)이 마지막 읽기 실패와 같거나 그 뒤면 읽기 억제만 비운다.
    /// 이어지는 실패의 시계와 나머지 기억은 그대로 잇는다.
    func released(byReadRequestAt requestedAt: Int64?) -> LoginCarry {
        guard readSuspension != nil,
              readRequestReleases(requestedAt, failureAt: readFailureAt.map(loginMilliseconds)) else { return self }
        return LoginCarry(token: token, revokedGeneration: revokedGeneration, revokedByRemote: revokedByRemote,
                          readSuspension: nil, readFailingSince: readFailingSince,
                          remoteHeldUntil: remoteHeldUntil, lastRemoteAttemptAt: lastRemoteAttemptAt,
                          readFailureKind: readFailureKind, readFailureAt: readFailureAt)
    }

    /// 억제는 같은 슬롯에만 붙는다. 슬롯이 바뀌면 지운다.
    private func readSuspension(keptFor slot: String?) -> LoginReadSuspension? {
        guard let readSuspension, readSuspension.slot == slot else { return nil }
        return readSuspension
    }
}

/// carry 의 디스크 형식. 시각은 모두 정수 밀리초(내림)이고, 슬롯 이름과 판정 근거는 담지 않는다 —
/// 슬롯은 기록 자신의 `configDir` 에서 다시 유도한다.
struct LoginCarryRecord: Codable, Sendable, Equatable {
    /// `LoginToken` 의 원시값 철자.
    let token: String
    let revokedGeneration: Int64?
    let revokedByRemote: Bool
    let readSuspensionUntil: Int64?
    let readFailingSince: Int64?
    /// `CredentialReadFailureKind` 의 원시값 철자. 모르는 철자 때문에 항목 전체를 버리지 않도록 원문을 든다.
    var readFailureKind: String?
    var readFailureAt: Int64?
    let remoteHeldUntil: Int64?
    let lastRemoteAttemptAt: Int64?
    /// 이 carry 를 낸 판정의 축자 `config_dir`.
    let configDir: String

    enum CodingKeys: String, CodingKey {
        case token
        case revokedGeneration = "revoked_generation"
        case revokedByRemote = "revoked_by_remote"
        case readSuspensionUntil = "read_suspension_until"
        case readFailingSince = "read_failing_since"
        case readFailureKind = "read_failure_kind"
        case readFailureAt = "read_failure_at"
        case remoteHeldUntil = "remote_held_until"
        case lastRemoteAttemptAt = "last_remote_attempt_at"
        case configDir = "config_dir"
    }

    /// 지금 유효한 읽기 억제. 접근 거부로 만든 것만 유효하다 — 종류가 없거나 모르는 철자인 기록, 거부가
    /// 아닌 종류의 기록, 이미 끝난 억제는 nil 이다. 끝은 지금부터 거부 억제 길이를 넘지 않는다.
    /// 판정기의 복원, 사용량 수집, 원장 가지치기가 모두 이 함수로 판단한다.
    ///
    /// `requestedAt` 은 사람이 다시 읽으라고 요청한 시각(ms)이다. 그 요청이 억제를 푸는 것이면 nil 이다.
    func validSuspension(now: Date, requestedAt: Int64? = nil) -> CredentialReadSuspension? {
        guard !readRequestReleases(requestedAt, failureAt: readFailureAt),
              let until = readSuspensionUntil, until > loginMilliseconds(now),
              let kind = readFailureKind.flatMap(CredentialReadFailureKind.init(rawValue:)),
              kind.isDenial else { return nil }
        let limit = now.addingTimeInterval(loginInterval(LoginJudgePolicy.deniedReadSuspension))
        return CredentialReadSuspension(until: min(loginDate(milliseconds: until), limit), kind: kind)
    }
}

/// 기록에서 읽어 낸 유효한 읽기 억제의 끝과 이유.
struct CredentialReadSuspension: Sendable, Equatable {
    let until: Date
    let kind: CredentialReadFailureKind
}

extension LoginJudgment {
    /// 이 판정의 carry 를 기록으로. `configDir` 은 판정 주체의 것을 그대로 쓴다.
    var record: LoginCarryRecord {
        LoginCarryRecord(token: carry.token.rawValue,
                         revokedGeneration: carry.revokedGeneration,
                         revokedByRemote: carry.revokedByRemote,
                         readSuspensionUntil: carry.readSuspension.map { loginMilliseconds($0.until) },
                         readFailingSince: carry.readFailingSince.map(loginMilliseconds),
                         readFailureKind: carry.readFailureKind?.rawValue,
                         readFailureAt: carry.readFailureAt.map(loginMilliseconds),
                         remoteHeldUntil: carry.remoteHeldUntil.map(loginMilliseconds),
                         lastRemoteAttemptAt: carry.lastRemoteAttemptAt.map(loginMilliseconds),
                         configDir: subject.configDir)
    }
}

extension LoginCarry {
    /// 기록에서 carry 를 되돌린다. 모르는 토큰 철자면 nil 이다. 읽기 억제의 슬롯은 기록 자신의
    /// `configDir` 로 다시 유도하고, 유도나 억제가 무효면 억제를 두지 않는다. 미래 시각은 여기서 한 번만
    /// 깎는다 — 간격 하한 기준과 실패의 시작·시각은 지금 이하로, 보류와 억제의 끝은 최대치 이하로.
    static func restored(_ record: LoginCarryRecord, now: Date, policy: LoginJudgePolicy) -> LoginCarry? {
        guard let token = LoginToken(rawValue: record.token) else { return nil }
        let holdLimit = now.addingTimeInterval(loginInterval(policy.maxRetryAfterHold))
        let failureKind = record.readFailureKind.flatMap(CredentialReadFailureKind.init(rawValue:))

        var suspension: LoginReadSuspension?
        if let valid = record.validSuspension(now: now),
           case .service(let slot) = LoginSlotNaming.service(forConfigDir: record.configDir) {
            suspension = LoginReadSuspension(slot: slot, until: valid.until)
        }
        return LoginCarry(token: token,
                          revokedGeneration: record.revokedGeneration,
                          revokedByRemote: record.revokedByRemote,
                          readSuspension: suspension,
                          readFailingSince: record.readFailingSince.map { min(loginDate(milliseconds: $0), now) },
                          remoteHeldUntil: record.remoteHeldUntil.map { min(loginDate(milliseconds: $0), holdLimit) },
                          lastRemoteAttemptAt: record.lastRemoteAttemptAt.map {
                              min(loginDate(milliseconds: $0), now)
                          },
                          readFailureKind: failureKind,
                          readFailureAt: failureKind == nil ? nil : record.readFailureAt.map {
                              min(loginDate(milliseconds: $0), now)
                          })
    }
}

/// 다시 읽기 요청(ms)이 읽기 억제를 푸는가. 마지막 실패와 같은 시각이거나 그 뒤의 요청만 푼다 — 요청 뒤에
/// 다시 실패했으면 그 요청은 이미 쓰였다. 실패 시각을 모르면 요청이 푼다.
private func readRequestReleases(_ requestedAt: Int64?, failureAt: Int64?) -> Bool {
    guard let requestedAt else { return false }
    guard let failureAt else { return true }
    return requestedAt >= failureAt
}

func loginInterval(_ duration: Duration) -> TimeInterval {
    let parts = duration.components
    return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
}

func loginMilliseconds(_ date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
}

/// `loginMilliseconds` 의 역. `Date` 는 2001년 기준 초를 담으므로 1970년 기준 값이 그 변환에서 한 칸
/// 아래로 떨어질 수 있다 — 만든 `Date` 가 같은 밀리초로 읽힐 때까지 가장 가까운 위 값으로 올린다.
func loginDate(milliseconds: Int64) -> Date {
    var date = Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
    while loginMilliseconds(date) < milliseconds {
        date = Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.nextUp)
    }
    return date
}
