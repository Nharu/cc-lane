import Foundation
import os
import Testing
@testable import CCLaneKit

// 마감과 쐐기. keychain 호출은 취소를 따르지 않으므로, 붙들린 읽기는 재개되지 않고 취소를 무시하는
// 대역으로 만든다 — 취소를 따르는 대역 위에서는 구조적 경쟁도 이 시험들을 통과한다.
// 붙든 읽기는 시험이 돌아가기 전에 언제나 놓는다.

/// 감싼 대역에 닿는 호출의 진행 중 수를 잰다. 호출 안에서 한 번 양보해, 겹치는 호출이 있으면
/// 그 겹침이 계측에 드러나게 한다.
private final class LoginMeteredReader: LoginCredentialReading {
    private struct Counts {
        var inFlight = 0
        var peak = 0
    }

    private let inner: LoginScriptedCredentials
    private let counts = OSAllocatedUnfairLock(initialState: Counts())

    init(_ inner: LoginScriptedCredentials) {
        self.inner = inner
    }

    var peak: Int { counts.withLock { $0.peak } }

    func exists(_ slot: KeychainSlot) async -> LoginSlotPresence {
        enter()
        await Task.yield()
        let presence = await inner.exists(slot)
        leave()
        return presence
    }

    func read(_ slot: KeychainSlot) async -> LoginCredentialRead {
        enter()
        await Task.yield()
        let read = await inner.read(slot)
        leave()
        return read
    }

    private func enter() {
        counts.withLock { c in
            c.inFlight += 1
            c.peak = max(c.peak, c.inFlight)
        }
    }

    private func leave() {
        counts.withLock { $0.inFlight -= 1 }
    }
}

@Suite struct LoginKeychainRelayTests {
    private typealias F = LoginFixtures

    private static func expiry(_ clock: LoginTestClock) -> Int64 {
        clock.milliseconds + 2 * 3600 * 1000
    }

    private static let credentialLimit = LoginVerdict.ok(.localCredential(.remoteNotRequested, horizonPassed: false))

    /// 릴레이가 비워질 때까지 양보한다. 벽시계로 자지 않는다.
    private static func waitUntilIdle(_ relay: LoginKeychainRelay) async -> Bool {
        for _ in 0..<1_000_000 {
            if relay.occupiedSince == nil { return true }
            await Task.yield()
        }
        return relay.occupiedSince == nil
    }

    /// 주체 `one` 은 살아 있는 자격, `two` 는 읽기가 붙들린다. 나머지는 각본만 있다.
    private static func wedgeScript(_ clock: LoginTestClock) -> LoginScriptedCredentials {
        LoginScriptedCredentials(
            exists: [F.service("one"): [.present], F.service("two"): [.present],
                     F.service("three"): [.present], F.service("four"): [.present],
                     F.service("gone"): [.absent]],
            reads: [F.service("one"): [F.live(1, expiresAt: expiry(clock))],
                    F.service("three"): [F.live(3, expiresAt: expiry(clock))],
                    F.service("four"): [F.live(4, expiresAt: expiry(clock))]])
    }

    private static let wedgeRequests = ["one", "two", "three", "four"].map { loginRequest($0, depth: .credential) }

    /// 넷을 묶은 판정을 한 번 돌리고 마감을 당겨 릴레이를 쐐기에 건다. 돌아올 때 `two` 의 읽기는 아직 붙들려 있다.
    private static func wedge(_ rig: LoginJudgeRig) async -> [LoginJudgment] {
        await rig.credentials.holdNextRead(of: F.service("two"))
        let running = Task { await rig.judge.judge(wedgeRequests) }
        await rig.credentials.waitUntilHeld()
        rig.arming.pullLatest()
        return await running.value
    }

    // MARK: - 마감과 쐐기

    @Test func deadlineAbandonsTheHeldReadAndReturns() async {
        let clock = LoginTestClock()
        let rig = LoginJudgeRig(clock: clock, credentials: Self.wedgeScript(clock))
        let result = await Self.wedge(rig)

        #expect(await rig.credentials.heldCount == 1)
        #expect(result.map(\.subject.id) == ["one", "two", "three", "four"])
        #expect(result[0].verdict == Self.credentialLimit)
        #expect(result[1...].allSatisfy { $0.verdict == .unobserved(.deadlineExceeded) })
        #expect(await rig.credentials.readCalls == [F.service("one"), F.service("two")])

        await rig.credentials.release(with: .entryMissing)
        #expect(await Self.waitUntilIdle(rig.relay))
    }

    @Test func wedgedRelayRefusesEveryKeychainStepWithoutCalling() async {
        let clock = LoginTestClock()
        let rig = LoginJudgeRig(clock: clock, credentials: Self.wedgeScript(clock))
        _ = await Self.wedge(rig)
        let wedgedAt = clock.now()
        #expect(rig.relay.occupiedSince == wedgedAt)
        let callsBefore = await rig.credentials.callCount

        clock.advance(by: 60)
        let second = await rig.judge.judge(["one", "two", "three"].map { loginRequest($0) })
        #expect(second.allSatisfy { $0.verdict == .unobserved(.keychainWedged(since: wedgedAt)) })
        #expect(await rig.credentials.callCount == callsBefore)

        await rig.credentials.release(with: .entryMissing)
        #expect(await Self.waitUntilIdle(rig.relay))
    }

    @Test func absentSlotUnderWedgeIsNotLoggedOut() async {
        let clock = LoginTestClock()
        let rig = LoginJudgeRig(clock: clock, credentials: Self.wedgeScript(clock))
        _ = await Self.wedge(rig)
        let wedgedAt = clock.now()

        let loggedOut = LoginCarry(token: .loggedOut, revokedGeneration: nil, revokedByRemote: false,
                                   readSuspension: nil, readFailingSince: nil, remoteHeldUntil: nil,
                                   lastRemoteAttemptAt: nil)
        let result = await rig.judge.judge([loginRequest("gone"),
                                            loginRequest("gone", previous: loggedOut, id: "gone-before")])
        for judgment in result {
            #expect(judgment.verdict != .loggedOut)
            #expect(judgment.verdict == .unobserved(.keychainWedged(since: wedgedAt)))
        }
        #expect(result[0].carry.token == .ok)
        #expect(result[1].carry.token == .loggedOut)
        #expect(await rig.plaintext.callCount == 0)

        await rig.credentials.release(with: .entryMissing)
        #expect(await Self.waitUntilIdle(rig.relay))
    }

    @Test func releasedRelayReadsNormallyAgain() async {
        let clock = LoginTestClock()
        let rig = LoginJudgeRig(clock: clock, credentials: Self.wedgeScript(clock))
        _ = await Self.wedge(rig)

        await rig.credentials.release(with: F.live(2, expiresAt: Self.expiry(clock)))
        #expect(await Self.waitUntilIdle(rig.relay))

        let third = await rig.judge.judge([loginRequest("three", depth: .credential)])
        #expect(third[0].verdict == Self.credentialLimit)
        #expect(await rig.credentials.readCalls.last == F.service("three"))
    }

    @Test func lateResumeIntoAbandonedCallLeavesNoTrace() async {
        let clock = LoginTestClock()
        let rig = LoginJudgeRig(clock: clock, credentials: Self.wedgeScript(clock))
        let abandoned = await Self.wedge(rig)

        // 버린 호출에 카나리 블롭으로 늦게 재개한다.
        await rig.credentials.release(with: F.live(2, expiresAt: Self.expiry(clock)))
        #expect(await Self.waitUntilIdle(rig.relay))
        let after = await rig.judge.judge(["one", "three"].map { loginRequest($0, depth: .credential) })

        let canaries = [F.accessCanary(2), F.refreshCanary(2)]
        var inspected: [String] = []
        loginCollectStrings(rig.relay, into: &inspected)
        for judgment in abandoned + after { loginCollectStrings(judgment, into: &inspected) }
        var dumped = ""
        dump(rig.relay, to: &dumped)
        inspected.append(dumped)
        inspected.append(String(reflecting: rig.relay))
        for text in inspected {
            #expect(!loginContainsCanary(text, canaries), "늦은 값이 남았다: \(text.prefix(80))")
        }
        #expect(abandoned[1].verdict == .unobserved(.deadlineExceeded))
        #expect(after.map(\.verdict) == [Self.credentialLimit, Self.credentialLimit])
    }

    @Test func overlappingJudgesShareOneCallAtATime() async {
        let clock = LoginTestClock()
        let credentials = Self.wedgeScript(clock)
        let metered = LoginMeteredReader(credentials)
        let relay = LoginKeychainRelay(reader: metered)
        let first = LoginJudgeRig(clock: clock, credentials: credentials, relay: relay)
        let second = LoginJudgeRig(clock: clock, credentials: credentials, relay: relay)

        await credentials.holdNextRead(of: F.service("two"))
        let running = Task { await first.judge.judge([loginRequest("two", depth: .credential)]) }
        await credentials.waitUntilHeld()
        let heldAt = clock.now()

        let overlapped = await second.judge.judge([loginRequest("one"), loginRequest("three")])
        #expect(overlapped.allSatisfy { $0.verdict == .unobserved(.keychainWedged(since: heldAt)) })
        #expect(await credentials.existsCalls == [F.service("two")])

        await credentials.release(with: F.live(2, expiresAt: Self.expiry(clock)))
        let finished = await running.value
        #expect(finished[0].verdict == Self.credentialLimit)
        #expect(metered.peak == 1)
        #expect(await Self.waitUntilIdle(relay))
    }

    @Test func completionHookClearsOccupancy() async {
        let clock = LoginTestClock()
        let rig = LoginJudgeRig(clock: clock, credentials: Self.wedgeScript(clock))

        _ = await rig.judge.judge([loginRequest("one", depth: .credential)])
        #expect(rig.relay.occupiedSince == nil)

        await rig.credentials.holdNextRead(of: F.service("two"))
        let running = Task { await rig.judge.judge([loginRequest("two", depth: .credential)]) }
        await rig.credentials.waitUntilHeld()
        #expect(rig.relay.occupiedSince == clock.now())
        await rig.credentials.release(with: .failed(.locked))
        let result = await running.value
        #expect(result[0].verdict == .ok(.presenceOnly(.readFailed(.locked))))
        #expect(rig.relay.occupiedSince == nil)

        // 버린 호출도 돌아오면 훅이 표시를 지운다.
        _ = await Self.wedge(rig)
        #expect(rig.relay.occupiedSince != nil)
        await rig.credentials.release(with: .failed(.timedOut))
        #expect(await Self.waitUntilIdle(rig.relay))
    }

    @Test func cancelledCallerStartsNoKeychainCall() async {
        let clock = LoginTestClock()
        let rig = LoginJudgeRig(clock: clock, credentials: Self.wedgeScript(clock))
        let gate = LoginHangGate()
        let running = Task {
            await gate.wait()
            return await rig.judge.judge(Self.wedgeRequests)
        }
        running.cancel()
        gate.open()
        let result = await running.value
        #expect(result.allSatisfy { $0.verdict == .unobserved(.cancelled) })
        #expect(await rig.credentials.callCount == 0)
    }

    @Test func cancellationMidBatchKeepsFinishedSubjects() async {
        let clock = LoginTestClock()
        let rig = LoginJudgeRig(clock: clock, credentials: Self.wedgeScript(clock))
        let handle = OSAllocatedUnfairLock<Task<[LoginJudgment], Never>?>(initialState: nil)
        await rig.credentials.setOnRead { _ in handle.withLock { $0 }?.cancel() }
        let gate = LoginHangGate()
        let running = Task {
            await gate.wait()
            return await rig.judge.judge(Self.wedgeRequests)
        }
        handle.withLock { $0 = running }
        gate.open()
        let result = await running.value
        #expect(result[0].verdict == Self.credentialLimit)
        #expect(result[1...].allSatisfy { $0.verdict == .unobserved(.cancelled) })
        #expect(await rig.credentials.readCalls == [F.service("one")])
    }

    @Test func oneCallInFlightAcrossLocalRemoteAndReread() async {
        let clock = LoginTestClock()
        let names = (0..<8).map { "n\($0)" }
        var exists: [String: [LoginSlotPresence]] = [:]
        var reads: [String: [LoginCredentialRead]] = [:]
        var answers: [(LoginBearerToken, [LoginRemoteResult])] = []
        for (index, name) in names.enumerated() {
            exists[F.service(name)] = [.present]
            reads[F.service(name)] = [F.live(index, expiresAt: Self.expiry(clock))]
            answers.append((F.bearer(index), index.isMultiple(of: 2) ? [.unauthorized] : [.confirmed]))
        }
        let credentials = LoginScriptedCredentials(exists: exists, reads: reads)
        let metered = LoginMeteredReader(credentials)
        let remote = LoginScriptedRemote(clock: clock, answers: answers)
        let rig = LoginJudgeRig(clock: clock, credentials: credentials, remote: remote,
                                relay: LoginKeychainRelay(reader: metered),
                                policy: LoginJudgePolicy(maxConcurrentRemote: 4, remoteCheckAllowed: { true })!)

        let result = await rig.judge.judge(names.map { loginRequest($0) })
        #expect(result.count == 8)
        // 로컬 8회에 401 을 받은 넷의 재읽기가 더해진다.
        #expect(await credentials.readCalls.count == 12)
        #expect(metered.peak == 1)
        #expect(await remote.maxInFlight <= 4)
    }

    @Test func disarmedDeadlineCannotAbandonTheNextCall() async {
        let clock = LoginTestClock()
        let rig = LoginJudgeRig(clock: clock, credentials: Self.wedgeScript(clock))

        let early = await rig.judge.judge([loginRequest("one", depth: .credential)])
        #expect(early[0].verdict == Self.credentialLimit)
        #expect(rig.arming.isDisarmed(0))

        await rig.credentials.holdNextRead(of: F.service("two"))
        let running = Task { await rig.judge.judge([loginRequest("two", depth: .credential)]) }
        await rig.credentials.waitUntilHeld()
        // 앞 호출의 방아쇠가 뒤늦게 울린다.
        rig.arming.pull(0)
        await rig.credentials.release(with: F.live(2, expiresAt: Self.expiry(clock)))
        let result = await running.value
        #expect(result[0].verdict == Self.credentialLimit)
        #expect(rig.relay.occupiedSince == nil)
    }
}

// MARK: - 반사 훑기

/// `value` 에서 반사로 닿는 모든 `String` 을 모은다.
func loginCollectStrings(_ value: Any, into strings: inout [String], depth: Int = 0) {
    if let text = value as? String {
        strings.append(text)
        return
    }
    guard depth < 32 else { return }
    for child in Mirror(reflecting: value).children {
        loginCollectStrings(child.value, into: &strings, depth: depth + 1)
    }
}

/// `text` 가 카나리나 그 12자 부분 문자열을 담는가.
func loginContainsCanary(_ text: String, _ canaries: [String]) -> Bool {
    for canary in canaries {
        let characters = Array(canary)
        guard characters.count >= 12 else {
            if text.contains(canary) { return true }
            continue
        }
        for start in 0...(characters.count - 12) where text.contains(String(characters[start..<(start + 12)])) {
            return true
        }
    }
    return false
}
