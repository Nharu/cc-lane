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
                reads[service] = [.failed(.untrustedAccess)]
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

    private static func expectClean(_ value: Any, _ label: String) {
        var texts = renderings(value)
        loginCollectStrings(value, into: &texts)
        for text in texts {
            #expect(!loginContainsCanary(text, allCanaries), "\(label) 에 카나리가 남았다: \(text.prefix(80))")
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
        #expect(verdict(.readFailed) == .ok(.presenceOnly(.readFailed(.untrustedAccess))))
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
            Self.expectClean(judgment, "판정 \(judgment.subject.id)")
            Self.expectClean(judgment.carry, "carry \(judgment.subject.id)")
            Self.expectClean(judgment.carry.token, "토큰 \(judgment.subject.id)")
            Self.expectClean(judgment.verdict, "근거 \(judgment.subject.id)")
            Self.expectClean(judgment.record, "기록 \(judgment.subject.id)")
        }
        #expect(result[Outcome.readFailed.rawValue].record.readFailureKind
                == CredentialReadFailureKind.untrustedAccess.rawValue)
        Self.expectClean(result, "판정 배열")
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

    @Test func tokensAndProjectionsRenderNoCanary() {
        let scenario = Self.scenario()
        for index in Outcome.allCases.map(\.rawValue) + [Self.rotatedIndex] {
            Self.expectClean(F.bearer(index), "토큰 \(index)")
        }
        for data in scenario.blobs {
            let projection = LoginCredentialProjection.project(data)
            Self.expectClean(projection, "투영")
            if case .live(let credential) = projection {
                Self.expectClean(credential, "살아 있는 자격")
                Self.expectClean(credential.bearer, "자격의 토큰")
            }
        }
    }

    /// 같은 grant 비교용 사본과 리프레시 핸들도 두 토큰 카나리를 어떤 렌더로도 내보내지 않는다.
    @Test func grantCopiesAndRefreshHandlesRenderNoCanary() throws {
        let scenario = Self.scenario()
        var projected = 0
        for data in scenario.blobs {
            guard let copy = LoginCredentialProjection.projectGrant(data) else { continue }
            projected += 1
            Self.expectClean(copy, "grant 사본")
            Self.expectClean(copy.refresh, "리프레시 핸들")
            Self.expectClean(copy.bearer, "grant 사본의 토큰")
            Self.expectClean("\(copy) \(copy.refresh) \(copy.bearer)", "문자열 보간")
            Self.expectClean([copy], "grant 사본 배열")
            Self.expectClean(Optional(copy) as Any, "선택형 grant 사본")
        }
        // 대조: 카나리를 담은 살아 있는 블롭이 실제로 투영됐다.
        #expect(projected >= Outcome.allCases.count - 2)
        let handle = LoginRefreshHandle(F.refreshCanary(7))
        Self.expectClean(handle, "직접 만든 핸들")
        #expect(handle.isSameHandle(as: LoginRefreshHandle(F.refreshCanary(7))))
        #expect(!handle.isSameHandle(as: LoginRefreshHandle(F.refreshCanary(8))))
    }

    /// 토큰 갱신이 드는 자격·리프레시 토큰·블롭·치환 결과, 갱신 응답과 갱신 결과도 어떤 렌더로도 토큰
    /// 카나리를 내보내지 않는다.
    @Test func refreshCredentialsRenderNoCanary() throws {
        let tokens = [60, 61].flatMap { [F.accessCanary($0), F.refreshCanary($0)] }
        let data = F.liveBlob(access: F.accessCanary(60), refresh: F.refreshCanary(60), expiresAt: 1_800_000_000_000)
        guard case .credential(let credential) = LoginRefreshCredential.read(data) else {
            Issue.record("카나리 블롭을 갱신용 자격으로 읽지 못했다")
            return
        }
        let replaced = try #require(LoginRefreshCredential.replacingTokens(
            in: credential.blob, accessToken: F.accessCanary(61), expiresAt: 1_800_003_600_000,
            refreshToken: F.refreshCanary(61)))
        let reply = OAuthHTTPReply.response(status: 200, retryAfter: nil, body: Data(
            "{\"access_token\":\"\(F.accessCanary(61))\",\"refresh_token\":\"\(F.refreshCanary(61))\",\"expires_in\":3600}".utf8))
        let grant = try #require(OAuthTokenRefresher.parseGrant(reply))

        // 대조: 가린 값 안에 카나리가 실제로 들었다.
        #expect(credential.refresh.revealedRefreshToken == F.refreshCanary(60))
        #expect(loginContainsCanary(String(decoding: replaced.revealedBytes, as: UTF8.self), [F.refreshCanary(61)]))

        let held = OAuthPendingRefresh(position: UsageSlotPosition(owner: .own), blob: replaced, used: credential.refresh)
        let moved = LoginRefreshCredential.Transplant.moved(replaced)
        let seen: [Any] = [
            held, moved, "\(held) \(moved)", UsageAttemptReport.PendingChange.set(held),
            credential, credential.refresh, credential.blob, replaced, LoginRefreshRead.credential(credential),
            grant, [credential], Optional(replaced) as Any,
            "\(credential) \(credential.refresh) \(credential.blob) \(replaced) \(grant)",
            OAuthRefreshOutcome.refreshed(F.bearer(61)), OAuthRefreshOutcome.alreadyFresh(F.bearer(60)),
            OAuthRefreshOutcome.failed(.refreshWriteFailed, cause: .other, pending: held),
            OAuthRefreshOutcome.failed(.tokenExpired, cause: .ownershipUnconfirmed, pending: held),
        ]
        for value in seen {
            var texts = Self.renderings(value)
            loginCollectStrings(value, into: &texts)
            for text in texts {
                #expect(!loginContainsCanary(text, tokens), "갱신 경로에 카나리가 남았다: \(text.prefix(80))")
            }
        }
    }

    /// 심은 토큰으로 차용 경로를 돈다 — 정방향 차용, 반환, 회전된 grant 의 분쟁, 쓰기 실패와 자동 롤백.
    /// 전이·결과·오류·기록과 픽스처 루트 아래 모든 파일(볼트·홈 채택 파일·레인 문서) 어디에도 토큰
    /// 카나리나 그 조각이 없다.
    @Test func borrowPathHoldsNoCanary() async throws {
        let trash = FixtureTrash()
        let later = (BorrowFixture.epoch + 3_600) * 1000
        func grant(_ index: Int) -> Data {
            Data(BorrowFixture.credential(access: F.accessCanary(index), refresh: F.refreshCanary(index),
                                          expiresAt: later).utf8)
        }
        let tokens = [40, 41, 42].flatMap { [F.accessCanary($0), F.refreshCanary($0)] }
        func planted() async throws -> BorrowFixture {
            let fx = try BorrowFixture(trash: trash, homeBlob: String(decoding: grant(40), as: UTF8.self))
            await fx.keychain.plant(grant(41), in: fx.donorSlot)
            return fx
        }

        var seen: [Any] = []
        let cycle = try await planted()
        seen.append(try await cycle.borrow())
        #expect(await cycle.keychain.peek(cycle.liveSlot) == grant(41))
        seen.append(try await cycle.run(.unborrow(lane: .cc)))
        await cycle.keychain.plant(grant(42), in: cycle.liveSlot)
        cycle.clock.advance(BorrowRecovery.settleSeconds)
        do {
            _ = try await cycle.run(.reconcileBorrow(lane: .cc))
            Issue.record("회전된 grant 는 분쟁이어야 한다")
        } catch {
            seen.append(error)
        }

        let broken = try await planted()
        await broken.keychain.failWrite(attempt: 3)
        let mechanism = broken.mechanism()
        do {
            _ = try await mechanism.apply(.borrow(lane: .cc, donor: broken.donor), spawn: broken.spawn)
            Issue.record("쓰기 실패가 전파되어야 한다")
        } catch {
            seen.append(error)
        }
        seen.append(try await mechanism.rollback(.cc, spawn: broken.spawn))
        seen.append(cycle.records.writes)
        seen.append(broken.records.writes)

        for value in seen {
            var texts = Self.renderings(value)
            loginCollectStrings(value, into: &texts)
            for text in texts {
                #expect(!loginContainsCanary(text, tokens), "차용 경로에 카나리가 남았다: \(text.prefix(80))")
            }
        }
        let files = cycle.fileTexts() + broken.fileTexts()
        for text in files {
            #expect(!loginContainsCanary(text, tokens), "파일에 카나리가 남았다: \(text.prefix(80))")
        }
        // 대조: 볼트와 레인 문서가 실제로 읽혔다.
        #expect(files.count >= 6)
    }

    /// 회전된 홈 grant 가 정착해 볼트 홈 슬롯을 갱신하는 경로. 계보 판독과 판정, 전이·기록·파일 어디에도
    /// 토큰 카나리나 그 조각이 없다.
    @Test func rotatedHomeSettleHoldsNoCanary() async throws {
        let trash = FixtureTrash()
        func grant(_ index: Int, in seconds: Int64) -> Data {
            Data(BorrowFixture.credential(access: F.accessCanary(index), refresh: F.refreshCanary(index),
                                          expiresAt: (BorrowFixture.epoch + seconds) * 1000).utf8)
        }
        let tokens = [50, 51, 52].flatMap { [F.accessCanary($0), F.refreshCanary($0)] }
        let fx = try BorrowFixture(trash: trash, homeBlob: String(decoding: grant(50, in: 3_600), as: UTF8.self))
        await fx.keychain.plant(grant(51, in: 3_600), in: fx.donorSlot)

        var seen: [Any] = []
        seen.append(try await fx.borrow())
        seen.append(try await fx.run(.unborrow(lane: .cc)))
        await fx.keychain.plant(grant(52, in: 28_800), in: fx.liveSlot)
        fx.clock.advance(BorrowRecovery.settleSeconds)
        let reading = BorrowRecovery.LaneReading(
            c: grant(52, in: 28_800), p: grant(50, in: 3_600), s: grant(51, in: 3_600),
            laneUuidBefore: "uuid-home", laneUuidAfter: "uuid-home", homeUuid: "uuid-home", donorUuid: "uuid-donor",
            anchorEpoch: BorrowFixture.epoch)
        seen.append(reading)
        seen.append(BorrowRecovery.lineage(reading))
        seen.append(BorrowRecovery.returningSettle(reading, attempt: 0))
        seen.append(try await fx.run(.reconcileBorrow(lane: .cc)))
        #expect(await fx.keychain.peek(fx.parkingSlot).map { loginContainsCanary(String(decoding: $0, as: UTF8.self),
                                                                                    [F.accessCanary(52)]) } == true)
        seen.append(try await fx.run(.reconcileBorrow(lane: .cc)))
        seen.append(fx.records.writes)

        for value in seen {
            var texts = Self.renderings(value)
            loginCollectStrings(value, into: &texts)
            for text in texts {
                #expect(!loginContainsCanary(text, tokens), "정착 경로에 카나리가 남았다: \(text.prefix(80))")
            }
        }
        for text in fx.fileTexts() {
            #expect(!loginContainsCanary(text, tokens), "파일에 카나리가 남았다: \(text.prefix(80))")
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
            Self.expectClean(judgment, "판정 \(judgment.subject.id)")
        }
        Self.expectClean(rig.relay, "릴레이")
    }
}
