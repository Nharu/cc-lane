import Foundation
import Testing
@testable import CCLaneKit

// 카나리 누출. 주체마다 액세스·리프레시·메일·조직 식별자 카나리를 블롭에 두고 모든 결과를 몰아 본 뒤,
// 판정·carry·토큰·투영의 문자열 변환·반사·dump·깊은 반사 어디에도 카나리나 그 12자 부분 문자열이
// 없는지 본다. 판정이 드는 문자열은 주체의 id·configDir, 슬롯 서비스명, 읽기 억제의 슬롯뿐이다.

@Suite struct LoginLeakCanaryTests {
    private typealias F = LoginFixtures

    private static func mailCanary(_ index: Int) -> String {
        "lhcanarymail\(index)@lhcanary.example"
    }

    private static func orgCanary(_ index: Int) -> String {
        "LHCANARYORGUUID\(index)ZZ"
    }

    private static func canaries(_ index: Int) -> [String] {
        [F.accessCanary(index), F.refreshCanary(index), mailCanary(index), orgCanary(index)]
    }

    /// 네 카나리를 모두 담은 블롭. `accessIndex` 로 액세스 토큰만 다른 카나리로 바꿀 수 있다.
    private static func blob(_ index: Int, accessIndex: Int? = nil, expiresAt: Int64,
                             scopes: [String] = LoginFixtures.profileScopes, extra: String = "") -> Data {
        let scopeList = scopes.map { "\"\($0)\"" }.joined(separator: ",")
        let access = F.accessCanary(accessIndex ?? index)
        let oauth = "\"accessToken\":\"\(access)\",\"refreshToken\":\"\(F.refreshCanary(index))\","
            + "\"expiresAt\":\(expiresAt),\"scopes\":[\(scopeList)]\(extra)"
        return Data(("{\"claudeAiOauth\":{\(oauth)},\"organizationUuid\":\"\(orgCanary(index))\","
            + "\"emailAddress\":\"\(mailCanary(index))\"}").utf8)
    }

    /// 한 판정 호출에서 결과마다 주체 하나를 둔다. 색인은 카나리 번호다.
    private enum Outcome: Int, CaseIterable {
        case confirmed, revoked, forbidden, throttled, redirected, unavailable, transport, race, unconfirmed
        case nearExpiry, scopeLacking, dead, unrecognized, readFailed, plaintextStore, loggedOut
        case plaintextUnknown, credentialDepth

        var name: String { "leak\(rawValue)" }
    }

    /// 경쟁 주체가 재읽기에서 받는 새 액세스 토큰의 카나리 번호.
    private static let rotatedIndex = 90

    private struct Scenario {
        let rig: LoginJudgeRig
        let requests: [LoginRequest]
        let blobs: [Data]
    }

    private static func scenario() -> Scenario {
        let clock = LoginTestClock()
        let later = clock.milliseconds + 2 * 3600 * 1000
        var exists: [String: [LoginSlotPresence]] = [:]
        var reads: [String: [LoginCredentialRead]] = [:]
        var plaintext: [String: Bool?] = [:]
        var answers: [(LoginBearerToken, [LoginRemoteResult])] = []
        var blobs: [Data] = []

        for outcome in Outcome.allCases {
            let index = outcome.rawValue
            let service = F.service(outcome.name)
            var data = blob(index, expiresAt: later)
            exists[service] = [.present]
            switch outcome {
            case .confirmed:
                answers.append((F.bearer(index), [.confirmed]))
            case .revoked:
                answers.append((F.bearer(index), [.unauthorized]))
            case .forbidden:
                answers.append((F.bearer(index), [.forbidden]))
            case .throttled:
                answers.append((F.bearer(index), [.throttled(retryAfterSeconds: 120)]))
            case .redirected:
                answers.append((F.bearer(index), [.redirected]))
            case .unavailable:
                answers.append((F.bearer(index), [.unavailable(status: 503)]))
            case .transport:
                answers.append((F.bearer(index), [.transport(.timedOut)]))
            case .race:
                let rotated = blob(index, accessIndex: rotatedIndex, expiresAt: later)
                blobs.append(rotated)
                reads[service] = [.blob(data), .blob(rotated)]
                answers.append((F.bearer(index), [.unauthorized]))
                answers.append((F.bearer(rotatedIndex), [.unauthorized]))
            case .unconfirmed:
                answers.append((F.bearer(index), [.unauthorized, .forbidden]))
            case .nearExpiry:
                data = blob(index, expiresAt: clock.milliseconds + 60 * 1000)
            case .scopeLacking:
                data = blob(index, expiresAt: later, scopes: ["user:inference"])
            case .dead:
                data = F.deadBlob
            case .unrecognized:
                data = blob(index, expiresAt: later,
                            extra: ",\"idpRefreshToken\":{\"token\":\"\(F.refreshCanary(index))\"}")
            case .readFailed:
                reads[service] = [.failed(.timedOut)]
            case .plaintextStore:
                exists[service] = [.absent]
                plaintext[F.directory(outcome.name)] = true
            case .loggedOut:
                exists[service] = [.absent]
            case .plaintextUnknown:
                exists[service] = [.absent]
                plaintext[F.directory(outcome.name)] = .some(nil)
            case .credentialDepth:
                break
            }
            if reads[service] == nil { reads[service] = [.blob(data)] }
            blobs.append(data)
        }

        let rig = LoginJudgeRig(clock: clock,
                                credentials: LoginScriptedCredentials(exists: exists, reads: reads),
                                plaintext: LoginScriptedPlaintext(plaintext),
                                remote: LoginScriptedRemote(clock: clock, answers: answers))
        var requests = Outcome.allCases.map { outcome in
            loginRequest(outcome.name, depth: outcome == .credentialDepth ? .credential : .remote)
        }
        requests.append(LoginRequest(subject: LoginSubject(id: "leak-bad", configDir: ""), depth: .remote,
                                     previous: nil))
        return Scenario(rig: rig, requests: requests, blobs: blobs)
    }

    private static var allCanaries: [String] {
        Outcome.allCases.flatMap { canaries($0.rawValue) } + [F.accessCanary(rotatedIndex)]
    }

    /// 문자열 변환·반사·dump 로 얻은 표현들.
    private static func renderings(_ value: Any) -> [String] {
        var dumped = ""
        dump(value, to: &dumped)
        return [String(describing: value), String(reflecting: value), dumped]
    }

    private static func expectClean(_ value: Any, _ label: String) async {
        let scanned = await OffPool.runNonThrowing("cc-lane.test.leak-scan") {
            var texts = renderings(value)
            loginCollectStrings(value, into: &texts)
            return texts.map { text in (text, loginContainsCanary(text, allCanaries)) }
        }
        for (text, leaked) in scanned {
            #expect(!leaked, "\(label) 에 카나리가 남았다: \(text.prefix(80))")
        }
    }

    // MARK: - 시험

    /// 대조: 검사기가 블롭 원문과 카나리 조각을 실제로 잡는다.
    @Test func scannerCatchesPlantedCanaries() {
        let raw = String(decoding: Self.blob(3, expiresAt: 1), as: UTF8.self)
        for canary in Self.canaries(3) {
            #expect(loginContainsCanary(raw, [canary]))
            let piece = String(Array(canary)[2..<14])
            #expect(loginContainsCanary("x" + piece + "x", [canary]))
        }
        #expect(!loginContainsCanary("/nonexistent/lh-fixture/leak3", Self.allCanaries))
        var reached: [String] = []
        loginCollectStrings(LoginSubject(id: F.accessCanary(3), configDir: "/x"), into: &reached)
        #expect(reached.contains(F.accessCanary(3)))
    }

    @Test func everyOutcomeIsDrivenOnce() async {
        let scenario = Self.scenario()
        let result = await scenario.rig.judge.judge(scenario.requests)
        let verdicts = result.map(\.verdict)

        func verdict(_ outcome: Outcome) -> LoginVerdict { verdicts[outcome.rawValue] }
        #expect(verdict(.confirmed) == .ok(.remoteConfirmed))
        #expect(verdict(.revoked) == .revoked(.remote401Confirmed))
        #expect(verdict(.forbidden) == .ok(.localCredential(.remoteForbidden, horizonPassed: false)))
        #expect(verdict(.throttled)
            == .ok(.localCredential(.remoteThrottled(retryAfterSeconds: 120), horizonPassed: false)))
        #expect(verdict(.redirected) == .ok(.localCredential(.redirectRefused, horizonPassed: false)))
        #expect(verdict(.unavailable)
            == .ok(.localCredential(.remoteUnavailable(status: 503), horizonPassed: false)))
        #expect(verdict(.transport) == .ok(.localCredential(.remoteTransport(.timedOut), horizonPassed: false)))
        #expect(verdict(.race) == .ok(.localCredential(.raceWithLiveSession, horizonPassed: false)))
        #expect(verdict(.unconfirmed) == .ok(.localCredential(.remote401Unconfirmed, horizonPassed: false)))
        #expect(verdict(.nearExpiry) == .ok(.localCredential(.accessTokenNearExpiry, horizonPassed: false)))
        #expect(verdict(.scopeLacking) == .ok(.localCredential(.scopeLacksProfile, horizonPassed: false)))
        #expect(verdict(.dead) == .revoked(.cliMarkedDead))
        #expect(verdict(.unrecognized) == .ok(.presenceOnly(.credentialUnrecognized)))
        #expect(verdict(.readFailed) == .ok(.presenceOnly(.readFailed(.timedOut))))
        #expect(verdict(.plaintextStore) == .ok(.plaintextStore))
        #expect(verdict(.loggedOut) == .loggedOut)
        #expect(verdict(.plaintextUnknown) == .unobserved(.plaintextUnknown))
        #expect(verdict(.credentialDepth) == .ok(.localCredential(.remoteNotRequested, horizonPassed: false)))
        #expect(verdicts.last == .misconfigured(.empty))
    }

    @Test func judgmentsAndCarriesHoldNoCanary() async {
        let scenario = Self.scenario()
        let result = await scenario.rig.judge.judge(scenario.requests)
        // 다음 호출은 carry 를 되돌려 받아 억제·보류가 걸린 경로도 지난다.
        let next = await scenario.rig.judge.judge(zip(scenario.requests, result).map { request, judgment in
            LoginRequest(subject: request.subject, depth: request.depth, previous: judgment.carry)
        })

        for judgment in result + next {
            await Self.expectClean(judgment, "판정 \(judgment.subject.id)")
            await Self.expectClean(judgment.carry, "carry \(judgment.subject.id)")
            await Self.expectClean(judgment.carry.token, "토큰 \(judgment.subject.id)")
            await Self.expectClean(judgment.verdict, "근거 \(judgment.subject.id)")
        }
        await Self.expectClean(result, "판정 배열")
    }

    @Test func reflectionReachesOnlyTheFourStrings() async {
        let scenario = Self.scenario()
        let result = await scenario.rig.judge.judge(scenario.requests)
        let next = await scenario.rig.judge.judge(zip(scenario.requests, result).map { request, judgment in
            LoginRequest(subject: request.subject, depth: request.depth, previous: judgment.carry)
        })
        #expect(next[Outcome.readFailed.rawValue].carry.readSuspension != nil)

        for judgment in result + next {
            var reached: [String] = []
            loginCollectStrings(judgment, into: &reached)
            let allowed = Set([judgment.subject.id, judgment.subject.configDir] + [judgment.slotService].compactMap { $0 })
            for text in reached {
                #expect(allowed.contains(text), "허용되지 않은 문자열: \(text.prefix(80))")
            }
            if let suspension = judgment.carry.readSuspension {
                #expect(suspension.slot == judgment.slotService)
            }
        }
    }

    @Test func tokensAndProjectionsRenderNoCanary() async {
        let scenario = Self.scenario()
        for index in Outcome.allCases.map(\.rawValue) + [Self.rotatedIndex] {
            await Self.expectClean(F.bearer(index), "토큰 \(index)")
        }
        for data in scenario.blobs {
            let projection = LoginCredentialProjection.project(data)
            await Self.expectClean(projection, "투영")
            if case .live(let credential) = projection {
                await Self.expectClean(credential, "살아 있는 자격")
                await Self.expectClean(credential.bearer, "자격의 토큰")
            }
        }
    }

    @Test func deadlineAndWedgePathsHoldNoCanary() async {
        let clock = LoginTestClock()
        let later = clock.milliseconds + 2 * 3600 * 1000
        let credentials = LoginScriptedCredentials(
            exists: [F.service("leak0"): [.present], F.service("leak1"): [.present]],
            reads: [F.service("leak0"): [.blob(Self.blob(0, expiresAt: later))],
                    F.service("leak1"): [.blob(Self.blob(1, expiresAt: later))]])
        let rig = LoginJudgeRig(clock: clock, credentials: credentials)

        await credentials.holdNextRead(of: F.service("leak0"))
        let running = Task { await rig.judge.judge([loginRequest("leak0"), loginRequest("leak1")]) }
        await credentials.waitUntilHeld()
        rig.arming.pullLatest()
        let abandoned = await running.value
        let wedged = await rig.judge.judge([loginRequest("leak1")])

        // 버린 호출에 카나리 블롭으로 늦게 재개한다.
        await credentials.release(with: .blob(Self.blob(0, expiresAt: later)))
        var spins = 0
        while rig.relay.occupiedSince != nil, spins < 1_000_000 {
            spins += 1
            await Task.yield()
        }
        #expect(rig.relay.occupiedSince == nil)
        let after = await rig.judge.judge([loginRequest("leak0", depth: .credential)])

        #expect(abandoned.allSatisfy { $0.verdict == .unobserved(.deadlineExceeded) })
        #expect(wedged.allSatisfy {
            if case .unobserved(.keychainWedged) = $0.verdict { return true }
            return false
        })
        for judgment in abandoned + wedged + after {
            await Self.expectClean(judgment, "판정 \(judgment.subject.id)")
        }
        await Self.expectClean(rig.relay, "릴레이")
    }
}
