import Foundation
import os
import Testing
@testable import CCLaneKit

@Suite struct LoginJudgeTests {
    private typealias F = LoginFixtures

    private static func expiry(_ clock: LoginTestClock, in seconds: TimeInterval = 7200) -> Int64 {
        clock.milliseconds + Int64(seconds * 1000)
    }

    private static func local(_ limit: LocalLimit, horizon: Bool = false) -> LoginVerdict {
        .ok(.localCredential(limit, horizonPassed: horizon))
    }

    // MARK: - 계층

    @Test func invalidDirectoryIsMisconfiguredWithoutKeychainCalls() async {
        let rig = LoginJudgeRig()
        let requests = [LoginRequest(subject: LoginSubject(id: "e", configDir: ""), depth: .remote, previous: nil),
                        LoginRequest(subject: LoginSubject(id: "w", configDir: " \t"), depth: .remote, previous: nil),
                        LoginRequest(subject: LoginSubject(id: "r", configDir: "rel/dir"), depth: .remote, previous: nil)]
        let result = await rig.judge.judge(requests)
        #expect(result.map(\.verdict) == [.misconfigured(.empty), .misconfigured(.whitespaceOnly), .misconfigured(.notAbsolute)])
        #expect(result.allSatisfy { $0.slotService == nil && $0.carry.token == .misconfigured })
        #expect(await rig.credentials.callCount == 0)
    }

    @Test func slotUsesTheInjectedAccount() async {
        let credentials = LoginScriptedCredentials(exists: [F.service("a"): [.present]])
        let rig = LoginJudgeRig(credentials: credentials)
        _ = await rig.judge.judge([loginRequest("a", depth: .presence)])
        #expect(await credentials.accounts == [F.userName])
    }

    @Test func existenceErrorIsUnobserved() async {
        let rig = LoginJudgeRig(credentials: LoginScriptedCredentials(exists: [F.service("a"): [.failed]]))
        let result = await rig.judge.judge([loginRequest("a")])
        #expect(result[0].verdict == .unobserved(.keychainUnavailable))
    }

    @Test func presenceDepthStopsAfterExistence() async {
        let credentials = LoginScriptedCredentials(exists: [F.service("a"): [.present]])
        let rig = LoginJudgeRig(credentials: credentials)
        let result = await rig.judge.judge([loginRequest("a", depth: .presence)])
        #expect(result[0].verdict == .ok(.presenceOnly(.depthRequested)))
        #expect(await credentials.readCalls.isEmpty)
    }

    @Test func absenceConsultsThePlaintextStore() async {
        let plaintext = LoginScriptedPlaintext([F.directory("p"): true, F.directory("u"): Bool?.none])
        let rig = LoginJudgeRig(plaintext: plaintext)
        let result = await rig.judge.judge([loginRequest("p"), loginRequest("u"), loginRequest("n")])
        #expect(result.map(\.verdict) == [.ok(.plaintextStore), .unobserved(.plaintextUnknown), .loggedOut])
        #expect(await rig.credentials.existsCalls == [F.service("p"), F.service("u"), F.service("n"), F.service("n")])
    }

    @Test func requeryThatFindsTheSlotIsNotLoggedOut() async {
        let credentials = LoginScriptedCredentials(exists: [F.service("a"): [.absent, .present]],
                                                   reads: [F.service("a"): [.failed(.locked)]])
        let rig = LoginJudgeRig(credentials: credentials)
        let result = await rig.judge.judge([loginRequest("a")])
        #expect(result[0].verdict == .ok(.presenceOnly(.readFailed(.locked))))
        #expect(await credentials.existsCalls.count == 2)
    }

    @Test func requeryErrorIsUnobserved() async {
        let credentials = LoginScriptedCredentials(exists: [F.service("a"): [.absent, .failed]])
        let result = await LoginJudgeRig(credentials: credentials).judge.judge([loginRequest("a")])
        #expect(result[0].verdict == .unobserved(.keychainUnavailable))
    }

    @Test func readFailuresFallBackToProvenPresence() async {
        for failure in [ReadFailure.locked, .timedOut, .interactionNotAllowed, .commandFailed(exitCode: 2),
                        .nativeFailure(-25293), .emptyResult, .untrustedAccess] {
            let credentials = LoginScriptedCredentials(exists: [F.service("a"): [.present]],
                                                       reads: [F.service("a"): [.failed(failure)]])
            let result = await LoginJudgeRig(credentials: credentials).judge.judge([loginRequest("a")])
            #expect(result[0].verdict == .ok(.presenceOnly(.readFailed(failure))))
        }
    }

    @Test func readAbsenceReentersTheAbsenceBranch() async {
        let plaintext = LoginScriptedPlaintext([F.directory("p"): true])
        let credentials = LoginScriptedCredentials(
            exists: [F.service("p"): [.present], F.service("n"): [.present, .absent]],
            reads: [F.service("p"): [.entryMissing], F.service("n"): [.entryMissing]])
        let rig = LoginJudgeRig(credentials: credentials, plaintext: plaintext)
        let result = await rig.judge.judge([loginRequest("p"), loginRequest("n")])
        #expect(result.map(\.verdict) == [.ok(.plaintextStore), .loggedOut])
    }

    @Test func projectionShapesMapToVerdicts() async {
        let clock = LoginTestClock()
        let credentials = LoginScriptedCredentials(
            exists: [F.service("d"): [.present], F.service("u"): [.present], F.service("c"): [.present]],
            reads: [F.service("d"): [.blob(F.deadBlob)], F.service("u"): [.blob(Data("{}".utf8))],
                    F.service("c"): [F.live(1, expiresAt: Self.expiry(clock))]])
        let rig = LoginJudgeRig(clock: clock, credentials: credentials)
        let result = await rig.judge.judge([loginRequest("d"), loginRequest("u"), loginRequest("c", depth: .credential)])
        #expect(result.map(\.verdict) == [.revoked(.cliMarkedDead), .ok(.presenceOnly(.credentialUnrecognized)),
                                          Self.local(.remoteNotRequested)])
        #expect(result[2].generation == Self.expiry(clock))
        #expect(result[0].generation == nil)
        #expect(await rig.remote.calls.isEmpty)
    }

    @Test func carryLowersTheEffectiveDepth() async {
        let clock = LoginTestClock()
        let service = F.service("a")
        let credentials = LoginScriptedCredentials(exists: [service: [.present]],
                                                   reads: [service: [F.live(1, expiresAt: Self.expiry(clock))]])
        let rig = LoginJudgeRig(clock: clock, credentials: credentials)
        let now = clock.now()
        func carry(suspension: LoginReadSuspension? = nil, held: Date? = nil, last: Date? = nil) -> LoginCarry {
            LoginCarry(token: .ok, revokedGeneration: nil, revokedByRemote: false, readSuspension: suspension,
                       readFailingSince: nil, remoteHeldUntil: held, lastRemoteAttemptAt: last)
        }
        let result = await rig.judge.judge([
            loginRequest("a", previous: carry(suspension: LoginReadSuspension(slot: service, until: now.addingTimeInterval(1)))),
            loginRequest("a", previous: carry(suspension: LoginReadSuspension(slot: "other", until: now.addingTimeInterval(1))),
                         id: "other-slot"),
            loginRequest("a", previous: carry(held: now.addingTimeInterval(1))),
            loginRequest("a", previous: carry(last: now.addingTimeInterval(-599))),
            loginRequest("a", depth: .credential, previous: carry(suspension: LoginReadSuspension(slot: service, until: now))),
        ])
        #expect(result[0].verdict == .ok(.presenceOnly(.readSuspended)))
        #expect(result[1].verdict == .ok(.localCredential(.remoteUnavailable(status: 599), horizonPassed: false)))
        #expect(result[2].verdict == Self.local(.remoteHeld))
        #expect(result[3].verdict == Self.local(.remoteSpacing))
        #expect(result[4].verdict == Self.local(.remoteNotRequested))
    }

    // MARK: - 게이트

    @Test func gateBlocksNearExpiryAndMissingScope() async {
        let clock = LoginTestClock()
        let minLife: TimeInterval = 15 * 60
        let credentials = LoginScriptedCredentials(
            exists: [F.service("near"): [.present], F.service("edge"): [.present], F.service("scope"): [.present]],
            reads: [F.service("near"): [F.live(1, expiresAt: Self.expiry(clock, in: minLife - 0.001))],
                    F.service("edge"): [F.live(2, expiresAt: Self.expiry(clock, in: minLife))],
                    F.service("scope"): [F.live(3, expiresAt: Self.expiry(clock), scopes: ["user:inference"])]])
        let remote = LoginScriptedRemote(clock: clock, answers: [(F.bearer(2), [.confirmed])])
        let rig = LoginJudgeRig(clock: clock, credentials: credentials, remote: remote)
        let result = await rig.judge.judge([loginRequest("near"), loginRequest("edge"), loginRequest("scope")])
        #expect(result[0].verdict == Self.local(.accessTokenNearExpiry))
        #expect(result[1].verdict == .ok(.remoteConfirmed))
        #expect(result[2].verdict == Self.local(.scopeLacksProfile))
        #expect(result[0].remoteAttemptAt == nil && result[2].remoteAttemptAt == nil)
        // 각본의 0 번이 edge 의 토큰이다. 막힌 둘은 송신하지 않았다.
        #expect(await remote.calls.map(\.canary) == [0])
    }

    @Test func sendTimeRegateCatchesAClockThatMovedAfterTheLocalPhase() async {
        let clock = LoginTestClock()
        let minLife: TimeInterval = 15 * 60
        let credentials = LoginScriptedCredentials(
            exists: [F.service("a"): [.present], F.service("b"): [.present]],
            reads: [F.service("a"): [F.live(1, expiresAt: Self.expiry(clock, in: minLife + 1))],
                    F.service("b"): [F.live(2, expiresAt: Self.expiry(clock))]])
        let bService = F.service("b")
        await credentials.setOnRead { service in
            if service == bService { clock.advance(by: 2) }
        }
        let remote = LoginScriptedRemote(clock: clock, answers: [(F.bearer(1), [.confirmed]), (F.bearer(2), [.confirmed])])
        let rig = LoginJudgeRig(clock: clock, credentials: credentials, remote: remote)
        let result = await rig.judge.judge([loginRequest("a"), loginRequest("b")])
        #expect(result[0].verdict == Self.local(.accessTokenNearExpiry))
        #expect(result[0].remoteAttemptAt == nil)
        #expect(result[1].verdict == .ok(.remoteConfirmed))
        let calls = await remote.calls
        #expect(calls.map(\.canary) == [1])
        #expect(result[1].remoteAttemptAt == calls.first?.at)
    }

    @Test func policyRejectsAMarginBelowTheFloor() {
        #expect(LoginJudgePolicy(remoteMinRemainingLife: .seconds(369)) == nil)
        #expect(LoginJudgePolicy(remoteMinRemainingLife: .seconds(370)) != nil)
        #expect(LoginJudgePolicy(remoteMinRemainingLife: .seconds(379), remoteTimeout: .seconds(20)) == nil)
        #expect(LoginJudgePolicy() != nil)
        #expect(LoginJudgePolicy.recommendedRemoteInterval == .seconds(1800))
    }

    @Test func judgePassesItsPolicyToTheCarry() async throws {
        let clock = LoginTestClock()
        let service = F.service("a")
        let prior = LoginCarry(token: .revoked, revokedGeneration: nil, revokedByRemote: false, readSuspension: nil,
                               readFailingSince: clock.now().addingTimeInterval(-3600), remoteHeldUntil: nil,
                               lastRemoteAttemptAt: nil)
        let custom = try #require(LoginJudgePolicy(markedRevokeReleaseAfter: .seconds(3600)))
        for (policy, expected) in [(custom, LoginToken.ok), (LoginJudgePolicy()!, .revoked)] {
            let credentials = LoginScriptedCredentials(exists: [service: [.present]], reads: [service: [.failed(.locked)]])
            let rig = LoginJudgeRig(clock: clock, credentials: credentials, policy: policy)
            let result = await rig.judge.judge([loginRequest("a", previous: prior)])
            #expect(result[0].carry.token == expected)
        }
    }

    // MARK: - profile 원격 확인 허용

    /// 살아 있는 자격 하나와 그 토큰에 늘 확인으로 답하는 원격 대역을 가진 판정기.
    private static func allowanceRig(_ names: [String], clock: LoginTestClock,
                                     allowed: @escaping @Sendable () -> Bool) -> LoginJudgeRig {
        var exists: [String: [LoginSlotPresence]] = [:]
        var reads: [String: [LoginCredentialRead]] = [:]
        for (index, name) in names.enumerated() {
            exists[F.service(name)] = Array(repeating: .present, count: 4)
            reads[F.service(name)] = Array(repeating: F.live(index, expiresAt: expiry(clock)), count: 4)
        }
        let remote = LoginScriptedRemote(clock: clock, answers: names.indices.map { (F.bearer($0), [.confirmed]) })
        return LoginJudgeRig(clock: clock, credentials: LoginScriptedCredentials(exists: exists, reads: reads),
                             remote: remote, policy: LoginJudgePolicy(remoteCheckAllowed: allowed)!)
    }

    @Test(.offPool) func disallowedRemoteDepthAnswersLocallyWithoutProbing() async {
        let clock = LoginTestClock()
        let rig = Self.allowanceRig(["a"], clock: clock, allowed: { false })
        let result = await rig.judge.judge([loginRequest("a", depth: .remote)])
        #expect(result[0].verdict == Self.local(.remoteNotRequested))
        #expect(result[0].remoteAttemptAt == nil)
        #expect(result[0].carry.lastRemoteAttemptAt == nil)
        #expect(await rig.remote.calls.isEmpty)
    }

    @Test(.offPool) func allowedRemoteDepthTakesTheRemotePath() async {
        let clock = LoginTestClock()
        let rig = Self.allowanceRig(["a"], clock: clock, allowed: { true })
        let result = await rig.judge.judge([loginRequest("a", depth: .remote)])
        #expect(result[0].verdict == .ok(.remoteConfirmed))
        #expect(await rig.remote.calls.count == 1)
    }

    @Test(.offPool) func allowanceIsReadOncePerRemoteDepthRequestOnEveryBatch() async {
        let clock = LoginTestClock()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let rig = Self.allowanceRig(["a", "b", "c", "d"], clock: clock, allowed: {
            reads.withLock { $0 += 1 }
            return false
        })
        let batch = [loginRequest("a", depth: .remote), loginRequest("b", depth: .remote),
                     loginRequest("c", depth: .credential), loginRequest("d", depth: .presence)]
        _ = await rig.judge.judge(batch)
        #expect(reads.withLock { $0 } == 2)
        _ = await rig.judge.judge(batch)
        #expect(reads.withLock { $0 } == 4, "판독을 담아 두지 않고 판정마다 다시 부른다")
        #expect(await rig.remote.calls.isEmpty)
    }

    @Test(.offPool) func defaultPolicyDoesNotAllowRemoteChecks() async {
        let policy = LoginJudgePolicy()!
        #expect(policy.remoteCheckAllowed() == false)
        let clock = LoginTestClock()
        let credentials = LoginScriptedCredentials(exists: [F.service("a"): [.present]],
                                                   reads: [F.service("a"): [F.live(1, expiresAt: Self.expiry(clock))]])
        let remote = LoginScriptedRemote(clock: clock, answers: [(F.bearer(1), [.confirmed])])
        let rig = LoginJudgeRig(clock: clock, credentials: credentials, remote: remote, policy: policy)
        let result = await rig.judge.judge([loginRequest("a", depth: .remote)])
        #expect(result[0].verdict == Self.local(.remoteNotRequested))
        #expect(await remote.calls.isEmpty)
    }

    /// 실행 타깃은 시험 타깃이 링크하지 않으므로 소스로 본다.
    private static func cliSource(_ name: String) throws -> String {
        let url = packageRootDirectory().appendingPathComponent("Sources/cc-lane/" + name)
        let data = try #require(try StoreIO.readData(at: url), "\(name) 이 없다")
        return String(decoding: data, as: UTF8.self)
    }

    @Test(.offPool) func cliReadsTheAllowanceFromTheSharedPolicyConfigFile() throws {
        let configName = "cc-swap" + ".config.json"
        let laneDirectory = ".cla" + "ude-cc"
        let root = try Self.cliSource("PublishAgentCommands.swift")
        let assembly = try Self.cliSource("LoginJudgeAssembly.swift")
        for (name, text) in [("PublishAgentCommands.swift", root), ("LoginJudgeAssembly.swift", assembly)] {
            #expect(!text.contains(configName), "\(name)")
            #expect(!text.contains(laneDirectory), "\(name)")
        }
        // 합성 루트가 설정 파일 위치 함수로 얻은 파일을 판정 조립에 넘긴다.
        #expect(root.contains("FeatureSwitch.policyConfigFile("))
        #expect(root.contains("LoginJudgeAssembly.closure("))
        #expect(root.contains("configFile: configFile"))
        // 조립이 그 파일의 profile 원격 확인 효력으로 판정기 정책을 만든다.
        #expect(assembly.contains("FeatureSwitch(feature: .profileCheck, file: configFile)"))
        #expect(assembly.contains("LoginJudgePolicy(remoteCheckAllowed:"))
        #expect(assembly.contains("isEffective()"))
    }

    // MARK: - 401 경로

    /// 주체 a 는 표적, 주체 b 는 대조군 200.
    private func confirmRig(clock: LoginTestClock, aReads: [LoginCredentialRead], aAnswers: [(Int, [LoginRemoteResult])],
                            onSleep: (@Sendable () async -> Void)? = nil,
                            credentials: LoginScriptedCredentials? = nil) -> LoginJudgeRig {
        let credentials = credentials ?? LoginScriptedCredentials(
            exists: [F.service("a"): [.present], F.service("b"): [.present]],
            reads: [F.service("a"): aReads, F.service("b"): [F.live(9, expiresAt: Self.expiry(clock))]])
        let answers = aAnswers.map { (F.bearer($0.0), $0.1) } + [(F.bearer(9), [LoginRemoteResult.confirmed])]
        return LoginJudgeRig(clock: clock, credentials: credentials,
                             remote: LoginScriptedRemote(clock: clock, answers: answers), onSleep: onSleep)
    }

    @Test func sameTokenTwice401WithControlIsRevoked() async {
        let clock = LoginTestClock()
        let expiresAt = Self.expiry(clock)
        let rig = confirmRig(clock: clock, aReads: [F.live(1, expiresAt: expiresAt)],
                             aAnswers: [(1, [.unauthorized, .unauthorized])])
        let result = await rig.judge.judge([loginRequest("a"), loginRequest("b")])
        #expect(result[0].verdict == .revoked(.remote401Confirmed))
        #expect(result[0].carry.token == .revoked && result[0].carry.revokedByRemote)
        #expect(result[0].carry.revokedGeneration == expiresAt)
        #expect(result[1].verdict == .ok(.remoteConfirmed))
        #expect(rig.sleeper.durations == [.seconds(10)])
    }

    @Test func secondProbeOutcomesOtherThan401DoNotRevoke() async {
        for (second, expected) in [(LoginRemoteResult.confirmed, LoginVerdict.ok(.remoteConfirmed)),
                                   (.transport(.timedOut), Self.local(.remote401Unconfirmed)),
                                   (.throttled(retryAfterSeconds: 5), Self.local(.remote401Unconfirmed))] {
            let clock = LoginTestClock()
            let rig = confirmRig(clock: clock, aReads: [F.live(1, expiresAt: Self.expiry(clock))],
                                 aAnswers: [(1, [.unauthorized, second])])
            let result = await rig.judge.judge([loginRequest("a"), loginRequest("b")])
            #expect(result[0].verdict == expected)
        }
    }

    @Test func rotatedTokenRaceAndNearExpiry() async {
        let clock = LoginTestClock()
        let raced = confirmRig(clock: clock, aReads: [F.live(1, expiresAt: Self.expiry(clock)), F.live(3, expiresAt: Self.expiry(clock))],
                               aAnswers: [(1, [.unauthorized]), (3, [.unauthorized])])
        let raceResult = await raced.judge.judge([loginRequest("a"), loginRequest("b")])
        #expect(raceResult[0].verdict == Self.local(.raceWithLiveSession))

        let clock2 = LoginTestClock()
        let near = confirmRig(clock: clock2, aReads: [F.live(1, expiresAt: Self.expiry(clock2)),
                                                      F.live(3, expiresAt: Self.expiry(clock2, in: 60))],
                              aAnswers: [(1, [.unauthorized]), (3, [.confirmed])])
        let nearResult = await near.judge.judge([loginRequest("a"), loginRequest("b")])
        #expect(nearResult[0].verdict == Self.local(.accessTokenNearExpiry))
        // 첫 송신 뒤 재게이트의 만료 근접은 송신 시각을 남긴다.
        #expect(nearResult[0].remoteAttemptAt != nil)
        // 각본의 1 번(바뀐 토큰)은 게이트에 막혀 송신하지 않았다.
        #expect(await near.remote.calls.contains { $0.canary == 1 } == false)
    }

    @Test func rereadOfDeadTripleIsCliMarkedDead() async {
        let clock = LoginTestClock()
        let rig = confirmRig(clock: clock, aReads: [F.live(1, expiresAt: Self.expiry(clock)), .blob(F.deadBlob)],
                             aAnswers: [(1, [.unauthorized])])
        let result = await rig.judge.judge([loginRequest("a"), loginRequest("b")])
        #expect(result[0].verdict == .revoked(.cliMarkedDead))
    }

    @Test func failedSleepLeaves401Unconfirmed() async {
        let clock = LoginTestClock()
        let credentials = LoginScriptedCredentials(
            exists: [F.service("a"): [.present]], reads: [F.service("a"): [F.live(1, expiresAt: Self.expiry(clock))]])
        let rig = LoginJudgeRig(clock: clock, credentials: credentials,
                                remote: LoginScriptedRemote(clock: clock, answers: [(F.bearer(1), [.unauthorized])]),
                                failingSleep: true)
        let result = await rig.judge.judge([loginRequest("a")])
        #expect(result[0].verdict == Self.local(.remote401Unconfirmed))
    }

    @Test func occupiedRelayRefusingTheRereadIsNotACandidate() async {
        let clock = LoginTestClock()
        let credentials = LoginScriptedCredentials(
            exists: [F.service("a"): [.present], F.service("b"): [.present], F.service("x"): [.present]],
            reads: [F.service("a"): [F.live(1, expiresAt: Self.expiry(clock))],
                    F.service("b"): [F.live(9, expiresAt: Self.expiry(clock))]])
        let blocker = LoginBlockingJudge()
        let rig = confirmRig(clock: clock, aReads: [], aAnswers: [(1, [.unauthorized, .unauthorized])],
                             onSleep: { await blocker.start() }, credentials: credentials)
        await blocker.configure(judge: rig.judge, credentials: credentials)
        let result = await rig.judge.judge([loginRequest("a"), loginRequest("b")])
        #expect(result[0].verdict == Self.local(.remote401Unconfirmed))
        await blocker.finish()
    }

    // MARK: - 차단기

    private func breakerRig(clock: LoginTestClock, subjects: [(name: String, token: Int, answers: [LoginRemoteResult])])
        -> LoginJudgeRig {
        var exists: [String: [LoginSlotPresence]] = [:]
        var reads: [String: [LoginCredentialRead]] = [:]
        var answers: [(LoginBearerToken, [LoginRemoteResult])] = []
        for subject in subjects {
            exists[F.service(subject.name)] = [.present]
            reads[F.service(subject.name), default: []].append(F.live(subject.token, expiresAt: Self.expiry(clock)))
            if !answers.contains(where: { $0.0.isSameCredential(as: F.bearer(subject.token)) }) {
                answers.append((F.bearer(subject.token), subject.answers))
            }
        }
        return LoginJudgeRig(clock: clock, credentials: LoginScriptedCredentials(exists: exists, reads: reads),
                             remote: LoginScriptedRemote(clock: clock, answers: answers))
    }

    private func revokedCount(_ result: [LoginJudgment]) -> Int {
        result.filter { $0.verdict == .revoked(.remote401Confirmed) }.count
    }

    @Test func eightDistinctConfirmed401WithoutControlRevokeNothing() async {
        let clock = LoginTestClock()
        let subjects = (0..<8).map { (name: "s\($0)", token: $0, answers: [LoginRemoteResult.unauthorized]) }
        let rig = breakerRig(clock: clock, subjects: subjects)
        let result = await rig.judge.judge(subjects.map { loginRequest($0.name) })
        #expect(revokedCount(result) == 0)
        #expect(result.allSatisfy { $0.verdict == Self.local(.remoteSystemic401) })
    }

    @Test func singleCandidateNeedsAControlFromAnotherSlotInThisCall() async {
        let clock = LoginTestClock()
        let alone = breakerRig(clock: clock, subjects: [("a", 1, [.unauthorized])])
        #expect(revokedCount(await alone.judge.judge([loginRequest("a")])) == 0)

        let withControl = breakerRig(clock: clock, subjects: [("a", 1, [.unauthorized]), ("b", 2, [.confirmed])])
        #expect(revokedCount(await withControl.judge.judge([loginRequest("a"), loginRequest("b")])) == 1)

        // 대조군이 이 호출에서 송신하지 않으면(간격 하한) 차단기가 막는다.
        let spaced = LoginCarry(token: .ok, revokedGeneration: nil, revokedByRemote: false, readSuspension: nil,
                                readFailingSince: nil, remoteHeldUntil: nil, lastRemoteAttemptAt: clock.now())
        let noControl = breakerRig(clock: clock, subjects: [("a", 1, [.unauthorized]), ("b", 2, [.confirmed])])
        let result = await noControl.judge.judge([loginRequest("a"), loginRequest("b", previous: spaced)])
        #expect(revokedCount(result) == 0)
        #expect(result[0].verdict == Self.local(.remoteSystemic401))
    }

    @Test func twoDistinctCandidatesWithControlRevokeNothing() async {
        let clock = LoginTestClock()
        let rig = breakerRig(clock: clock, subjects: [("a", 1, [.unauthorized]), ("c", 3, [.unauthorized]),
                                                      ("b", 2, [.confirmed])])
        #expect(revokedCount(await rig.judge.judge([loginRequest("a"), loginRequest("c"), loginRequest("b")])) == 0)
    }

    @Test func sameSlotDuplicateIsNotAControl() async {
        let clock = LoginTestClock()
        // 같은 디렉터리의 두 id: 첫 읽기는 토큰 1(401), 둘째는 토큰 2(200), 재읽기는 토큰 1.
        let service = F.service("a")
        let credentials = LoginScriptedCredentials(
            exists: [service: [.present]],
            reads: [service: [F.live(1, expiresAt: Self.expiry(clock)), F.live(2, expiresAt: Self.expiry(clock)),
                              F.live(1, expiresAt: Self.expiry(clock))]])
        let rig = LoginJudgeRig(clock: clock, credentials: credentials,
                                remote: LoginScriptedRemote(clock: clock, answers: [(F.bearer(1), [.unauthorized]),
                                                                                    (F.bearer(2), [.confirmed])]))
        let result = await rig.judge.judge([loginRequest("a", id: "a1"), loginRequest("a", id: "a2")])
        #expect(revokedCount(result) == 0)
        #expect(result[0].verdict == Self.local(.remoteSystemic401))
    }

    @Test func sameSlotDuplicateCandidatesAreBothRevoked() async {
        let clock = LoginTestClock()
        let rig = breakerRig(clock: clock, subjects: [("a", 1, [.unauthorized]), ("b", 2, [.confirmed])])
        let result = await rig.judge.judge([loginRequest("a", id: "a1"), loginRequest("a", id: "a2"), loginRequest("b")])
        #expect(result[0].verdict == .revoked(.remote401Confirmed))
        #expect(result[1].verdict == .revoked(.remote401Confirmed))
        #expect(revokedCount(result) == 2)
    }

    // MARK: - 전체성·격리

    @Test func everyInputGetsOneJudgmentInOrder() async {
        let clock = LoginTestClock()
        let credentials = LoginScriptedCredentials(
            exists: [F.service("ok"): [.present], F.service("lock"): [.present], F.service("gone"): [.absent],
                     F.service("err"): [.failed], F.service("dead"): [.present]],
            reads: [F.service("ok"): [F.live(1, expiresAt: Self.expiry(clock))], F.service("lock"): [.failed(.locked)],
                    F.service("dead"): [.blob(F.deadBlob)]])
        let rig = LoginJudgeRig(clock: clock, credentials: credentials,
                                remote: LoginScriptedRemote(clock: clock, answers: [(F.bearer(1), [.confirmed])]))
        let names = ["ok", "lock", "gone", "ok", "err", "dead", "ok"]
        let requests = names.enumerated().map { loginRequest($0.element, id: "\($0.offset)") }
        let result = await rig.judge.judge(requests)
        #expect(result.count == requests.count)
        #expect(result.map(\.subject.id) == requests.map(\.subject.id))
        #expect(result[0].verdict == .ok(.remoteConfirmed))
        #expect(result[3].verdict == .ok(.remoteConfirmed))
        #expect(result[6].verdict == .ok(.remoteConfirmed))
        #expect(result[1].verdict == .ok(.presenceOnly(.readFailed(.locked))))
        #expect(result[2].verdict == .loggedOut)
        #expect(result[4].verdict == .unobserved(.keychainUnavailable))
        #expect(result[5].verdict == .revoked(.cliMarkedDead))
        #expect(await rig.judge.judge([]).isEmpty)
    }

    @Test func parallelWindowKeepsEachSubjectsAnswer() async {
        for order in [["a", "b", "c", "d", "e"], ["e", "d", "c", "b", "a"]] {
            let clock = LoginTestClock()
            let rig = breakerRig(clock: clock, subjects: [("a", 1, [.unauthorized]), ("b", 2, [.confirmed]),
                                                          ("c", 3, [.forbidden]), ("d", 4, [.redirected]),
                                                          ("e", 5, [.throttled(retryAfterSeconds: 9)])])
            let result = await rig.judge.judge(order.map { loginRequest($0) })
            let byID = Dictionary(uniqueKeysWithValues: result.map { ($0.subject.id, $0.verdict) })
            #expect(byID["a"] == .revoked(.remote401Confirmed))
            #expect(byID["b"] == .ok(.remoteConfirmed))
            #expect(byID["c"] == Self.local(.remoteForbidden))
            #expect(byID["d"] == Self.local(.redirectRefused))
            #expect(byID["e"] == Self.local(.remoteThrottled(retryAfterSeconds: 9)))
            #expect(await rig.remote.maxInFlight <= 4)
        }
    }
}

/// 공유 릴레이를 점유하는 두 번째 판정 호출. 첫 호출의 401 지연 중에 시작해, 첫 호출의 재읽기가 점유를
/// 만나게 한다.
actor LoginBlockingJudge {
    private var judge: LoginJudge?
    private var credentials: LoginScriptedCredentials?
    private var running: Task<[LoginJudgment], Never>?

    func configure(judge: LoginJudge, credentials: LoginScriptedCredentials) {
        self.judge = judge
        self.credentials = credentials
    }

    func start() async {
        guard let judge, let credentials, running == nil else { return }
        await credentials.holdNextRead(of: LoginFixtures.service("x"))
        running = Task { await judge.judge([loginRequest("x", depth: .credential)]) }
        await credentials.waitUntilHeld()
    }

    func finish() async {
        await credentials?.release(with: .failed(.locked))
        _ = await running?.value
    }
}
