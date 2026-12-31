import Foundation
import os
import Testing
@testable import CCLaneKit

// 상주 발행 루프 시험의 대역. 시계 셋·발행·실행 줄·로그·종료·원장 쓰기·조립·판정을 모두 주입하고,
// 원장은 임시 디렉터리의 실제 파일에 쓴다. 폴과 감시견은 시험이 손으로 민다.

/// 주입 시계 셋. 벽시계는 판정기 대역과 같은 시험 시계를 나눠 쓴다.
final class LoginFeedTestClocks: Sendable {
    private struct Monotonic {
        var continuous: Duration
        var uptime: Duration
    }

    let wall: LoginTestClock
    private let monotonic = OSAllocatedUnfairLock(initialState: Monotonic(continuous: .seconds(1000),
                                                                          uptime: .seconds(1000)))

    init(wall: LoginTestClock = LoginTestClock()) {
        self.wall = wall
    }

    var clocks: LoginFeedClocks {
        LoginFeedClocks(wall: { [wall] in wall.now() },
                        continuous: { [monotonic] in monotonic.withLock { $0.continuous } },
                        uptime: { [monotonic] in monotonic.withLock { $0.uptime } })
    }

    var continuous: Duration { monotonic.withLock { $0.continuous } }

    /// 셋을 함께 앞당긴다 — 깨어 있는 동안 흐른 시간.
    func advance(_ seconds: Double) {
        advance(wall: seconds, continuous: seconds, uptime: seconds)
    }

    func advance(wall seconds: Double = 0, continuous: Double = 0, uptime: Double = 0) {
        wall.advance(by: seconds)
        monotonic.withLock {
            $0.continuous += .seconds(continuous)
            $0.uptime += .seconds(uptime)
        }
    }
}

/// 바깥으로 나간 일의 순서 기록.
final class LoginFeedRecorder: Sendable {
    enum Event: Equatable, Sendable {
        case publish
        case runLine(Int32)
        case log(String)
        case readFailure(String)
        case assemble
        case exit(Int32)
    }

    private struct State {
        var events: [Event] = []
        var sources: [UsageLoginSource] = []
        var publishCode: Int32 = 0
        var publishHook: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func record(_ event: Event) {
        state.withLock { $0.events.append(event) }
    }

    func publish(_ source: UsageLoginSource) -> Int32 {
        let (code, hook) = state.withLock { s -> (Int32, (@Sendable () -> Void)?) in
            s.events.append(.publish)
            s.sources.append(source)
            return (s.publishCode, s.publishHook)
        }
        hook?()
        return code
    }

    func setPublishCode(_ code: Int32) {
        state.withLock { $0.publishCode = code }
    }

    /// 발행마다 불린다. 발행 클로저 안에서 막히는 발행을 흉내 낼 때 쓴다.
    func setPublishHook(_ hook: (@Sendable () -> Void)?) {
        state.withLock { $0.publishHook = hook }
    }

    var events: [Event] { state.withLock { $0.events } }
    var sources: [UsageLoginSource] { state.withLock { $0.sources } }
    var publishCount: Int { sources.count }
    var lastSource: UsageLoginSource? { sources.last }

    var logs: [String] {
        events.compactMap { if case .log(let line) = $0 { line } else { nil } }
    }

    var readFailures: [String] {
        events.compactMap { if case .readFailure(let line) = $0 { line } else { nil } }
    }

    var exits: [Int32] {
        events.compactMap { if case .exit(let code) = $0 { code } else { nil } }
    }

    var runLines: [Int32] {
        events.compactMap { if case .runLine(let code) = $0 { code } else { nil } }
    }

    func firstIndex(of event: Event) -> Int? {
        events.firstIndex(of: event)
    }
}

/// 원장 쓰기 클로저. 실제 내구 쓰기를 하되 실패와 지연을 주입할 수 있다.
final class LoginFeedLedgerSink: Sendable {
    struct WriteError: Error {}

    private struct State {
        var writes: [Data] = []
        var failing = false
        var delay: Double = 0
    }

    private let clocks: LoginFeedTestClocks
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(clocks: LoginFeedTestClocks) {
        self.clocks = clocks
    }

    func write(_ data: Data, to url: URL) throws {
        let (failing, delay) = state.withLock { s -> (Bool, Double) in
            s.writes.append(data)
            return (s.failing, s.delay)
        }
        if delay > 0 { clocks.advance(continuous: delay) }
        if failing { throw WriteError() }
        try LoginFeedLedger.durableWrite(data, url)
    }

    func setFailing(_ failing: Bool) {
        state.withLock { $0.failing = failing }
    }

    /// 쓰기 한 번이 단조 시계로 걸리는 시간.
    func setDelay(_ seconds: Double) {
        state.withLock { $0.delay = seconds }
    }

    var writeCount: Int { state.withLock { $0.writes.count } }
    var writes: [Data] { state.withLock { $0.writes } }
}

/// 판정 이음매 대역. 받은 요청을 적고, 붙들면 놓을 때까지 돌아오지 않는다.
final class LoginFeedTestJudge: LoginFeedJudging {
    private struct State {
        var batches: [[LoginRequest]] = []
        var results: [[LoginJudgment]] = []
        var holding = false
        var gate = LoginHangGate()
        var onBatch: (@Sendable () -> Void)?
    }

    private let inner: any LoginFeedJudging
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(_ inner: any LoginFeedJudging) {
        self.inner = inner
    }

    func hold() {
        state.withLock {
            $0.holding = true
            $0.gate = LoginHangGate()
        }
    }

    func release() {
        let gate = state.withLock { s -> LoginHangGate in
            s.holding = false
            return s.gate
        }
        gate.open()
    }

    func setOnBatch(_ hook: @escaping @Sendable () -> Void) {
        state.withLock { $0.onBatch = hook }
    }

    var batches: [[LoginRequest]] { state.withLock { $0.batches } }

    /// 배치 시작은 루프 밖 작업에서 판정에 닿으므로, 붙든 배치를 재기 전에 그 배치가 이음매에 닿을 때까지
    /// 기다린다. 5초 안에 닿지 않으면 그대로 돌아와 뒤의 기대가 실패를 적게 한다.
    func entered(_ count: Int) async {
        for _ in 0..<5000 where batches.count < count {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// 끝난 배치의 판정. `batches` 와 같은 순서다.
    var results: [[LoginJudgment]] { state.withLock { $0.results } }

    func judge(_ requests: [LoginRequest]) async -> [LoginJudgment] {
        let (holding, gate, hook) = state.withLock { s -> (Bool, LoginHangGate, (@Sendable () -> Void)?) in
            s.batches.append(requests)
            return (s.holding, s.gate, s.onBatch)
        }
        hook?()
        if holding { await gate.wait() }
        let judgments = await inner.judge(requests)
        state.withLock { $0.results.append(judgments) }
        return judgments
    }
}

/// 수집 작업 대역. 연 회차의 계정과 넘겨받은 남은 수명 클로저를 적고, 붙들면 놓을 때까지 회차가 돌아오지 않는다.
final class LoginFeedTestCollection: Sendable {
    private struct State {
        var opened = 0
        var rounds: [[String]] = []
        var holding = false
        var gate = LoginHangGate()
        var lifetimeRemaining: (@Sendable () -> Duration?)?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var collection: LoginFeedCollection {
        LoginFeedCollection { [self] remaining in
            state.withLock {
                $0.opened += 1
                $0.lifetimeRemaining = remaining
            }
            return { [self] accounts in await round(accounts) }
        }
    }

    private func round(_ accounts: [InventoryAccount]) async {
        let (holding, gate) = state.withLock { s -> (Bool, LoginHangGate) in
            s.rounds.append(accounts.map(\.id))
            return (s.holding, s.gate)
        }
        if holding { await gate.wait() }
    }

    func hold() {
        state.withLock {
            $0.holding = true
            $0.gate = LoginHangGate()
        }
    }

    func release() {
        let gate = state.withLock { s -> LoginHangGate in
            s.holding = false
            return s.gate
        }
        gate.open()
    }

    /// 루프가 수집 작업을 연 횟수.
    var opened: Int { state.withLock { $0.opened } }
    /// 연 회차마다 받은 계정 id.
    var rounds: [[String]] { state.withLock { $0.rounds } }
    /// 루프가 넘긴 남은 수명. 수집 작업을 열기 전이면 nil.
    var lifetimeRemaining: Duration? { state.withLock { $0.lifetimeRemaining }?() }
}

/// 조립 클로저. 각본을 앞에서부터 소비하고 마지막 원소를 되풀이한다.
final class LoginFeedAssembler: Sendable {
    enum Step: Sendable {
        case assembled
        case failed(LoginFeedAssemblyFailure)
        case throwing
        /// `releaseHang` 전에는 돌아오지 않는다. 그다음에는 조립된다.
        case hang
    }

    struct AssemblyThrew: Error {}

    private let judge: any LoginFeedJudging
    private let collection: LoginFeedCollection?
    private let recorder: LoginFeedRecorder
    private let script: OSAllocatedUnfairLock<[Step]>
    private let attempts = OSAllocatedUnfairLock(initialState: 0)
    private let hangGate = DispatchSemaphore(value: 0)

    init(_ steps: [Step], judge: any LoginFeedJudging, collection: LoginFeedCollection? = nil,
         recorder: LoginFeedRecorder) {
        script = OSAllocatedUnfairLock(uncheckedState: steps)
        self.judge = judge
        self.collection = collection
        self.recorder = recorder
    }

    var attemptCount: Int { attempts.withLock { $0 } }

    func releaseHang() {
        hangGate.signal()
    }

    func assemble() throws -> LoginFeedAssembly {
        attempts.withLock { $0 += 1 }
        recorder.record(.assemble)
        let step = script.withLock { steps -> Step in
            let first = steps.first ?? .assembled
            if steps.count > 1 { steps.removeFirst() }
            return first
        }
        switch step {
        case .assembled:
            return .assembled(judge, collection: collection)
        case .failed(let reason):
            return .failed(reason)
        case .throwing:
            throw AssemblyThrew()
        case .hang:
            hangGate.wait()
            return .assembled(judge, collection: collection)
        }
    }
}

/// 인벤토리 대역. nil 이면 읽을 수 없는 인벤토리다.
final class LoginFeedTestInventory: Sendable {
    private let state: OSAllocatedUnfairLock<[LoginSubject]?>

    init(_ subjects: [LoginSubject]?) {
        state = OSAllocatedUnfairLock(uncheckedState: subjects)
    }

    func set(_ subjects: [LoginSubject]?) {
        state.withLock { $0 = subjects }
    }

    var subjects: [LoginSubject]? { state.withLock { $0 } }
}

/// 즉시 발행 요청 파일 대역. nil 이면 요청이 없다.
final class LoginFeedTestPublishRequest: Sendable {
    private let state = OSAllocatedUnfairLock<String?>(initialState: nil)

    func set(_ token: String?) {
        state.withLock { $0 = token }
    }

    var token: String? { state.withLock { $0 } }
}

/// 다시 읽기 요청 파일 대역. 계정 id 마다 누른 시각(ms)이다.
final class LoginFeedTestReadRetries: Sendable {
    private let state = OSAllocatedUnfairLock<[String: Int64]>(initialState: [:])

    func set(_ id: String, at pressed: Int64) {
        state.withLock { $0[id] = pressed }
    }

    var requests: [String: Int64] { state.withLock { $0 } }
}

enum LoginFeedFixture {
    /// profile 원격 확인을 허용하는 정책. 원격 경로를 기대하는 루프 시험이 이 정책의 판정기를 쓴다.
    static let policy = LoginJudgePolicy(remoteCheckAllowed: { true })!

    /// 판정기 대역의 슬롯 하나에 살아 있는 자격을 싣는다.
    static func liveCredentials(_ names: [String], clock: LoginTestClock) -> LoginScriptedCredentials {
        let expiry = clock.milliseconds + 6 * 3600 * 1000
        var exists: [String: [LoginSlotPresence]] = [:]
        var reads: [String: [LoginCredentialRead]] = [:]
        for (index, name) in names.enumerated() {
            exists[LoginFixtures.service(name)] = [.present]
            reads[LoginFixtures.service(name)] = [LoginFixtures.live(index, expiresAt: expiry)]
        }
        return LoginScriptedCredentials(exists: exists, reads: reads)
    }

    /// 계정마다 원격이 늘 확인하는 판정기 한 벌.
    static func rig(_ names: [String], clock: LoginTestClock,
                    answers: [LoginRemoteResult]? = nil) -> LoginJudgeRig {
        let remote = LoginScriptedRemote(clock: clock, answers: names.indices.map {
            (LoginFixtures.bearer($0), answers ?? [.confirmed])
        })
        return LoginJudgeRig(clock: clock, credentials: liveCredentials(names, clock: clock), remote: remote,
                             policy: policy)
    }

    static func scratchDirectory(_ trash: FixtureTrash) throws -> URL {
        let url = testTemporaryRoot.appendingPathComponent("cc-lane-login-feed-\(UUID().uuidString)",
                                                           isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        trash.track(url)
        return url
    }
}

/// 루프 한 벌. 폴은 `tick` 으로, 감시견은 `loop.checkWatchdog()` 로 민다.
struct LoginFeedHarness {
    let directory: URL
    let clocks: LoginFeedTestClocks
    let recorder: LoginFeedRecorder
    let sink: LoginFeedLedgerSink
    let inventory: LoginFeedTestInventory
    let publishRequest: LoginFeedTestPublishRequest
    let readRetries: LoginFeedTestReadRetries
    let judge: LoginFeedTestJudge
    let assembler: LoginFeedAssembler
    let loop: LoginFeedLoop

    var ledgerFile: URL { LoginFeedLedger.file(in: directory) }

    /// `collection` 이 있으면 조립이 그 수집 작업을 판정기와 함께 싣는다. 수집 회차의 계정은 인벤토리 대역의
    /// 계정이다.
    init(trash: FixtureTrash,
         names: [String],
         inner: (any LoginFeedJudging)? = nil,
         clocks: LoginFeedTestClocks = LoginFeedTestClocks(),
         steps: [LoginFeedAssembler.Step] = [.assembled],
         policy: LoginJudgePolicy? = LoginFeedFixture.policy,
         o7Fallback: Bool = false,
         ledger: Data? = nil,
         directory: URL? = nil,
         collection: LoginFeedTestCollection? = nil) throws {
        let directory = try directory ?? LoginFeedFixture.scratchDirectory(trash)
        if let ledger { try LoginFeedLedger.durableWrite(ledger, LoginFeedLedger.file(in: directory)) }
        self.directory = directory
        self.clocks = clocks
        let recorder = LoginFeedRecorder()
        self.recorder = recorder
        let sink = LoginFeedLedgerSink(clocks: clocks)
        self.sink = sink
        let inventory = LoginFeedTestInventory(names.map { LoginFixtures.subject($0) })
        self.inventory = inventory
        let publishRequest = LoginFeedTestPublishRequest()
        self.publishRequest = publishRequest
        let readRetries = LoginFeedTestReadRetries()
        self.readRetries = readRetries
        let judge = LoginFeedTestJudge(inner ?? LoginFeedFixture.rig(names, clock: clocks.wall).judge)
        self.judge = judge
        let assembler = LoginFeedAssembler(steps, judge: judge, collection: collection?.collection,
                                           recorder: recorder)
        self.assembler = assembler
        // 시험이 기다리지 않은 배치가 트래시 해제 뒤에 원장을 쓰면 막고 보고한다. 루프는 이 던짐을
        // 쓰기 실패로 받는다.
        let liveness = trash.liveness
        let wiring = LoginFeedWiring(
            clocks: clocks.clocks,
            inventory: { inventory.subjects },
            publish: { recorder.publish($0) },
            runLine: { recorder.record(.runLine($0)) },
            log: { recorder.record(.log($0)) },
            readFailure: { recorder.record(.readFailure($0)) },
            exit: { recorder.record(.exit($0)) },
            write: { data, url in
                try liveness.checkWrite(path: url.path)
                try sink.write(data, to: url)
            },
            ledgerFile: LoginFeedLedger.file(in: directory),
            assemble: { try assembler.assemble() },
            publishRequest: { publishRequest.token },
            readRetries: { _ in readRetries.requests },
            collectionAccounts: {
                inventory.subjects?.map { BorrowPolicyFixture.account($0.id, configDir: $0.configDir) }
            })
        loop = LoginFeedLoop(wiring: wiring, policy: policy, o7Fallback: o7Fallback, userEnvironmentSet: true,
                             pacing: .manual)
    }

    /// 기동하고 첫 조립 시도가 정해질 때까지 기다린다. 수집 작업은 조립 뒤에 상태 큐가 아닌 수집 큐에서
    /// 열리므로 그 큐까지 기다린다.
    func start() async {
        loop.start()
        await loop.settle()
        await loop.assemblySettled()
        await loop.settle()
        await loop.collectionSettled()
    }

    /// 기동하고 첫 배치(조립 뒤 첫 틱)를 끝까지 돌린다.
    func begin() async {
        await start()
        await tick()
        await drain()
    }

    /// 시계를 함께 앞당기고 폴 한 번을 돌린다.
    func tick(_ seconds: Double = 60) async {
        clocks.advance(seconds)
        await poll()
    }

    func poll() async {
        loop.pollNow()
        await loop.settle()
    }

    /// 폴 한 번이 연 수집 회차와 그 뒤의 발행까지 기다린다.
    func pollAndCollect() async {
        await poll()
        await loop.collectionSettled()
        await loop.settle()
    }

    /// 진행 중인 배치를 끝까지 기다린다.
    func drain() async {
        await loop.batchSettled()
        await loop.settle()
    }

    func ledger() throws -> LoginFeedLedgerContents {
        let data = try #require(try StoreIO.readData(at: ledgerFile))
        let load = LoginFeedLedger.decode(data, loadedAt: clocks.wall.now())
        #expect(load.tokens.isEmpty)
        return load.contents
    }

    /// 마지막 발행의 계정별 토큰.
    func lastTokens() -> [String: LoginToken] {
        guard case .judged(let entries)? = recorder.lastSource else { return [:] }
        return Dictionary(entries.map { ($0.subject.id, $0.token) }, uniquingKeysWith: { first, _ in first })
    }
}

/// 원장 바이트 만들기.
enum LoginFeedLedgerBytes {
    static func entry(_ name: String, token: LoginToken, observedAt: Int64, configDir: String? = nil,
                      recordDir: String? = nil, lastRemote: Int64? = nil, heldUntil: Int64? = nil,
                      suspensionUntil: Int64? = nil, failureKind: String? = nil,
                      failureAt: Int64? = nil) -> (String, LoginFeedEntry) {
        let directory = configDir ?? LoginFixtures.directory(name)
        let record = LoginCarryRecord(token: token.rawValue, revokedGeneration: nil, revokedByRemote: false,
                                      readSuspensionUntil: suspensionUntil, readFailingSince: nil,
                                      readFailureKind: failureKind, readFailureAt: failureAt,
                                      remoteHeldUntil: heldUntil, lastRemoteAttemptAt: lastRemote,
                                      configDir: recordDir ?? directory)
        return (name, LoginFeedEntry(record: record, configDir: directory, observedAt: observedAt))
    }

    static func data(_ entries: [(String, LoginFeedEntry)], startedAt: Int64? = nil,
                     finishedAt: Int64? = nil) throws -> Data {
        try LoginFeedLedger.encode(LoginFeedLedgerContents(
            entries: Dictionary(entries, uniquingKeysWith: { first, _ in first }),
            remoteBatch: LoginFeedRemoteBatch(startedAt: startedAt, finishedAt: finishedAt)))
    }
}
