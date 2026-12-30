import Foundation
import Testing
@testable import CCLaneKit

// carry 기록 형식과 복원 입구. 기록 → 복원 왕복, 복원한 `previous` 로 부른 `next` 의 동등, 밀리초 내림,
// 복원 보정, 슬롯 재유도, 복원 뒤 판정기가 보는 간격 하한·보류·억제를 잰다.

@Suite struct LoginCarryRecordTests {
    private typealias F = LoginFixtures
    private static let policy = LoginJudgePolicy()!
    private static let t0 = Date(timeIntervalSince1970: 1_900_000_000)
    private static let name = "record"
    private static let slot = F.service(name)
    private static let hour: TimeInterval = 3600
    private static let day: TimeInterval = 24 * 3600

    private static func carry(_ token: LoginToken, generation: Int64? = nil, byRemote: Bool = false,
                              suspension: LoginReadSuspension? = nil, failingSince: Date? = nil,
                              heldUntil: Date? = nil, lastRemote: Date? = nil,
                              kind: CredentialReadFailureKind? = nil, failureAt: Date? = nil) -> LoginCarry {
        LoginCarry(token: token, revokedGeneration: generation, revokedByRemote: byRemote,
                   readSuspension: suspension, readFailingSince: failingSince,
                   remoteHeldUntil: heldUntil, lastRemoteAttemptAt: lastRemote,
                   readFailureKind: kind, readFailureAt: failureAt)
    }

    /// `carry` 를 든 판정. 기록은 판정 주체의 `configDir` 을 쓴다.
    private static func judgment(_ carry: LoginCarry, verdict: LoginVerdict = .loggedOut, at date: Date = t0,
                                 configDir: String = F.directory(name), generation: Int64? = nil,
                                 remoteAttemptAt: Date? = nil, slot: String? = slot) -> LoginJudgment {
        LoginJudgment(subject: LoginSubject(id: name, configDir: configDir), slotService: slot, verdict: verdict,
                      observedAt: date, generation: generation, remoteAttemptAt: remoteAttemptAt, carry: carry)
    }

    private static func record(_ carry: LoginCarry, configDir: String = F.directory(name)) -> LoginCarryRecord {
        judgment(carry, configDir: configDir).record
    }

    /// 거부가 세운 억제가 아직 끝나지 않은 시각에 복원한다.
    private static func roundTrip(_ carry: LoginCarry, now: Date = t0.addingTimeInterval(hour / 2)) -> LoginCarry? {
        LoginCarry.restored(record(carry), now: now, policy: policy)
    }

    private static let future = loginMilliseconds(t0) + 3_600_000

    /// 판정 종류마다 `next` 가 낸 carry.
    private static var producedCarries: [(String, LoginCarry)] {
        let remoteAt = t0.addingTimeInterval(-30)
        func next(_ verdict: LoginVerdict, previous: LoginCarry? = nil, generation: Int64? = nil,
                  remote: Date? = nil) -> LoginCarry {
            LoginCarry.next(after: judgment(.seeded(from: .ok), verdict: verdict, generation: generation,
                                            remoteAttemptAt: remote),
                            previous: previous, policy: policy)
        }
        return [
            ("ok", next(.ok(.remoteConfirmed), remote: remoteAt)),
            ("loggedOut", next(.loggedOut)),
            ("remoteRevoked", next(.revoked(.remote401Confirmed), generation: future, remote: remoteAt)),
            ("seededRevoked", .seeded(from: .revoked)),
            ("cliRevoked", next(.revoked(.cliMarkedDead))),
            ("misconfigured", next(.misconfigured(.empty))),
            ("throttled", next(.ok(.localCredential(.remoteThrottled(retryAfterSeconds: 120), horizonPassed: false)),
                               remote: remoteAt)),
            ("suspended", next(.ok(.presenceOnly(.readFailed(.untrustedAccess))))),
            ("timedOut", next(.ok(.presenceOnly(.readFailed(.timedOut))))),
        ]
    }

    // MARK: - C1 왕복

    @Test func everyVerdictKindRoundTrips() throws {
        for (label, original) in Self.producedCarries {
            let restored = try #require(Self.roundTrip(original), "\(label)")
            #expect(restored == original, "\(label)")
            #expect(Self.record(restored) == Self.record(original), "\(label)")
        }
    }

    @Test func boundaryValuesRoundTrip() throws {
        let values: [Int64?] = [nil, 0, 1, 999, 1000, loginMilliseconds(Self.t0) - 1, loginMilliseconds(Self.t0)]
        let now = Self.t0
        let kind = CredentialReadFailureKind.untrustedAccess.rawValue
        for value in values {
            for token in LoginToken.allCases {
                func record(suspendedUntil: Int64?, kind: String?) -> LoginCarryRecord {
                    LoginCarryRecord(token: token.rawValue, revokedGeneration: value, revokedByRemote: value != nil,
                                     readSuspensionUntil: suspendedUntil, readFailingSince: value,
                                     readFailureKind: kind, readFailureAt: value,
                                     remoteHeldUntil: value, lastRemoteAttemptAt: value,
                                     configDir: F.directory(Self.name))
                }
                let restored = try #require(LoginCarry.restored(record(suspendedUntil: value, kind: kind), now: now,
                                                                policy: Self.policy))
                // 이미 끝난 억제는 돌아오지 않고, 이어지는 실패가 없으면 종류도 돌아오지 않는다.
                #expect(Self.judgment(restored).record == record(suspendedUntil: nil, kind: value == nil ? nil : kind),
                        "\(token) \(String(describing: value))")
            }
        }
        // generation 은 시각이 아니므로 깎지 않는다.
        let far = LoginCarryRecord(token: LoginToken.revoked.rawValue, revokedGeneration: Int64.max,
                                   revokedByRemote: true, readSuspensionUntil: nil, readFailingSince: nil,
                                   remoteHeldUntil: nil, lastRemoteAttemptAt: nil, configDir: F.directory(Self.name))
        #expect(LoginCarry.restored(far, now: now, policy: Self.policy)?.revokedGeneration == Int64.max)
    }

    /// 고정 시드 무작위 2000개. 지금보다 앞선 시각과 정책 한도 안의 보류·억제만 만들어 보정이 걸리지 않게 한다.
    @Test func randomRecordsRoundTrip() throws {
        var random = SeededGenerator(seed: 0x5EED_CA77)
        let now = Self.t0
        let nowMs = loginMilliseconds(now)
        let directories = [F.directory("r0"), F.directory("r1/"), F.directory("r2 space"), "", "relative/dir"]
        for index in 0..<2000 {
            func past() -> Int64? { random.next() % 4 == 0 ? nil : nowMs - Int64(random.next() % 10_000_000_000) }
            func ahead(_ limit: TimeInterval) -> Int64? {
                random.next() % 4 == 0 ? nil : nowMs + 1 + Int64(random.next() % UInt64(limit * 1000))
            }
            let suspendedUntil = ahead(Self.hour)
            let failingSince = past()
            let kinds = CredentialReadFailureKind.allCases.filter { suspendedUntil == nil || $0.isDenial }
            let kind = suspendedUntil == nil && failingSince == nil
                ? nil : kinds[Int(random.next() % UInt64(kinds.count))]
            let failureAt = kind == nil ? nil : past()
            let configDir = directories[Int(random.next() % UInt64(directories.count))]
            let token = LoginToken.allCases[Int(random.next() % UInt64(LoginToken.allCases.count))]
            let record = LoginCarryRecord(token: token.rawValue,
                                          revokedGeneration: random.next() % 3 == 0 ? nil : Int64(random.next() >> 2),
                                          revokedByRemote: random.next() % 2 == 0,
                                          readSuspensionUntil: suspendedUntil, readFailingSince: failingSince,
                                          readFailureKind: kind?.rawValue, readFailureAt: failureAt,
                                          remoteHeldUntil: ahead(6 * Self.hour), lastRemoteAttemptAt: past(),
                                          configDir: configDir)
            let restored = try #require(LoginCarry.restored(record, now: now, policy: Self.policy), "\(index)")
            let back = Self.judgment(restored, configDir: configDir).record
            if case .service = LoginSlotNaming.service(forConfigDir: configDir) {
                #expect(back == record, "\(index)")
            } else {
                // 슬롯을 유도할 수 없는 기록은 억제를 되살리지 않는다.
                #expect(restored.readSuspension == nil, "\(index)")
                let expected = LoginCarryRecord(token: record.token, revokedGeneration: record.revokedGeneration,
                                                revokedByRemote: record.revokedByRemote, readSuspensionUntil: nil,
                                                readFailingSince: record.readFailingSince,
                                                readFailureKind: failingSince == nil ? nil : kind?.rawValue,
                                                readFailureAt: failingSince == nil ? nil : failureAt,
                                                remoteHeldUntil: record.remoteHeldUntil,
                                                lastRemoteAttemptAt: record.lastRemoteAttemptAt, configDir: configDir)
                #expect(back == expected, "\(index)")
            }
        }
    }

    // MARK: - C2 next 동등

    @Test func nextFromRestoredEqualsNextFromOriginal() throws {
        let verdicts: [LoginVerdict] = [
            .ok(.remoteConfirmed), .loggedOut, .revoked(.remote401Confirmed), .revoked(.cliMarkedDead),
            .misconfigured(.notAbsolute), .ok(.plaintextStore), .ok(.presenceOnly(.depthRequested)),
            .ok(.presenceOnly(.readFailed(.locked))), .ok(.presenceOnly(.credentialUnrecognized)),
            .ok(.localCredential(.remoteNotRequested, horizonPassed: false)),
            .ok(.localCredential(.remoteThrottled(retryAfterSeconds: nil), horizonPassed: false)),
            .unobserved(.keychainUnavailable), .unobserved(.keychainWedged(since: Self.t0.addingTimeInterval(-Self.hour))),
        ]
        let later = Self.t0.addingTimeInterval(Self.hour / 2)
        for (label, original) in Self.producedCarries {
            let restored = try #require(LoginCarry.restored(Self.record(original), now: later, policy: Self.policy))
            for verdict in verdicts {
                let probe = Self.judgment(.seeded(from: .ok), verdict: verdict, at: later, generation: Self.future,
                                          remoteAttemptAt: later)
                #expect(LoginCarry.next(after: probe, previous: restored, policy: Self.policy)
                        == LoginCarry.next(after: probe, previous: original, policy: Self.policy),
                        "\(label) \(verdict)")
            }
        }
    }

    // MARK: - C3 밀리초

    @Test func subMillisecondDatesComeBackFloored() throws {
        let fine = Self.t0.addingTimeInterval(-0.123_789)
        let ahead = Self.t0.addingTimeInterval(0.123_789)
        let original = Self.carry(.ok, suspension: LoginReadSuspension(slot: Self.slot, until: ahead),
                                  failingSince: fine, heldUntil: fine, lastRemote: fine,
                                  kind: .untrustedAccess, failureAt: fine)
        let record = Self.record(original)
        let floored = loginMilliseconds(fine)
        #expect(record.lastRemoteAttemptAt == floored)
        let restored = try #require(LoginCarry.restored(record, now: Self.t0, policy: Self.policy))
        let expected = loginDate(milliseconds: floored)
        #expect(restored.lastRemoteAttemptAt == expected)
        #expect(restored.readFailingSince == expected)
        #expect(restored.remoteHeldUntil == expected)
        #expect(restored.readFailureAt == expected)
        #expect(restored.readSuspension?.until == loginDate(milliseconds: loginMilliseconds(ahead)))
        #expect(loginMilliseconds(expected) == floored)
        #expect(expected <= fine)
    }

    // MARK: - C4 보정

    @Test func restorationCapsFutureTimes() throws {
        let now = Self.t0
        let far = now.addingTimeInterval(30 * Self.day)
        let original = Self.carry(.ok, suspension: LoginReadSuspension(slot: Self.slot, until: far),
                                  failingSince: far, heldUntil: far, lastRemote: far,
                                  kind: .untrustedAccess, failureAt: far)
        let restored = try #require(LoginCarry.restored(Self.record(original), now: now, policy: Self.policy))
        #expect(restored.lastRemoteAttemptAt == now)
        #expect(restored.readFailingSince == now)
        #expect(restored.remoteHeldUntil == now.addingTimeInterval(6 * Self.hour))
        #expect(restored.readSuspension?.until == now.addingTimeInterval(Self.hour))
        #expect(restored.readFailureAt == now)

        // 한도 안의 값은 그대로다.
        let near = Self.carry(.ok, suspension: LoginReadSuspension(slot: Self.slot, until: now.addingTimeInterval(60)),
                              failingSince: now.addingTimeInterval(-60), heldUntil: now.addingTimeInterval(60),
                              lastRemote: now.addingTimeInterval(-60),
                              kind: .interactionNotAllowed, failureAt: now.addingTimeInterval(-60))
        #expect(LoginCarry.restored(Self.record(near), now: now, policy: Self.policy) == near)
    }

    /// 거부 종류가 붙은, 아직 끝나지 않은 억제만 유효하다. 억제가 무효여도 이어지는 실패의 시계와 아는 종류는 남는다.
    @Test func onlyUnfinishedDenialsRestoreTheSuspension() throws {
        let nowMs = loginMilliseconds(Self.t0)
        func record(_ kind: String?, until: Int64, failingSince: Int64? = nowMs - 10) -> LoginCarryRecord {
            LoginCarryRecord(token: LoginToken.ok.rawValue, revokedGeneration: nil, revokedByRemote: false,
                             readSuspensionUntil: until, readFailingSince: failingSince,
                             readFailureKind: kind, readFailureAt: nowMs - 5,
                             remoteHeldUntil: nil, lastRemoteAttemptAt: nil, configDir: F.directory(Self.name))
        }
        let known = CredentialReadFailureKind.allCases.map(\.rawValue)
        for kind in known.map(Optional.some) + [nil, "", "Untrusted-Access", "someday"] {
            let subject = record(kind, until: nowMs + 60_000)
            let restored = try #require(LoginCarry.restored(subject, now: Self.t0, policy: Self.policy))
            let denied = kind == "untrusted-access" || kind == "interaction-not-allowed"
            #expect((subject.validSuspension(now: Self.t0) != nil) == denied, "\(kind ?? "nil")")
            #expect((restored.readSuspension != nil) == denied, "\(kind ?? "nil")")
            #expect(restored.readFailingSince == loginDate(milliseconds: nowMs - 10), "\(kind ?? "nil")")
            let recognized = kind.map(known.contains) ?? false
            #expect(restored.readFailureKind?.rawValue == (recognized ? kind : nil), "\(kind ?? "nil")")
            #expect((restored.readFailureAt != nil) == recognized, "\(kind ?? "nil")")
        }

        let denial = CredentialReadFailureKind.untrustedAccess
        #expect(record(denial.rawValue, until: nowMs).validSuspension(now: Self.t0) == nil)
        #expect(record(denial.rawValue, until: nowMs + 1).validSuspension(now: Self.t0)
                == CredentialReadSuspension(until: loginDate(milliseconds: nowMs + 1), kind: denial))
        #expect(record(denial.rawValue, until: nowMs + 86_400_000).validSuspension(now: Self.t0)
                == CredentialReadSuspension(until: Self.t0.addingTimeInterval(Self.hour), kind: denial))
        let ended = try #require(LoginCarry.restored(record(denial.rawValue, until: nowMs, failingSince: nil),
                                                     now: Self.t0, policy: Self.policy))
        #expect(ended == .seeded(from: .ok))
    }

    /// 마지막 실패와 같은 시각이거나 그 뒤의 다시 읽기 요청은 억제를 무시한다. 실패 시각이 없으면 어떤 요청이든 무시한다.
    @Test func readRequestOverridesTheSuspension() {
        let nowMs = loginMilliseconds(Self.t0)
        func record(failureAt: Int64?) -> LoginCarryRecord {
            LoginCarryRecord(token: LoginToken.ok.rawValue, revokedGeneration: nil, revokedByRemote: false,
                             readSuspensionUntil: nowMs + 60_000, readFailingSince: nowMs - 10,
                             readFailureKind: CredentialReadFailureKind.untrustedAccess.rawValue,
                             readFailureAt: failureAt,
                             remoteHeldUntil: nil, lastRemoteAttemptAt: nil, configDir: F.directory(Self.name))
        }
        let suspension = CredentialReadSuspension(until: loginDate(milliseconds: nowMs + 60_000), kind: .untrustedAccess)
        let known = record(failureAt: nowMs - 5)
        #expect(known.validSuspension(now: Self.t0, requestedAt: nil) == suspension)
        #expect(known.validSuspension(now: Self.t0, requestedAt: nowMs - 6) == suspension)
        #expect(known.validSuspension(now: Self.t0, requestedAt: nowMs - 5) == nil)
        #expect(known.validSuspension(now: Self.t0, requestedAt: nowMs - 4) == nil)

        let unknown = record(failureAt: nil)
        #expect(unknown.validSuspension(now: Self.t0) == suspension)
        #expect(unknown.validSuspension(now: Self.t0, requestedAt: nowMs - 6) == nil)
    }

    // MARK: - C5 슬롯 재유도

    @Test func suspensionSlotIsDerivedFromTheRecordsOwnDirectory() throws {
        let until = Self.t0.addingTimeInterval(Self.hour)
        let original = Self.carry(.ok, suspension: LoginReadSuspension(slot: F.service("elsewhere"), until: until),
                                  kind: .untrustedAccess)
        let record = Self.record(original, configDir: F.directory("own"))
        let restored = try #require(LoginCarry.restored(record, now: Self.t0, policy: Self.policy))
        #expect(restored.readSuspension == LoginReadSuspension(slot: F.service("own"), until: until))

        for invalid in ["", "   ", "relative/dir"] {
            let unslotted = Self.record(original, configDir: invalid)
            #expect(unslotted.readSuspensionUntil != nil)
            let back = try #require(LoginCarry.restored(unslotted, now: Self.t0, policy: Self.policy))
            #expect(back.readSuspension == nil, "\(invalid)")
        }
    }

    // MARK: - C6 모르는 철자

    @Test func unknownTokenSpellingRestoresNothing() {
        for spelling in ["", "OK", "logged-out", "unknown", LoginToken.ok.rawValue + " "] {
            let record = LoginCarryRecord(token: spelling, revokedGeneration: nil, revokedByRemote: false,
                                          readSuspensionUntil: nil, readFailingSince: nil, remoteHeldUntil: nil,
                                          lastRemoteAttemptAt: nil, configDir: F.directory(Self.name))
            #expect(LoginCarry.restored(record, now: Self.t0, policy: Self.policy) == nil, "\(spelling)")
        }
    }

    // MARK: - C7 토큰만

    @Test func tokenOnlyRecordBehavesLikeSeeded() {
        for token in LoginToken.allCases {
            let record = LoginCarryRecord(token: token.rawValue, revokedGeneration: nil, revokedByRemote: false,
                                          readSuspensionUntil: nil, readFailingSince: nil, remoteHeldUntil: nil,
                                          lastRemoteAttemptAt: nil, configDir: F.directory(Self.name))
            #expect(LoginCarry.restored(record, now: Self.t0, policy: Self.policy) == .seeded(from: token))
        }
    }

    // MARK: - C8 정책 기본값

    @Test func policyDefaultsArePinned() {
        let policy = Self.policy
        #expect(policy.remoteMinRemainingLife == .seconds(900))
        #expect(policy.remoteTimeout == .seconds(10))
        #expect(policy.confirmDelay == .seconds(10))
        #expect(policy.maxConcurrentRemote == 4)
        #expect(policy.batchDeadline == .seconds(120))
        #expect(policy.minRemoteSpacing == .seconds(600))
        #expect(policy.maxRetryAfterHold == .seconds(21_600))
        #expect(policy.readSuspensionPeriod == .seconds(3600))
        #expect(policy.readSuspensionPeriod == LoginJudgePolicy.deniedReadSuspension)
        #expect(policy.markedRevokeReleaseAfter == .seconds(86_400))
        #expect(policy.wedgeReleaseAfter == .seconds(1800))
        #expect(policy.remoteCheckAllowed() == false)
    }

    // MARK: - C10–C12 복원 뒤 판정기가 보는 깊이

    private struct Probe {
        let rig: LoginJudgeRig
        let clock: LoginTestClock

        init() {
            let clock = LoginTestClock(LoginCarryRecordTests.t0)
            let service = F.service(LoginCarryRecordTests.name)
            let expiry = clock.milliseconds + 2 * 3600 * 1000
            let credentials = LoginScriptedCredentials(exists: [service: [.present]],
                                                       reads: [service: [F.live(1, expiresAt: expiry)]])
            self.clock = clock
            rig = LoginJudgeRig(clock: clock, credentials: credentials)
        }

        /// 지금 시각으로 복원한 `previous` 로 `.remote` 요청 하나를 판정한다.
        func judge(_ record: LoginCarryRecord, at offset: TimeInterval) async throws -> LoginVerdict {
            clock.set(LoginCarryRecordTests.t0.addingTimeInterval(offset))
            let previous = try #require(LoginCarry.restored(record, now: clock.now(),
                                                            policy: LoginCarryRecordTests.policy))
            let result = await rig.judge.judge([loginRequest(LoginCarryRecordTests.name, previous: previous)])
            return try #require(result.first).verdict
        }
    }

    private static func local(_ limit: LocalLimit) -> LoginVerdict {
        .ok(.localCredential(limit, horizonPassed: false))
    }

    @Test func restoredSpacingHoldsUntilExactlyTheMinimum() async throws {
        let probe = Probe()
        let remote = Self.carry(.ok, lastRemote: Self.t0)
        let record = Self.record(remote)
        #expect(try await probe.judge(record, at: 300) == Self.local(.remoteSpacing))
        #expect(await probe.rig.remote.calls.isEmpty)
        let allowed = try await probe.judge(record, at: 600)
        #expect(allowed != Self.local(.remoteSpacing))
        #expect(await probe.rig.remote.calls.count == 1)
    }

    @Test func restoredRetryAfterHoldsUntilItEnds() async throws {
        let probe = Probe()
        let throttled = Self.carry(.ok, heldUntil: Self.t0.addingTimeInterval(1800), lastRemote: Self.t0)
        let record = Self.record(throttled)
        #expect(try await probe.judge(record, at: 900) == Self.local(.remoteHeld))
        #expect(try await probe.judge(record, at: 1799) == Self.local(.remoteHeld))
        #expect(await probe.rig.remote.calls.isEmpty)
        let released = try await probe.judge(record, at: 1800)
        #expect(released != Self.local(.remoteHeld))
        #expect(await probe.rig.remote.calls.count == 1)
    }

    @Test func restoredSuspensionLowersToPresence() async throws {
        let probe = Probe()
        let suspended = Self.carry(.ok, suspension: LoginReadSuspension(slot: Self.slot,
                                                                         until: Self.t0.addingTimeInterval(Self.hour)),
                                   failingSince: Self.t0, kind: .untrustedAccess, failureAt: Self.t0)
        #expect(try await probe.judge(Self.record(suspended), at: 60) == .ok(.presenceOnly(.readSuspended)))
        #expect(await probe.rig.credentials.readCalls.isEmpty)
    }

    /// 종류 없이 남은 옛 기록의 억제는 읽기를 막지 않는다.
    @Test func restoredSuspensionWithoutAKindReadsAgain() async throws {
        let probe = Probe()
        let kindless = Self.carry(.ok, suspension: LoginReadSuspension(slot: Self.slot,
                                                                        until: Self.t0.addingTimeInterval(Self.day)),
                                  failingSince: Self.t0)
        #expect(try await probe.judge(Self.record(kindless), at: 60) != .ok(.presenceOnly(.readSuspended)))
        #expect(await probe.rig.credentials.readCalls.count == 1)
    }

    // MARK: - C13 필드 집합

    @Test func recordFieldSetIsPinned() {
        let record = Self.record(Self.carry(.ok))
        let labels = Mirror(reflecting: record).children.compactMap(\.label)
        #expect(labels == ["token", "revokedGeneration", "revokedByRemote", "readSuspensionUntil", "readFailingSince",
                           "readFailureKind", "readFailureAt", "remoteHeldUntil", "lastRemoteAttemptAt", "configDir"])
        // 슬롯 이름은 기록에 없다.
        let suspended = Self.record(Self.carry(.ok, suspension: LoginReadSuspension(slot: Self.slot, until: Self.t0)))
        var reached: [String] = []
        loginCollectStrings(suspended, into: &reached)
        #expect(!reached.contains(Self.slot))
        #expect(reached.contains(F.directory(Self.name)))
    }
}
