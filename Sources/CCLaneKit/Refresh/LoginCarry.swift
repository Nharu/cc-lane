import Foundation

// 판정 사이의 기억. 호출자가 id 마다 메모리에 들고 다음 요청의 `previous` 로 돌려준다.
// 판정기는 직렬화하지 않고, 토큰에서 유도한 값을 담지 않는다.

/// 프롬프트·쐐기·거부가 되풀이될 슬롯의 읽기를 `.presence` 로 낮추는 억제.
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

    init(token: LoginToken, revokedGeneration: Int64?, revokedByRemote: Bool,
         readSuspension: LoginReadSuspension?, readFailingSince: Date?,
         remoteHeldUntil: Date?, lastRemoteAttemptAt: Date?) {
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
                              lastRemoteAttemptAt: lastRemoteAttemptAt)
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
                              remoteHeldUntil: heldUntil, lastRemoteAttemptAt: lastRemoteAttemptAt)
        case .presenceOnly(let reason):
            var suspension = prior?.readSuspension(keptFor: judgment.slotService)
            var failingSince = prior?.readFailingSince
            switch reason {
            case .readFailed(let failure):
                failingSince = failingSince ?? now
                if failure.suspendsReads, let slot = judgment.slotService {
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
                   now.timeIntervalSince(since) >= loginInterval(policy.readSuspensionPeriod) {
                    token = .ok
                }
            }
            return LoginCarry(token: token,
                              revokedGeneration: prior?.revokedGeneration,
                              revokedByRemote: prior?.revokedByRemote ?? false,
                              readSuspension: suspension, readFailingSince: failingSince,
                              remoteHeldUntil: heldUntil, lastRemoteAttemptAt: lastRemoteAttemptAt)
        }
    }

    /// 원격 revoke 의 근거 토큰이 만료되면 그 revoke 를 버린다. 증거를 다시 관측할 수 없다.
    private func releasedByTime(at now: Date) -> LoginCarry {
        guard revokedByRemote, let generation = revokedGeneration,
              generation <= loginMilliseconds(now) else { return self }
        return LoginCarry(token: token == .revoked ? .ok : token,
                          revokedGeneration: nil, revokedByRemote: false,
                          readSuspension: readSuspension, readFailingSince: readFailingSince,
                          remoteHeldUntil: remoteHeldUntil, lastRemoteAttemptAt: lastRemoteAttemptAt)
    }

    /// 억제는 같은 슬롯에만 붙는다. 슬롯이 바뀌면 지운다.
    private func readSuspension(keptFor slot: String?) -> LoginReadSuspension? {
        guard let readSuspension, readSuspension.slot == slot else { return nil }
        return readSuspension
    }
}

extension ReadFailure {
    /// 되풀이할 때 비용이 드는 셋 — spawn 의 시간 초과, exit 36, ACL 거부 — 만 깊이를 낮춘다.
    var suspendsReads: Bool {
        switch self {
        case .timedOut, .interactionNotAllowed, .untrustedAccess:
            return true
        case .locked, .commandFailed, .nativeFailure, .emptyResult:
            return false
        }
    }
}

func loginInterval(_ duration: Duration) -> TimeInterval {
    let parts = duration.components
    return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
}

func loginMilliseconds(_ date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
}
