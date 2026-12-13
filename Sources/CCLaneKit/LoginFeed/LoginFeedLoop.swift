import Foundation
import os

// 상주 발행 루프. 상태는 모두 직렬 상태 큐에 갇혀 있다.
//
// 폴 한 번: 틱이면 인벤토리를 읽고 지금 스냅숏으로 발행하고 실행 줄을 남긴 뒤, 진행 중인 배치가 없고
// 판정기가 조립돼 있으면 배치를 시작한다. 배치는 발행 경로 밖의 태스크에서 돌고, 끝나면 상태 큐로 돌아와
// 판정마다 carry 를 원장에 쓰고 곧바로 다시 발행한다. 진행 중인 배치가 있는 틱은 발행만 한다.
//
// 조립은 별도 직렬 큐에서 한 번에 하나만 돈다. 확정 실패는 다시 시도하지 않고, 던진 시도는 다음 틱에
// 다시 시도하며, 돌아오지 않는 시도가 있는 동안은 새로 들어가지 않는다. 그동안에도 발행은 틱마다 돈다.
//
// 감시견은 자기 큐에서 잠자기를 빼는 시계로 발행 완료를 본다. 상태 큐가 막혀도 감시견은 돈다.

/// 판정 이음매. 프로덕션 준수자는 판정기다.
package protocol LoginFeedJudging: Sendable {
    func judge(_ requests: [LoginRequest]) async -> [LoginJudgment]
}

extension LoginJudge: LoginFeedJudging {}

/// 조립의 결과. 던진 시도는 결과가 아니라 다음 틱의 재시도로 다룬다.
package enum LoginFeedAssembly: Sendable {
    case assembled(any LoginFeedJudging)
    /// 이 수명 동안 다시 시도하지 않는 실패.
    case failed(LoginFeedAssemblyFailure)
}

package enum LoginFeedAssemblyFailure: String, Sendable {
    case keychainPathOutsideHome = "keychain_path_outside_home"
    case policyNil = "policy_nil"
}

/// 루프가 바깥에 닿는 자리. 모두 주입한다.
struct LoginFeedWiring: Sendable {
    let clocks: LoginFeedClocks
    /// 인벤토리 행. 읽을 수 없으면 nil.
    let inventory: @Sendable () -> [LoginSubject]?
    /// 사용량 파일을 한 번 쓰고 그 종료 코드를 낸다.
    let publish: @Sendable (UsageLoginSource) -> Int32
    let runLine: @Sendable (Int32) -> Void
    /// 닫힌 토큰 줄만 넘긴다.
    let log: @Sendable (String) -> Void
    /// 수명을 끝낸다. 한 번만 불린다.
    let exit: @Sendable (Int32) -> Void
    let write: @Sendable (Data, URL) throws -> Void
    let ledgerFile: URL
    let assemble: @Sendable () throws -> LoginFeedAssembly
    /// 즉시 발행 요청의 지금 토큰. 요청이 없거나 읽을 수 없으면 nil.
    let publishRequest: @Sendable () -> String?
}

/// 폴과 감시견을 누가 미는가. 시험은 손으로 민다.
enum LoginFeedPacing: Sendable {
    case dispatch
    case manual
}

final class LoginFeedLoop: @unchecked Sendable {
    private enum AssemblyPhase {
        /// 시도 중이 아니다. `threw` 는 앞 시도가 던졌다는 뜻이다.
        case idle(threw: Bool)
        case attempting(threw: Bool)
        case assembled(any LoginFeedJudging)
        case failed
    }

    private struct Batch {
        let remote: Bool
        /// 원격 기한에 시작했다(표지 쓰기 실패로 presence 로 내려간 것 포함).
        let atDeadline: Bool
        let afterLifetime: Bool
        let ids: Set<String>
    }

    private struct Termination {
        var lastPublish: Duration
        var terminated = false
    }

    private let queue = DispatchQueue(label: "cc-lane.login-feed.state")
    private let assemblyQueue = DispatchQueue(label: "cc-lane.login-feed.assembly")
    private let watchdogQueue = DispatchQueue(label: "cc-lane.login-feed.watchdog")

    private let wiring: LoginFeedWiring
    private let schedule: LoginFeedSchedule?
    private let policy: LoginJudgePolicy?
    private let pacing: LoginFeedPacing
    private let lifetimeTokens: String
    private let o7Fallback: Bool
    private let termination: OSAllocatedUnfairLock<Termination>

    // 아래는 상태 큐에서만 읽고 쓴다.
    private var contents: LoginFeedLedgerContents
    private var restored: [String: LoginCarry]
    private var memory: [String: LoginCarry] = [:]
    private let started: Duration
    private var lastTick: LoginFeedTickMark?
    /// 마지막으로 발행에 반영한 즉시 발행 요청 토큰. 기동 때의 토큰은 첫 틱이 반영한다.
    private var consumedRequest: String?
    private var remoteDeadline: Duration
    private var batch: Batch?
    private var assembly: AssemblyPhase = .idle(threw: false)
    private var finished = false
    private var idleWaiters: [@Sendable () -> Void] = []
    private var assemblyWaiters: [@Sendable () -> Void] = []

    /// 원장을 적재하고 복원 보정을 건다. 감시견은 `start` 가 곧바로 시작한다.
    init(wiring: LoginFeedWiring, policy: LoginJudgePolicy?, o7Fallback: Bool, userEnvironmentSet: Bool,
         pacing: LoginFeedPacing) {
        self.wiring = wiring
        self.policy = policy
        self.pacing = pacing
        self.o7Fallback = o7Fallback
        schedule = policy.map(LoginFeedSchedule.init(policy:))
        lifetimeTokens = "user_env=" + (userEnvironmentSet ? "set" : "unset") + " o7=" + (o7Fallback ? "fallback" : "absent")

        let loadedAt = wiring.clocks.wall()
        let loadedContinuous = wiring.clocks.continuous()
        started = loadedContinuous
        termination = OSAllocatedUnfairLock(initialState: Termination(lastPublish: wiring.clocks.uptime()))

        let load = LoginFeedLedger.load(from: wiring.ledgerFile, loadedAt: loadedAt)
        for token in load.tokens { wiring.log(token) }
        contents = load.contents
        var restored: [String: LoginCarry] = [:]
        if let policy {
            for (id, entry) in load.contents.entries {
                restored[id] = LoginCarry.restored(entry.record, now: loadedAt, policy: policy)
            }
        }
        self.restored = restored
        if let schedule {
            let deadline = schedule.firstRemoteDeadline(marker: load.contents.remoteBatch, loadedAt: loadedAt)
            remoteDeadline = schedule.continuousDeadline(deadline, loadedAt: loadedAt, loadedContinuous: loadedContinuous)
        } else {
            remoteDeadline = loadedContinuous
        }
    }

    // MARK: - 기동

    /// 감시견 → 수명 줄 → 첫 틱 → 조립 시작 → 폴 루프. 호출한 스레드를 막지 않는다.
    func start() {
        if pacing == .dispatch { scheduleWatchdog() }
        queue.async { [self] in
            wiring.log("assembled=no " + lifetimeTokens)
            consumedRequest = wiring.publishRequest()
            poll(forced: true)
            if o7Fallback {
                settleAssembly(.failed(nil))
            } else if policy == nil {
                settleAssembly(.failed(.policyNil))
            } else {
                attemptAssembly()
            }
            if pacing == .dispatch { schedulePoll() }
        }
    }

    // MARK: - 폴과 틱

    private func schedulePoll() {
        queue.asyncAfter(deadline: .now() + loginInterval(LoginFeedSchedule.poll)) { [self] in
            poll(forced: false)
            if !finished { schedulePoll() }
        }
    }

    private func poll(forced: Bool) {
        guard !finished else { return }
        let wall = wiring.clocks.wall()
        let now = wiring.clocks.continuous()
        // 소비한 것과 다른 요청 토큰은 정규 틱을 기다리지 않는 틱이다. 다음 정규 틱은 이 시각부터 다시 센다.
        let request = wiring.publishRequest()
        let requested = request != nil && request != consumedRequest
        guard forced || requested || LoginFeedSchedule.isTick(wall: wall, continuous: now, previous: lastTick) else {
            return
        }
        lastTick = LoginFeedTickMark(wall: wall, continuous: now)

        let subjects = wiring.inventory()
        publish(subjects: subjects, at: wall)
        consumedRequest = request

        let canRunRemote: Bool
        if case .assembled = assembly { canRunRemote = true } else { canRunRemote = false }
        if !canRunRemote, batch == nil, LoginFeedSchedule.isLifetimeOver(started: started, now: now) {
            finish(0)
            return
        }
        if case .idle(threw: true) = assembly, !forced { attemptAssembly() }
        if batch == nil, case .assembled(let judge) = assembly, let subjects, !subjects.isEmpty {
            startBatch(judge: judge, subjects: subjects, wall: wall, now: now)
        }
    }

    private var allNull: Bool {
        switch assembly {
        case .failed: return true
        case .idle(let threw), .attempting(let threw): return threw
        case .assembled: return false
        }
    }

    private func publish(subjects: [LoginSubject]?, at wall: Date) {
        let source = LoginFeedSnapshot.source(subjects: subjects ?? [], entries: contents.entries, now: wall,
                                              allNull: allNull)
        let code = wiring.publish(source)
        wiring.runLine(code)
        let uptime = wiring.clocks.uptime()
        termination.withLock { $0.lastPublish = uptime }
    }

    // MARK: - 배치

    private func startBatch(judge: any LoginFeedJudging, subjects: [LoginSubject], wall: Date, now: Duration) {
        var depth = LoginProbeDepth.presence
        let atDeadline = now >= remoteDeadline
        if atDeadline {
            var marked = contents
            marked.remoteBatch.startedAt = loginMilliseconds(wall)
            let wrote = writeLedger(marked)
            if wrote { contents = marked }
            let after = wiring.clocks.continuous()
            if wrote, after - now <= LoginFeedSchedule.markerLimit { depth = .remote }
        }
        let requests = subjects.map { subject in
            LoginRequest(subject: subject, depth: depth, previous: memory[subject.id] ?? restored[subject.id])
        }
        let current = Batch(remote: depth == .remote, atDeadline: atDeadline,
                            afterLifetime: LoginFeedSchedule.isLifetimeOver(started: started, now: now),
                            ids: Set(subjects.map(\.id)))
        batch = current
        Task { [self] in
            let judgments = await judge.judge(requests)
            queue.async { self.complete(current, judgments) }
        }
    }

    private func complete(_ completed: Batch, _ judgments: [LoginJudgment]) {
        let wall = wiring.clocks.wall()
        let now = wiring.clocks.continuous()
        for judgment in judgments {
            let id = judgment.subject.id
            memory[id] = judgment.carry
            contents.entries[id] = LoginFeedEntry(record: judgment.record, configDir: judgment.subject.configDir,
                                                  observedAt: loginMilliseconds(judgment.observedAt))
        }
        if completed.remote, let schedule {
            contents.remoteBatch.finishedAt = loginMilliseconds(wall)
            remoteDeadline = schedule.nextRemoteDeadline(completedAt: now)
        }
        contents = LoginFeedLedger.pruned(contents, keeping: completed.ids, now: wall)
        memory = memory.filter { contents.entries[$0.key] != nil }
        restored = restored.filter { contents.entries[$0.key] != nil }
        _ = writeLedger(contents)
        batch = nil

        publish(subjects: wiring.inventory(), at: wall)
        if completed.atDeadline, completed.afterLifetime { finish(0) }

        let waiters = idleWaiters
        idleWaiters = []
        for waiter in waiters { waiter() }
    }

    private func writeLedger(_ contents: LoginFeedLedgerContents) -> Bool {
        do {
            try wiring.write(try LoginFeedLedger.encode(contents), wiring.ledgerFile)
            return true
        } catch {
            return false
        }
    }

    // MARK: - 조립

    private func attemptAssembly() {
        guard case .idle(let threw) = assembly else { return }
        assembly = .attempting(threw: threw)
        let assemble = wiring.assemble
        assemblyQueue.async { [self] in
            do {
                let outcome = try assemble()
                queue.async { self.settleAssembly(outcome) }
            } catch {
                queue.async { self.assemblyThrew() }
            }
        }
    }

    private enum Settlement {
        case assembled(any LoginFeedJudging)
        case failed(LoginFeedAssemblyFailure?)
    }

    private func settleAssembly(_ outcome: LoginFeedAssembly) {
        switch outcome {
        case .assembled(let judge): settleAssembly(.assembled(judge) as Settlement)
        case .failed(let reason): settleAssembly(.failed(reason) as Settlement)
        }
    }

    /// `failed(nil)` 은 O7 대체로 시도하지 않은 수명이다.
    private func settleAssembly(_ settlement: Settlement) {
        switch settlement {
        case .assembled(let judge):
            assembly = .assembled(judge)
            wiring.log("assembled=yes " + lifetimeTokens)
        case .failed(let reason):
            assembly = .failed
            wiring.log("assembled=failed assembly_reason=" + (reason?.rawValue ?? "o7") + " " + lifetimeTokens)
        }
        releaseAssemblyWaiters()
    }

    private func assemblyThrew() {
        assembly = .idle(threw: true)
        wiring.log("assembled=no assembly_reason=throw " + lifetimeTokens)
        releaseAssemblyWaiters()
    }

    private func releaseAssemblyWaiters() {
        let waiters = assemblyWaiters
        assemblyWaiters = []
        for waiter in waiters { waiter() }
    }

    // MARK: - 감시견과 종료

    private func scheduleWatchdog() {
        watchdogQueue.asyncAfter(deadline: .now() + loginInterval(LoginFeedSchedule.poll)) { [self] in
            checkWatchdog()
            if !termination.withLock({ $0.terminated }) { scheduleWatchdog() }
        }
    }

    /// 발행 완료가 감시견 시간 동안 없었으면 1 로 끝낸다.
    func checkWatchdog() {
        let now = wiring.clocks.uptime()
        let fire = termination.withLock { state -> Bool in
            guard !state.terminated, now - state.lastPublish >= LoginFeedSchedule.watchdog else { return false }
            state.terminated = true
            return true
        }
        if fire { wiring.exit(1) }
    }

    private func finish(_ code: Int32) {
        finished = true
        let first = termination.withLock { state -> Bool in
            guard !state.terminated else { return false }
            state.terminated = true
            return true
        }
        if first { wiring.exit(code) }
    }

    // MARK: - 손으로 미는 쪽

    /// 폴 한 번을 상태 큐에 넣는다.
    func pollNow() {
        queue.async { [self] in poll(forced: false) }
    }

    /// 상태 큐에 먼저 들어간 일이 모두 끝날 때까지 기다린다.
    func settle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }

    /// 진행 중인 배치가 끝날 때까지 기다린다.
    func batchSettled() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if batch == nil {
                    continuation.resume()
                } else {
                    idleWaiters.append { continuation.resume() }
                }
            }
        }
    }

    /// 진행 중인 조립 시도가 정해질 때까지 기다린다.
    func assemblySettled() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if case .attempting = assembly {
                    assemblyWaiters.append { continuation.resume() }
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// 진행 중인 배치가 있는가.
    func hasBatch() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            queue.async { [self] in continuation.resume(returning: batch != nil) }
        }
    }
}
