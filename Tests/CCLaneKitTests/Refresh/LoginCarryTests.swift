import Foundation
import Testing
@testable import CCLaneKit

@Suite struct LoginCarryTests {
    private static let policy = LoginJudgePolicy()!
    private static let t0 = Date(timeIntervalSince1970: 1_900_000_000)
    private static let slot = LoginFixtures.service("carry")
    private static let ms: TimeInterval = 0.001
    private static let day: TimeInterval = 24 * 3600

    private func judgment(_ verdict: LoginVerdict, at date: Date = t0, generation: Int64? = nil,
                          remoteAttemptAt: Date? = nil, slot: String? = slot) -> LoginJudgment {
        LoginJudgment(subject: LoginFixtures.subject("carry"), slotService: slot, verdict: verdict,
                      observedAt: date, generation: generation, remoteAttemptAt: remoteAttemptAt,
                      carry: .seeded(from: .ok))
    }

    private func next(_ verdict: LoginVerdict, previous: LoginCarry?, at date: Date = t0,
                      generation: Int64? = nil, remoteAttemptAt: Date? = nil, slot: String? = slot,
                      policy: LoginJudgePolicy = policy) -> LoginCarry {
        LoginCarry.next(after: judgment(verdict, at: date, generation: generation,
                                        remoteAttemptAt: remoteAttemptAt, slot: slot),
                        previous: previous, policy: policy)
    }

    private static func carry(_ token: LoginToken, generation: Int64? = nil, byRemote: Bool = false,
                              suspension: LoginReadSuspension? = nil, failingSince: Date? = nil,
                              heldUntil: Date? = nil, lastRemote: Date? = nil,
                              kind: CredentialReadFailureKind? = nil, failureAt: Date? = nil) -> LoginCarry {
        LoginCarry(token: token, revokedGeneration: generation, revokedByRemote: byRemote,
                   readSuspension: suspension, readFailingSince: failingSince,
                   remoteHeldUntil: heldUntil, lastRemoteAttemptAt: lastRemote,
                   readFailureKind: kind, readFailureAt: failureAt)
    }

    private static let future = loginMilliseconds(t0) + 3_600_000
    private static let past = loginMilliseconds(t0) - 1
    private static let local = LoginVerdict.ok(.localCredential(.remoteNotRequested, horizonPassed: false))

    /// 이전 carry 의 표본: nil, 각 토큰, 시드, CLI 표시, 원격(generation 같음·다름·시간 만료).
    private static let priors: [(String, LoginCarry?)] = [
        ("nil", nil),
        ("ok", carry(.ok)),
        ("loggedOut", carry(.loggedOut)),
        ("misconfigured", carry(.misconfigured)),
        ("seededRevoked", .seeded(from: .revoked)),
        ("cliRevoked", carry(.revoked)),
        ("remoteRevokedLive", carry(.revoked, generation: future, byRemote: true)),
        ("remoteRevokedExpired", carry(.revoked, generation: past, byRemote: true)),
    ]

    @Test func seededCarryHoldsOnlyTheToken() {
        let seeded = LoginCarry.seeded(from: .revoked)
        #expect(seeded == Self.carry(.revoked))
        #expect(seeded.revokedGeneration == nil)
        #expect(!seeded.revokedByRemote)
    }

    @Test func truthTableTokens() {
        for (name, prior) in Self.priors {
            // 모두 지우는 판정
            #expect(next(.misconfigured(.empty), previous: prior) == Self.carry(.misconfigured), "\(name)")
            #expect(next(.loggedOut, previous: prior) == Self.carry(.loggedOut), "\(name)")
            // revoke 판정
            let cli = next(.revoked(.cliMarkedDead), previous: prior)
            #expect(cli.token == .revoked && cli.revokedGeneration == nil && !cli.revokedByRemote, "\(name)")
            let remote = next(.revoked(.remote401Confirmed), previous: prior, generation: Self.future)
            #expect(remote.token == .revoked && remote.revokedGeneration == Self.future && remote.revokedByRemote, "\(name)")
            // 원격 확인과 평문은 revoke 를 지운다
            let confirmed = next(.ok(.remoteConfirmed), previous: prior)
            #expect(confirmed.token == .ok && confirmed.revokedGeneration == nil && !confirmed.revokedByRemote, "\(name)")
            #expect(next(.ok(.plaintextStore), previous: prior).token == .ok, "\(name)")

            // 자격 깊이: 살아 있는 원격 revoke 와 generation 이 같을 때만 revoked
            let sameGeneration = next(Self.local, previous: prior, generation: Self.future)
            let otherGeneration = next(Self.local, previous: prior, generation: Self.future + 1)
            #expect(sameGeneration.token == (name == "remoteRevokedLive" ? .revoked : .ok), "\(name)")
            #expect(otherGeneration.token == .ok, "\(name)")
            #expect(otherGeneration.revokedGeneration == nil && !otherGeneration.revokedByRemote, "\(name)")

            // 존재만: 살아 있는 revoke(원격·CLI·시드)는 revoked
            let presence = next(.ok(.presenceOnly(.depthRequested)), previous: prior)
            let liveRevoke = ["seededRevoked", "cliRevoked", "remoteRevokedLive"].contains(name)
            #expect(presence.token == (liveRevoke ? .revoked : .ok), "\(name)")

            // 미관측: 시간 해제 뒤의 이전 토큰, 없으면 ok
            let unobserved = next(.unobserved(.keychainUnavailable), previous: prior)
            let expected: LoginToken = switch name {
            case "nil", "ok", "remoteRevokedExpired": .ok
            case "loggedOut": .loggedOut
            case "misconfigured": .misconfigured
            default: .revoked
            }
            #expect(unobserved.token == expected, "\(name)")
            #expect(next(.unobserved(.deadlineExceeded), previous: prior).token == expected, "\(name)")
            #expect(next(.unobserved(.cancelled), previous: prior).token == expected, "\(name)")
            #expect(next(.unobserved(.plaintextUnknown), previous: prior).token == expected, "\(name)")
        }
    }

    @Test func remoteRevokeReleasesAtItsGeneration() {
        let generation = loginMilliseconds(Self.t0)
        let prior = Self.carry(.revoked, generation: generation, byRemote: true)
        let before = next(.unobserved(.keychainUnavailable), previous: prior, at: Self.t0.addingTimeInterval(-Self.ms))
        #expect(before.token == .revoked)
        let at = next(.unobserved(.keychainUnavailable), previous: prior, at: Self.t0)
        #expect(at.token == .ok)
        #expect(at.revokedGeneration == nil && !at.revokedByRemote)
    }

    @Test(arguments: [(ReadFailure.interactionNotAllowed, CredentialReadFailureKind.interactionNotAllowed),
                      (.untrustedAccess, .untrustedAccess)])
    func denialsSuspendReadsForAnHour(failure: ReadFailure, kind: CredentialReadFailureKind) {
        let carry = next(.ok(.presenceOnly(.readFailed(failure))), previous: nil)
        let until = Self.t0.addingTimeInterval(3600)
        #expect(until == Self.t0.addingTimeInterval(loginInterval(LoginJudgePolicy.deniedReadSuspension)))
        #expect(carry.readSuspension == LoginReadSuspension(slot: Self.slot, until: until))
        #expect(carry.readFailingSince == Self.t0)
        #expect(carry.readFailureKind == kind && carry.readFailureAt == Self.t0)
    }

    @Test(arguments: [(ReadFailure.timedOut, CredentialReadFailureKind.timedOut), (.locked, .keychainLocked),
                      (.nativeFailure(-25293), .nativeFailure), (.commandFailed(exitCode: 1), .commandFailed),
                      (.emptyResult, .emptyResult)])
    func otherFailuresSetOnlyTheClock(failure: ReadFailure, kind: CredentialReadFailureKind) {
        let carry = next(.ok(.presenceOnly(.readFailed(failure))), previous: nil)
        #expect(carry.readSuspension == nil)
        #expect(carry.readFailingSince == Self.t0)
        #expect(carry.readFailureKind == kind && carry.readFailureAt == Self.t0)
    }

    /// 읽지 않은 판정은 실패의 종류와 시각을 잇고, 새 실패는 둘을 바꾸며, 억제와 이어지는 실패가 모두
    /// 사라지면 함께 사라진다.
    @Test func failureKindFollowsTheSuspensionAndTheClock() {
        let start = next(.ok(.presenceOnly(.readFailed(.untrustedAccess))), previous: nil)
        let later = Self.t0.addingTimeInterval(60)
        for unread: LoginVerdict in [.ok(.presenceOnly(.readSuspended)), .ok(.presenceOnly(.depthRequested)),
                                     .ok(.plaintextStore), .unobserved(.deadlineExceeded),
                                     .unobserved(.keychainUnavailable)] {
            let kept = next(unread, previous: start, at: later)
            #expect(kept.readFailureKind == .untrustedAccess && kept.readFailureAt == Self.t0, "\(unread)")
        }
        let renewed = next(.ok(.presenceOnly(.readFailed(.timedOut))), previous: start, at: later)
        #expect(renewed.readFailureKind == .timedOut && renewed.readFailureAt == later)
        #expect(renewed.readFailingSince == Self.t0)

        for clearing: LoginVerdict in [.ok(.presenceOnly(.credentialUnrecognized)), Self.local, .ok(.remoteConfirmed),
                                       .revoked(.cliMarkedDead), .loggedOut, .misconfigured(.notAbsolute)] {
            let cleared = next(clearing, previous: start, at: later)
            #expect(cleared.readFailureKind == nil && cleared.readFailureAt == nil, "\(clearing)")
        }
        // 슬롯이 바뀌면 억제가 사라지고, 이어지는 실패까지 없으면 종류도 남지 않는다.
        let moved = next(.ok(.plaintextStore), previous: start, at: later, slot: "other")
        #expect(moved.readSuspension == nil && moved.readFailureKind == nil && moved.readFailureAt == nil)
        // 원격 revoke 의 시간 해제도 종류와 시각을 잇는다.
        let expired = Self.carry(.revoked, generation: Self.past, byRemote: true, failingSince: Self.t0,
                                 kind: .timedOut, failureAt: Self.t0)
        let released = next(.unobserved(.cancelled), previous: expired, at: later)
        #expect(released.token == .ok && released.readFailureKind == .timedOut && released.readFailureAt == Self.t0)
    }

    @Test(arguments: [ReadFailure.timedOut, .interactionNotAllowed, .untrustedAccess, .locked,
                      .nativeFailure(-25293), .commandFailed(exitCode: 1), .emptyResult])
    func nonRemoteRevokeReleasesAfterTheReadFailingPeriod(failure: ReadFailure) {
        for prior in [LoginCarry.seeded(from: .revoked), Self.carry(.revoked)] {
            let first = next(.ok(.presenceOnly(.readFailed(failure))), previous: prior)
            #expect(first.token == .revoked)
            let justBefore = next(.ok(.presenceOnly(.readFailed(failure))), previous: first,
                                  at: Self.t0.addingTimeInterval(Self.day - Self.ms))
            #expect(justBefore.token == .revoked)
            #expect(justBefore.readFailingSince == Self.t0)
            let at = next(.ok(.presenceOnly(.readFailed(failure))), previous: first,
                          at: Self.t0.addingTimeInterval(Self.day))
            #expect(at.token == .ok)
        }
        // 원격 revoke 는 이 규칙으로 풀리지 않는다.
        let remote = Self.carry(.revoked, generation: loginMilliseconds(Self.t0) + Int64(Self.day * 4000), byRemote: true,
                                failingSince: Self.t0)
        let later = next(.ok(.presenceOnly(.readFailed(failure))), previous: remote,
                         at: Self.t0.addingTimeInterval(Self.day * 2))
        #expect(later.token == .revoked)
    }

    @Test func failingClockPreservationAndClearing() {
        let start = Self.carry(.ok, failingSince: Self.t0)
        let later = Self.t0.addingTimeInterval(60)
        #expect(next(.ok(.presenceOnly(.readFailed(.locked))), previous: start, at: later).readFailingSince == Self.t0)
        #expect(next(.ok(.presenceOnly(.readSuspended)), previous: start, at: later).readFailingSince == Self.t0)
        #expect(next(.ok(.presenceOnly(.depthRequested)), previous: start, at: later).readFailingSince == Self.t0)
        #expect(next(.unobserved(.deadlineExceeded), previous: start, at: later).readFailingSince == Self.t0)
        #expect(next(.ok(.presenceOnly(.readFailed(.locked))), previous: start, at: later, slot: "other").readFailingSince == Self.t0)
        for clearing: LoginVerdict in [.ok(.presenceOnly(.credentialUnrecognized)), Self.local, .ok(.remoteConfirmed),
                                       .revoked(.cliMarkedDead), .loggedOut, .misconfigured(.notAbsolute),
                                       .ok(.plaintextStore)] {
            #expect(next(clearing, previous: start, at: later).readFailingSince == nil, "\(clearing)")
        }
    }

    @Test func suspensionClearsOnSlotChangeAndProjection() {
        let suspension = LoginReadSuspension(slot: Self.slot, until: Self.t0.addingTimeInterval(60))
        let start = Self.carry(.ok, suspension: suspension)
        #expect(next(.ok(.presenceOnly(.readSuspended)), previous: start).readSuspension == suspension)
        #expect(next(.ok(.presenceOnly(.readSuspended)), previous: start, slot: "other").readSuspension == nil)
        #expect(next(.ok(.presenceOnly(.credentialUnrecognized)), previous: start).readSuspension == nil)
        #expect(next(Self.local, previous: start).readSuspension == nil)
        #expect(next(.loggedOut, previous: start).readSuspension == nil)
        #expect(next(.misconfigured(.empty), previous: start).readSuspension == nil)
        // 다시 거부되면 다시 선다.
        let renewed = next(.ok(.presenceOnly(.readFailed(.untrustedAccess))), previous: start,
                           at: Self.t0.addingTimeInterval(60))
        #expect(renewed.readSuspension?.until == Self.t0.addingTimeInterval(60 + 3600))
    }

    /// 다시 읽기 요청은 마지막 실패와 같은 시각이거나 그 뒤일 때만 억제를 비우고, 다른 기억은 그대로 둔다.
    @Test func readRequestReleasesOnlyTheSuspension() {
        func suspended(_ suspension: LoginReadSuspension?, failureAt: Date?) -> LoginCarry {
            Self.carry(.revoked, generation: Self.future, byRemote: true, suspension: suspension,
                       failingSince: Self.t0.addingTimeInterval(-60), heldUntil: Self.t0.addingTimeInterval(120),
                       lastRemote: Self.t0.addingTimeInterval(-30), kind: .untrustedAccess, failureAt: failureAt)
        }
        let suspension = LoginReadSuspension(slot: Self.slot, until: Self.t0.addingTimeInterval(3600))
        let start = suspended(suspension, failureAt: Self.t0)
        let failedAt = loginMilliseconds(Self.t0)
        #expect(start.released(byReadRequestAt: nil) == start)
        #expect(start.released(byReadRequestAt: failedAt - 1) == start)
        #expect(start.released(byReadRequestAt: failedAt) == suspended(nil, failureAt: Self.t0))
        #expect(start.released(byReadRequestAt: failedAt + 1) == suspended(nil, failureAt: Self.t0))
        #expect(suspended(suspension, failureAt: nil).released(byReadRequestAt: failedAt) == suspended(nil, failureAt: nil))
    }

    @Test func wedgeReleasesCarriedNonOkAfterThePeriod() {
        let since = Self.t0
        let wedgePeriod: TimeInterval = 30 * 60
        let priors: [LoginCarry] = [Self.carry(.loggedOut), Self.carry(.revoked),
                                    Self.carry(.revoked, generation: loginMilliseconds(Self.t0) + Int64(Self.day * 1000), byRemote: true)]
        for prior in priors {
            let before = next(.unobserved(.keychainWedged(since: since)), previous: prior,
                              at: since.addingTimeInterval(wedgePeriod - Self.ms))
            #expect(before.token == prior.token)
            let at = next(.unobserved(.keychainWedged(since: since)), previous: prior,
                          at: since.addingTimeInterval(wedgePeriod))
            #expect(at.token == .ok)
        }
        #expect(next(.unobserved(.keychainWedged(since: since)), previous: Self.carry(.ok),
                     at: since.addingTimeInterval(wedgePeriod)).token == .ok)
    }

    @Test func retryAfterHoldIsCappedAndSpacingMemoryFollowsAttempts() {
        let throttled = LoginVerdict.ok(.localCredential(.remoteThrottled(retryAfterSeconds: 120), horizonPassed: false))
        #expect(next(throttled, previous: nil).remoteHeldUntil == Self.t0.addingTimeInterval(120))
        let unspecified = LoginVerdict.ok(.localCredential(.remoteThrottled(retryAfterSeconds: nil), horizonPassed: false))
        #expect(next(unspecified, previous: nil).remoteHeldUntil == Self.t0.addingTimeInterval(1800))
        let huge = LoginVerdict.ok(.localCredential(.remoteThrottled(retryAfterSeconds: 10 * 24 * 3600), horizonPassed: false))
        #expect(next(huge, previous: nil).remoteHeldUntil == Self.t0.addingTimeInterval(6 * 3600))

        let earlier = Self.t0.addingTimeInterval(-600)
        let prior = Self.carry(.ok, lastRemote: earlier)
        #expect(next(Self.local, previous: prior).lastRemoteAttemptAt == earlier)
        #expect(next(Self.local, previous: prior, remoteAttemptAt: Self.t0).lastRemoteAttemptAt == Self.t0)
    }

    @Test func injectedPolicyMovesEveryBoundary() throws {
        let custom = try #require(LoginJudgePolicy(maxRetryAfterHold: .seconds(100),
                                                   readSuspensionPeriod: .seconds(600),
                                                   markedRevokeReleaseAfter: .seconds(7200),
                                                   wedgeReleaseAfter: .seconds(300)))
        let throttled = LoginVerdict.ok(.localCredential(.remoteThrottled(retryAfterSeconds: 120), horizonPassed: false))
        #expect(next(throttled, previous: nil, policy: custom).remoteHeldUntil == Self.t0.addingTimeInterval(100))

        // 억제의 길이와 해제 시계는 서로를 움직이지 않는다.
        let suspended = next(.ok(.presenceOnly(.readFailed(.untrustedAccess))), previous: .seeded(from: .revoked),
                             policy: custom)
        #expect(suspended.readSuspension?.until == Self.t0.addingTimeInterval(600))
        #expect(next(.ok(.presenceOnly(.readSuspended)), previous: suspended,
                     at: Self.t0.addingTimeInterval(7200 - Self.ms), policy: custom).token == .revoked)
        #expect(next(.ok(.presenceOnly(.readSuspended)), previous: suspended,
                     at: Self.t0.addingTimeInterval(7200), policy: custom).token == .ok)
        let shortened = try #require(LoginJudgePolicy(readSuspensionPeriod: .seconds(600)))
        #expect(next(.ok(.presenceOnly(.readSuspended)), previous: suspended,
                     at: Self.t0.addingTimeInterval(Self.day - Self.ms), policy: shortened).token == .revoked)
        #expect(next(.ok(.presenceOnly(.readSuspended)), previous: suspended,
                     at: Self.t0.addingTimeInterval(Self.day), policy: shortened).token == .ok)

        #expect(next(.unobserved(.keychainWedged(since: Self.t0)), previous: Self.carry(.loggedOut),
                     at: Self.t0.addingTimeInterval(300 - Self.ms), policy: custom).token == .loggedOut)
        #expect(next(.unobserved(.keychainWedged(since: Self.t0)), previous: Self.carry(.loggedOut),
                     at: Self.t0.addingTimeInterval(300), policy: custom).token == .ok)
    }
}
