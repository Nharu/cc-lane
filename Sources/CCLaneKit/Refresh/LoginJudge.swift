import Foundation

// 계정 목록을 받아 계정마다 로그인 판정 하나를 입력 순서대로 돌려준다.
//
// 설계 원칙: CC 자신이 맞닥뜨릴 실패의 양성 증거만 non-ok 를 낳고, 불확정한 것은 아래 층이 증명한
// 것으로 내려간다. 신선한 non-ok 는 경보 없이 계정을 풀에서 빼기 때문이다.
//
// 단계: 로컬(순차, 슬롯 유도·존재·자격 읽기와 첫 게이트) → 원격 창(폭 제한, 송신 직전 재게이트) →
// 401 재읽기(주입된 sleep 한 번 뒤 순차) → 확인 프로브 창 → 계통적 401 차단기 → 조립.
// 모든 keychain 호출은 공유 릴레이를 거치고, 호출 하나에 마감 하나를 무장했다가 돌아오기 전에 푼다.

package struct LoginJudgePolicy: Sendable {
    let remoteMinRemainingLife: Duration
    let remoteTimeout: Duration
    let confirmDelay: Duration
    let maxConcurrentRemote: Int
    let batchDeadline: Duration
    let minRemoteSpacing: Duration
    let maxRetryAfterHold: Duration
    let readSuspensionPeriod: Duration
    /// 원격이 확정하지 않은 revoke 는 읽기 실패가 이만큼 이어지면 풀린다. 읽기 억제의 길이와 별개다.
    let markedRevokeReleaseAfter: Duration
    let wedgeReleaseAfter: Duration
    /// profile 원격 확인 허용 판독. 원격 깊이 요청마다 한 번 부르고, 거짓이면 원격 호출 없이 로컬 판정
    /// 경로(`remoteNotRequested`)로 답한다. 판독이 무엇을 읽는지는 정책을 만드는 쪽이 정한다.
    let remoteCheckAllowed: @Sendable () -> Bool

    /// 원격 확인 주기의 권장값. 주기는 호출자가 정한다.
    package static let recommendedRemoteInterval: Duration = .seconds(30 * 60)

    /// CC 의 선제 리프레시 창.
    static let cliRefreshWindow: Duration = .seconds(300)
    /// 시계 여유.
    static let clockAllowance: Duration = .seconds(60)
    /// macOS 가 거부한 읽기를 다시 시도하기까지의 시간. 판정기와 사용량 수집이 함께 쓴다.
    static let deniedReadSuspension: Duration = .seconds(3600)

    /// 게이트 여유가 CC 의 리프레시 창·요청 한 번·시계 여유의 합보다 작으면 거부한다. 게이트를 송신
    /// 직전에 다시 재므로 서버는 늦어도 그 여유 안쪽에서 요청을 본다. 원격 확인 허용 판독의 기본은
    /// 허용하지 않음이다.
    package init?(remoteMinRemainingLife: Duration = .seconds(15 * 60),
                  remoteTimeout: Duration = .seconds(10),
                  confirmDelay: Duration = .seconds(10),
                  maxConcurrentRemote: Int = 4,
                  batchDeadline: Duration = .seconds(120),
                  minRemoteSpacing: Duration = .seconds(10 * 60),
                  maxRetryAfterHold: Duration = .seconds(6 * 3600),
                  readSuspensionPeriod: Duration = LoginJudgePolicy.deniedReadSuspension,
                  markedRevokeReleaseAfter: Duration = .seconds(24 * 3600),
                  wedgeReleaseAfter: Duration = .seconds(30 * 60),
                  remoteCheckAllowed: @escaping @Sendable () -> Bool = { false }) {
        guard remoteMinRemainingLife >= Self.cliRefreshWindow + remoteTimeout + Self.clockAllowance else {
            return nil
        }
        self.remoteMinRemainingLife = remoteMinRemainingLife
        self.remoteTimeout = remoteTimeout
        self.confirmDelay = confirmDelay
        self.maxConcurrentRemote = maxConcurrentRemote
        self.batchDeadline = batchDeadline
        self.minRemoteSpacing = minRemoteSpacing
        self.maxRetryAfterHold = maxRetryAfterHold
        self.readSuspensionPeriod = readSuspensionPeriod
        self.markedRevokeReleaseAfter = markedRevokeReleaseAfter
        self.wedgeReleaseAfter = wedgeReleaseAfter
        self.remoteCheckAllowed = remoteCheckAllowed
    }
}

package struct LoginJudge: Sendable {
    static let profileScope = "user:profile"

    private let keychain: LoginKeychainRelay
    private let plaintext: any LoginPlaintextStorePresence
    private let remote: any LoginRemoteProbe
    private let account: LoginKeychainAccount
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private let deadlineArming: any LoginDeadlineArming
    private let policy: LoginJudgePolicy

    init(keychain: LoginKeychainRelay, plaintext: any LoginPlaintextStorePresence,
         remote: any LoginRemoteProbe, account: LoginKeychainAccount,
         now: @escaping @Sendable () -> Date, sleep: @escaping @Sendable (Duration) async throws -> Void,
         deadlineArming: any LoginDeadlineArming, policy: LoginJudgePolicy) {
        self.keychain = keychain
        self.plaintext = plaintext
        self.remote = remote
        self.account = account
        self.now = now
        self.sleep = sleep
        self.deadlineArming = deadlineArming
        self.policy = policy
    }

    /// 전체 함수: 입력마다 판정 하나를 입력 순서대로 돌려주고 던지지 않는다.
    package func judge(_ requests: [LoginRequest]) async -> [LoginJudgment] {
        let deadline = LoginBatchDeadline()
        let armed = deadlineArming.arm(after: policy.batchDeadline) { deadline.fire() }

        var work: [Work] = []
        work.reserveCapacity(requests.count)
        for request in requests {
            if deadline.hasFired {
                work.append(Work(request: request, verdict: .unobserved(.deadlineExceeded)))
            } else if Task.isCancelled {
                work.append(Work(request: request, verdict: .unobserved(.cancelled)))
            } else {
                work.append(await localPhase(request, deadline: deadline))
            }
        }

        await remotePhase(&work, deadline: deadline)

        armed.disarm()
        let finishedAt = now()
        return work.map { item in
            let provisional = LoginJudgment(subject: item.request.subject, slotService: item.slotService,
                                            verdict: item.verdict, observedAt: finishedAt,
                                            generation: item.generation, remoteAttemptAt: item.remoteAttemptAt,
                                            carry: LoginCarry.seeded(from: .ok))
            let carry = LoginCarry.next(after: provisional, previous: item.request.previous, policy: policy)
            return LoginJudgment(subject: provisional.subject, slotService: provisional.slotService,
                                 verdict: provisional.verdict, observedAt: finishedAt,
                                 generation: provisional.generation,
                                 remoteAttemptAt: provisional.remoteAttemptAt, carry: carry)
        }
    }

    // MARK: - 주체별 작업 상태

    private struct Work {
        let request: LoginRequest
        var slotService: String?
        var slot: KeychainSlot?
        var verdict: LoginVerdict
        var generation: Int64?
        var remoteAttemptAt: Date?
        /// 원격 창에 들어갈 자격. 로컬 게이트를 통과한 주체만 값이 있다.
        var credential: LoginLiveCredential?
        var horizonPassed = false

        init(request: LoginRequest, verdict: LoginVerdict) {
            self.request = request
            self.verdict = verdict
        }
    }

    // MARK: - 로컬 단계

    private func localPhase(_ request: LoginRequest, deadline: LoginBatchDeadline) async -> Work {
        var item = Work(request: request, verdict: .unobserved(.deadlineExceeded))
        let service: String
        switch LoginSlotNaming.service(forConfigDir: request.subject.configDir) {
        case .invalid(let reason):
            item.verdict = .misconfigured(reason)
            return item
        case .service(let derived):
            service = derived
        }
        let slot = KeychainSlot(service: service, account: account.name)
        item.slotService = service
        item.slot = slot

        let start = now()
        let depth = effectiveDepth(request, service: service, at: start)

        // L1 존재
        let existence = await keychain.run(startedAt: now(), deadline: deadline) { reader in
            await reader.exists(slot)
        }
        switch existence {
        case .refused(let since):
            item.verdict = .unobserved(.keychainWedged(since: since))
            return item
        case .abandoned:
            item.verdict = .unobserved(.deadlineExceeded)
            return item
        case .value(.failed):
            item.verdict = .unobserved(.keychainUnavailable)
            return item
        case .value(.absent):
            switch await absence(of: request.subject, slot: slot, deadline: deadline) {
            case .settled(let verdict):
                item.verdict = verdict
                return item
            case .present:
                break
            }
        case .value(.present):
            break
        }

        switch depth {
        case .presence(let reason):
            item.verdict = .ok(.presenceOnly(reason))
            return item
        case .credential, .remote:
            break
        }

        // L2 자격. 부재 재진입은 한 번만 한다 — 재질의가 다시 슬롯을 찾으면 존재만 증명된 채로 남는다.
        var reentered = false
        while true {
            let read = await readCredential(slot, deadline: deadline)
            switch read {
            case .refused(let since):
                item.verdict = .unobserved(.keychainWedged(since: since))
                return item
            case .abandoned:
                item.verdict = .unobserved(.deadlineExceeded)
                return item
            case .value(.failed(let failure)):
                item.verdict = .ok(.presenceOnly(.readFailed(failure)))
                return item
            case .value(.entryMissing):
                switch await absence(of: request.subject, slot: slot, deadline: deadline) {
                case .settled(let verdict):
                    item.verdict = verdict
                    return item
                case .present:
                    if reentered {
                        item.verdict = .unobserved(.keychainUnavailable)
                        return item
                    }
                    reentered = true
                    continue
                }
            case .value(.projected(.dead)):
                item.verdict = .revoked(.cliMarkedDead)
                return item
            case .value(.projected(.unrecognized)):
                item.verdict = .ok(.presenceOnly(.credentialUnrecognized))
                return item
            case .value(.projected(.live(let credential))):
                let observed = now()
                item.generation = credential.expiresAt
                item.horizonPassed = credential.horizonPassed(at: observed)
                switch depth {
                case .presence:
                    item.verdict = .ok(.presenceOnly(.depthRequested))
                case .credential(let limit):
                    item.verdict = .ok(.localCredential(limit, horizonPassed: item.horizonPassed))
                case .remote:
                    // L3 첫 게이트
                    if let limit = gate(credential, at: observed) {
                        item.verdict = .ok(.localCredential(limit, horizonPassed: item.horizonPassed))
                    } else {
                        // 원격 창이 결론을 내지 못하면 이 대체 판정이 남는다.
                        item.verdict = .ok(.localCredential(.remoteCancelled, horizonPassed: item.horizonPassed))
                        item.credential = credential
                    }
                }
                return item
            }
        }
    }

    private enum EffectiveDepth {
        case presence(PresenceReason)
        case credential(LocalLimit)
        case remote
    }

    /// 요청 깊이에서 시작해 carry 에 따라 낮추기만 한다.
    private func effectiveDepth(_ request: LoginRequest, service: String, at now: Date) -> EffectiveDepth {
        let previous = request.previous
        switch request.depth {
        case .presence:
            return .presence(.depthRequested)
        case .credential, .remote:
            break
        }
        if let suspension = previous?.readSuspension, suspension.slot == service, now < suspension.until {
            return .presence(.readSuspended)
        }
        // 원격 확인이 허용되지 않았으면 원격 깊이 요청도 요청하지 않은 것과 같은 로컬 판정으로 답한다.
        guard request.depth == .remote, policy.remoteCheckAllowed() else { return .credential(.remoteNotRequested) }
        if let heldUntil = previous?.remoteHeldUntil, now < heldUntil {
            return .credential(.remoteHeld)
        }
        if let last = previous?.lastRemoteAttemptAt,
           now.timeIntervalSince(last) < loginInterval(policy.minRemoteSpacing) {
            return .credential(.remoteSpacing)
        }
        return .remote
    }

    private enum Absence {
        case settled(LoginVerdict)
        case present
    }

    /// 슬롯 부재 갈래. 평문 저장소가 있으면 ok, 판단 불가면 미관측, 없으면 슬롯을 한 번 더 묻는다.
    /// CC 는 새 저장소에 먼저 쓰고 옛 것을 지우므로 슬롯 → 파일 → 슬롯 순서가 이주 중의 둘 다 없음을 막는다.
    private func absence(of subject: LoginSubject, slot: KeychainSlot,
                         deadline: LoginBatchDeadline) async -> Absence {
        switch plaintext.isPresent(forConfigDir: subject.configDir) {
        case .some(true):
            return .settled(.ok(.plaintextStore))
        case .none:
            return .settled(.unobserved(.plaintextUnknown))
        case .some(false):
            break
        }
        let requery = await keychain.run(startedAt: now(), deadline: deadline) { reader in
            await reader.exists(slot)
        }
        switch requery {
        case .refused(let since):
            return .settled(.unobserved(.keychainWedged(since: since)))
        case .abandoned:
            return .settled(.unobserved(.deadlineExceeded))
        case .value(.failed):
            return .settled(.unobserved(.keychainUnavailable))
        case .value(.absent):
            return .settled(.loggedOut)
        case .value(.present):
            return .present
        }
    }

    private enum CredentialRead: Sendable {
        case projected(LoginProjection)
        case entryMissing
        case failed(ReadFailure)
    }

    /// 읽기와 투영을 한 릴레이 호출 안에서 한다. 블롭은 릴레이 밖으로 나오지 않는다.
    private func readCredential(_ slot: KeychainSlot,
                                deadline: LoginBatchDeadline) async -> LoginRelayOutcome<CredentialRead> {
        await keychain.run(startedAt: now(), deadline: deadline) { reader in
            switch await reader.read(slot) {
            case .blob(let blob):
                return .projected(LoginCredentialProjection.project(blob))
            case .entryMissing:
                return .entryMissing
            case .failed(let failure):
                return .failed(failure)
            }
        }
    }

    /// L3 게이트. 통과하면 nil.
    private func gate(_ credential: LoginLiveCredential, at now: Date) -> LocalLimit? {
        Self.gate(credential, at: now, minRemainingLife: policy.remoteMinRemainingLife)
    }

    private static func gate(_ credential: LoginLiveCredential, at now: Date,
                             minRemainingLife: Duration) -> LocalLimit? {
        guard credential.scopes.contains(profileScope) else { return .scopeLacksProfile }
        let remainingMs = credential.expiresAt - loginMilliseconds(now)
        let components = minRemainingLife.components
        let minimumMs = components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000
        if remainingMs < minimumMs { return .accessTokenNearExpiry }
        return nil
    }

    // MARK: - 원격 단계

    private enum ProbeStep: Sendable {
        case gated(LocalLimit)
        case answered(LoginRemoteResult)
    }

    private struct ProbeJob: Sendable {
        let index: Int
        let credential: LoginLiveCredential
    }

    private struct ProbeOutcome: Sendable {
        let index: Int
        /// nil 이면 마감·취소로 결론이 없었다.
        let step: ProbeStep?
        let sentAt: Date?
    }

    /// 폭 제한 창. 각 자식은 송신 직전에 새 시각으로 게이트를 다시 재고, 그 재평가와 요청 생성 사이에
    /// 중단점을 두지 않는다. 시작하지 못한 자식은 결론 없음으로 돌아온다.
    private func probeWindow(_ jobs: [ProbeJob], deadline: LoginBatchDeadline) async -> [ProbeOutcome] {
        guard !jobs.isEmpty else { return [] }
        let width = max(1, policy.maxConcurrentRemote)
        let remote = self.remote
        let now = self.now
        let minRemainingLife = policy.remoteMinRemainingLife
        return await withTaskGroup(of: ProbeOutcome.self) { group in
            var outcomes: [ProbeOutcome] = []
            var pending = jobs[...]
            var running = 0

            func startNext(_ group: inout TaskGroup<ProbeOutcome>) -> Bool {
                guard let job = pending.popFirst() else { return false }
                group.addTask {
                    if deadline.hasFired || Task.isCancelled {
                        return ProbeOutcome(index: job.index, step: nil, sentAt: nil)
                    }
                    let raced = await deadline.race { mark -> ProbeStep in
                        let sendAt = now()
                        if let limit = Self.gate(job.credential, at: sendAt, minRemainingLife: minRemainingLife) {
                            return .gated(limit)
                        }
                        mark.record(sendAt)
                        return .answered(await remote.probe(job.credential.bearer))
                    }
                    return ProbeOutcome(index: job.index, step: raced.value, sentAt: raced.sentAt)
                }
                return true
            }

            while running < width, startNext(&group) { running += 1 }
            while let outcome = await group.next() {
                outcomes.append(outcome)
                running -= 1
                while running < width, startNext(&group) { running += 1 }
            }
            return outcomes
        }
    }

    private func remotePhase(_ work: inout [Work], deadline: LoginBatchDeadline) async {
        let jobs = work.indices.compactMap { index in
            work[index].credential.map { ProbeJob(index: index, credential: $0) }
        }
        guard !jobs.isEmpty else { return }

        var unauthorized: [Int] = []
        for outcome in await probeWindow(jobs, deadline: deadline) {
            let index = outcome.index
            if let sentAt = outcome.sentAt { work[index].remoteAttemptAt = sentAt }
            let horizon = work[index].horizonPassed
            switch outcome.step {
            case .none:
                work[index].verdict = .ok(.localCredential(.remoteCancelled, horizonPassed: horizon))
            case .gated(let limit):
                work[index].verdict = .ok(.localCredential(limit, horizonPassed: horizon))
            case .answered(.unauthorized):
                // 확인 경로가 결론을 내지 못하면 이 대체 판정이 남는다.
                work[index].verdict = .ok(.localCredential(.remote401Unconfirmed, horizonPassed: horizon))
                unauthorized.append(index)
            case .answered(let result):
                work[index].verdict = Self.verdict(for: result, horizonPassed: horizon)
            }
        }
        guard !unauthorized.isEmpty else { return }

        let candidates = await confirmUnauthorized(unauthorized, work: &work, deadline: deadline)
        applyBreaker(candidates, work: &work)
    }

    /// 첫 프로브의 401 이외 결과.
    private static func verdict(for result: LoginRemoteResult, horizonPassed: Bool) -> LoginVerdict {
        let limit: LocalLimit
        switch result {
        case .confirmed:
            return .ok(.remoteConfirmed)
        case .unauthorized:
            limit = .remote401Unconfirmed
        case .forbidden:
            limit = .remoteForbidden
        case .throttled(let seconds):
            limit = .remoteThrottled(retryAfterSeconds: seconds)
        case .redirected:
            limit = .redirectRefused
        case .unavailable(let status):
            limit = .remoteUnavailable(status: status)
        case .transport(let kind):
            limit = .remoteTransport(kind)
        case .cancelled:
            limit = .remoteCancelled
        }
        return .ok(.localCredential(limit, horizonPassed: horizonPassed))
    }

    private enum ConfirmKind {
        /// 같은 토큰으로 다시 묻는다. 401 이면 확인된 후보다.
        case sameToken
        /// 토큰이 바뀌었다. 새 토큰으로 한 번 묻는다.
        case rotated
    }

    /// 401 재읽기와 확인 프로브. 확인된 401 후보의 색인을 돌려준다.
    private func confirmUnauthorized(_ indices: [Int], work: inout [Work],
                                     deadline: LoginBatchDeadline) async -> [Int] {
        if deadline.hasFired || Task.isCancelled { return [] }
        do {
            try await sleep(policy.confirmDelay)
        } catch {
            return []
        }

        var jobs: [ProbeJob] = []
        var kinds: [Int: ConfirmKind] = [:]
        for index in indices {
            guard !deadline.hasFired, !Task.isCancelled, let slot = work[index].slot,
                  let original = work[index].credential else { continue }
            let reread = await readCredential(slot, deadline: deadline)
            switch reread {
            case .refused, .abandoned:
                // 쐐기나 마감이 재읽기를 막으면 후보가 아니다.
                continue
            case .value(.failed(let failure)):
                work[index].verdict = .ok(.presenceOnly(.readFailed(failure)))
            case .value(.entryMissing):
                switch await absence(of: work[index].request.subject, slot: slot, deadline: deadline) {
                case .settled(let verdict):
                    work[index].verdict = verdict
                case .present:
                    work[index].verdict = .unobserved(.keychainUnavailable)
                }
            case .value(.projected(.dead)):
                work[index].verdict = .revoked(.cliMarkedDead)
            case .value(.projected(.unrecognized)):
                work[index].verdict = .ok(.presenceOnly(.credentialUnrecognized))
            case .value(.projected(.live(let fresh))):
                let observed = now()
                work[index].generation = fresh.expiresAt
                work[index].horizonPassed = fresh.horizonPassed(at: observed)
                if fresh.bearer.isSameCredential(as: original.bearer) {
                    kinds[index] = .sameToken
                    jobs.append(ProbeJob(index: index, credential: original))
                } else if let limit = gate(fresh, at: observed) {
                    work[index].verdict = .ok(.localCredential(limit, horizonPassed: work[index].horizonPassed))
                } else {
                    kinds[index] = .rotated
                    jobs.append(ProbeJob(index: index, credential: fresh))
                }
            }
        }

        var candidates: [Int] = []
        for outcome in await probeWindow(jobs, deadline: deadline) {
            let index = outcome.index
            if let sentAt = outcome.sentAt { work[index].remoteAttemptAt = sentAt }
            let horizon = work[index].horizonPassed
            switch (kinds[index], outcome.step) {
            case (.sameToken, .answered(.unauthorized)):
                candidates.append(index)
            case (.sameToken, .answered(.confirmed)):
                work[index].verdict = .ok(.remoteConfirmed)
            case (.sameToken, _), (.none, _):
                work[index].verdict = .ok(.localCredential(.remote401Unconfirmed, horizonPassed: horizon))
            case (.rotated, .answered(.unauthorized)):
                work[index].verdict = .ok(.localCredential(.raceWithLiveSession, horizonPassed: horizon))
            case (.rotated, .answered(let result)):
                work[index].verdict = Self.verdict(for: result, horizonPassed: horizon)
            case (.rotated, .gated(let limit)):
                work[index].verdict = .ok(.localCredential(limit, horizonPassed: horizon))
            case (.rotated, .none):
                work[index].verdict = .ok(.localCredential(.remoteCancelled, horizonPassed: horizon))
            }
        }
        return candidates
    }

    /// 계통적 401 차단기: 확인된 후보가 서로 다른 슬롯 하나에만 걸쳐 있고, 그와 다른 슬롯이 이 호출에서
    /// profile 200 을 받았을 때만 원격 revoke 를 낸다. 서버 전역 401 아래에서 잘못된 revoke 가 나오지 않게 한다.
    private func applyBreaker(_ candidates: [Int], work: inout [Work]) {
        guard !candidates.isEmpty else { return }
        let candidateSlots = Set(candidates.compactMap { work[$0].slotService })
        let controlExists = work.contains { item in
            guard item.verdict == .ok(.remoteConfirmed), let service = item.slotService else { return false }
            return !candidateSlots.contains(service)
        }
        let confirmed = candidateSlots.count == 1 && controlExists
        for index in candidates {
            work[index].verdict = confirmed
                ? .revoked(.remote401Confirmed)
                : .ok(.localCredential(.remoteSystemic401, horizonPassed: work[index].horizonPassed))
        }
    }
}
