import Foundation
import os
import Testing
@testable import CCLaneKit

// 로그인 판정기 시험의 대역. 라이브 keychain·계정 디렉터리·네트워크에 닿지 않고, 벽시계로 자지 않으며,
// 디렉터리 문자열은 열리지 않는 합성 경로다.

/// 원격 대역과 keychain 대역이 앞당길 수 있는 가변 시험 시계.
final class LoginTestClock: Sendable {
    private let state: OSAllocatedUnfairLock<Date>

    init(_ start: Date = Date(timeIntervalSince1970: 1_900_000_000)) {
        state = OSAllocatedUnfairLock(initialState: start)
    }

    var current: Date { state.withLock { $0 } }

    func now() -> Date { current }

    func advance(by interval: TimeInterval) {
        state.withLock { $0 = $0.addingTimeInterval(interval) }
    }

    func set(_ date: Date) {
        state.withLock { $0 = date }
    }

    /// 시계 기준 밀리초. 만료 시각 픽스처를 만들 때 쓴다.
    var milliseconds: Int64 { loginMilliseconds(current) }
}

/// 주입 sleep. 기다린 길이를 적고 시계를 그만큼 앞당긴다. 벽시계로 자지 않는다.
final class LoginTestSleeper: Sendable {
    private let clock: LoginTestClock
    private let recorded = OSAllocatedUnfairLock<[Duration]>(initialState: [])
    private let failing: Bool
    private let onSleep: (@Sendable () async -> Void)?

    init(clock: LoginTestClock, failing: Bool = false, onSleep: (@Sendable () async -> Void)? = nil) {
        self.clock = clock
        self.failing = failing
        self.onSleep = onSleep
    }

    var durations: [Duration] { recorded.withLock { $0 } }

    func sleep(_ duration: Duration) async throws {
        recorded.withLock { $0.append(duration) }
        if failing { throw CancellationError() }
        clock.advance(by: loginInterval(duration))
        await onSleep?()
    }
}

/// 시험이 쥔 방아쇠. 해제된 무장도 방아쇠를 당기면 콜백을 부른다 — 늦게 울린 실제 타이머를 흉내 낸다.
final class LoginTestDeadlineArming: LoginDeadlineArming {
    private struct Arm {
        var fire: @Sendable () -> Void
        var disarmed: Bool
    }

    private let arms = OSAllocatedUnfairLock<[Arm]>(uncheckedState: [])

    init() {}

    var armCount: Int { arms.withLock { $0.count } }
    var armedDurations: [Duration] { durations.withLock { $0 } }
    private let durations = OSAllocatedUnfairLock<[Duration]>(initialState: [])

    func isDisarmed(_ index: Int) -> Bool {
        arms.withLock { $0[index].disarmed }
    }

    func arm(after: Duration, _ fire: @escaping @Sendable () -> Void) -> any LoginDeadlineDisarming {
        durations.withLock { $0.append(after) }
        let index: Int = arms.withLock { list in
            list.append(Arm(fire: fire, disarmed: false))
            return list.count - 1
        }
        return LoginTestDisarming { [arms] in
            arms.withLock { $0[index].disarmed = true }
        }
    }

    /// 무장 `index` 의 방아쇠를 당긴다.
    func pull(_ index: Int) {
        let fire = arms.withLock { $0[index].fire }
        fire()
    }

    /// 가장 최근 무장의 방아쇠를 당긴다.
    func pullLatest() {
        pull(armCount - 1)
    }
}

private struct LoginTestDisarming: LoginDeadlineDisarming {
    let action: @Sendable () -> Void
    func disarm() { action() }
}

/// 슬롯마다 exists·read 의 각본을 내는 keychain 대역. 각본은 앞에서부터 소비하고 마지막 원소를 되풀이한다.
/// 읽기를 붙들었다 놓는 문과, 끝내 재개되지 않고 취소를 무시하는 모드를 가진다.
actor LoginScriptedCredentials: LoginCredentialReading {
    private var existsScript: [String: [LoginSlotPresence]]
    private var readScript: [String: [LoginCredentialRead]]
    private var holdNextReads: Set<String> = []
    private var held: [CheckedContinuation<LoginCredentialRead, Never>] = []
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    private var onRead: (@Sendable (String) -> Void)?

    private(set) var existsCalls: [String] = []
    private(set) var readCalls: [String] = []
    private(set) var inFlight = 0
    private(set) var maxInFlight = 0
    private(set) var accounts: Set<String> = []

    init(exists: [String: [LoginSlotPresence]] = [:], reads: [String: [LoginCredentialRead]] = [:]) {
        existsScript = exists
        readScript = reads
    }

    var callCount: Int { existsCalls.count + readCalls.count }
    var heldCount: Int { held.count }

    func setOnRead(_ hook: @escaping @Sendable (String) -> Void) {
        onRead = hook
    }

    /// 다음 읽기를 붙든다. 붙들린 읽기는 취소를 무시하고 `release` 전에는 돌아오지 않는다.
    func holdNextRead(of service: String) {
        holdNextReads.insert(service)
    }

    /// 읽기 하나가 붙들릴 때까지 기다린다.
    func waitUntilHeld() async {
        if !held.isEmpty { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }

    /// 붙든 읽기를 모두 `result` 로 놓는다. 시험은 돌아가기 전에 이것을 부른다.
    func release(with result: LoginCredentialRead) {
        let pending = held
        held = []
        for continuation in pending { continuation.resume(returning: result) }
    }

    func exists(_ slot: KeychainSlot) async -> LoginSlotPresence {
        existsCalls.append(slot.service)
        accounts.insert(slot.account)
        enter()
        defer { leave() }
        return pop(&existsScript, slot.service) ?? .absent
    }

    func read(_ slot: KeychainSlot) async -> LoginCredentialRead {
        readCalls.append(slot.service)
        accounts.insert(slot.account)
        enter()
        defer { leave() }
        onRead?(slot.service)
        if holdNextReads.remove(slot.service) != nil {
            return await withCheckedContinuation { continuation in
                held.append(continuation)
                let waiters = heldWaiters
                heldWaiters = []
                for waiter in waiters { waiter.resume() }
            }
        }
        return pop(&readScript, slot.service) ?? .entryMissing
    }

    private func enter() {
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
    }

    private func leave() {
        inFlight -= 1
    }

    private func pop<T>(_ scripts: inout [String: [T]], _ key: String) -> T? {
        guard var script = scripts[key], let first = script.first else { return nil }
        if script.count > 1 {
            script.removeFirst()
            scripts[key] = script
        }
        return first
    }
}

/// 어댑터 시험 전용 전체 keychain 저장소. 쓰기·잠금 탐침·holder 조회는 덫이고, 슬롯마다 read·entryExists
/// 의 오류 각본이 있으면 감싼 인메모리 저장소에 닿지 않고 그 오류를 던진다.
actor LoginTrapKeychain: KeychainStore {
    private let inner: InMemoryKeychain
    private var readErrors: [String: KeychainError]
    private var existsErrors: [String: KeychainError]
    private(set) var readCount = 0
    private(set) var entryExistsCount = 0
    private(set) var trapCount = 0

    init(seed: [KeychainSlot: Data] = [:], readErrors: [String: KeychainError] = [:],
         existsErrors: [String: KeychainError] = [:]) {
        inner = InMemoryKeychain(seed: seed)
        self.readErrors = readErrors
        self.existsErrors = existsErrors
    }

    var spawnCount: Int {
        get async { await inner.spawnCount }
    }

    func read(_ slot: KeychainSlot) async throws(KeychainError) -> Data {
        readCount += 1
        if let error = readErrors[slot.service] { throw error }
        return try await inner.read(slot)
    }

    func entryExists(_ slot: KeychainSlot) async throws(KeychainError) -> Bool {
        entryExistsCount += 1
        if let error = existsErrors[slot.service] { throw error }
        return try await inner.entryExists(slot)
    }

    func write(_ blob: Data, to slot: KeychainSlot) async throws(KeychainError) {
        trapCount += 1
        Issue.record("로그인 판정 경로가 keychain 에 쓰려 했다")
        throw .blobRejected(slot: slot)
    }

    func probeLockStatus(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainLockStatus {
        trapCount += 1
        Issue.record("로그인 판정 경로가 잠금 탐침을 불렀다")
        throw .entryMissing(slot: slot)
    }

    func containingKeychain(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainRef {
        trapCount += 1
        Issue.record("로그인 판정 경로가 holder 조회를 불렀다")
        throw .entryMissing(slot: slot)
    }
}

/// 슬롯마다 ACL 사전 검사 결과를 내는 대역. 어댑터 시험 전용이다.
final class LoginScriptedAccess: LoginCredentialAccessChecking {
    private let verdicts: [String: LoginAccessVerdict]
    private let calls = OSAllocatedUnfairLock<Int>(initialState: 0)

    init(_ verdicts: [String: LoginAccessVerdict] = [:]) {
        self.verdicts = verdicts
    }

    var checkCount: Int { calls.withLock { $0 } }

    func check(_ slot: KeychainSlot) -> LoginAccessVerdict {
        calls.withLock { $0 += 1 }
        return verdicts[slot.service] ?? .readable
    }
}

/// 디렉터리마다 평문 저장소 존재를 내는 대역. 없는 디렉터리는 false.
final class LoginScriptedPlaintext: LoginPlaintextStorePresence {
    private let answers: [String: Bool?]
    private let calls = OSAllocatedUnfairLock<Int>(initialState: 0)

    init(_ answers: [String: Bool?] = [:]) {
        self.answers = answers
    }

    var callCount: Int { calls.withLock { $0 } }

    func isPresent(forConfigDir configDir: String) -> Bool? {
        calls.withLock { $0 += 1 }
        guard let answer = answers[configDir] else { return false }
        return answer
    }
}

/// 받은 카나리 토큰마다 각본대로 답하는 원격 대역. 기록에는 어느 카나리였는지와 송신 시각만 남긴다.
actor LoginScriptedRemote: LoginRemoteProbe {
    struct Call: Sendable {
        let canary: Int?
        let at: Date
    }

    private let tokens: [LoginBearerToken]
    private var scripts: [[LoginRemoteResult]]
    private let clock: LoginTestClock
    private var hanging = false
    private var onProbe: (@Sendable (Int?) -> Void)?
    private(set) var calls: [Call] = []
    private(set) var inFlight = 0
    private(set) var maxInFlight = 0

    /// `answers` 의 i 번째 토큰을 받으면 i 번째 각본을 앞에서부터 낸다. 각본 끝은 되풀이한다.
    init(clock: LoginTestClock, answers: [(LoginBearerToken, [LoginRemoteResult])]) {
        self.clock = clock
        tokens = answers.map(\.0)
        scripts = answers.map(\.1)
    }

    func hangAll() { hanging = true }

    func setOnProbe(_ hook: @escaping @Sendable (Int?) -> Void) { onProbe = hook }

    func probe(_ bearer: LoginBearerToken) async -> LoginRemoteResult {
        let canary = tokens.firstIndex { $0.isSameCredential(as: bearer) }
        calls.append(Call(canary: canary, at: clock.now()))
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        defer { inFlight -= 1 }
        onProbe?(canary)
        if hanging {
            // 취소될 때까지 돌아오지 않는다.
            let gate = LoginHangGate()
            return await withTaskCancellationHandler {
                await gate.wait()
                return .cancelled
            } onCancel: {
                gate.open()
            }
        }
        await Task.yield()
        guard let canary, let first = scripts[canary].first else {
            return .unavailable(status: 599)
        }
        if scripts[canary].count > 1 { scripts[canary].removeFirst() }
        return first
    }
}

/// 한 번 열리면 기다리는 쪽을 모두 놓는 문.
final class LoginHangGate: Sendable {
    private struct State {
        var open = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())

    func open() {
        let waiters: [CheckedContinuation<Void, Never>] = state.withLock { s in
            s.open = true
            let pending = s.waiters
            s.waiters = []
            return pending
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { s -> Bool in
                if s.open { return true }
                s.waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

// MARK: - 픽스처

enum LoginFixtures {
    static let userName = "lh-fixture-user"
    static let profileScopes = ["user:inference", "user:profile"]

    static func directory(_ name: String) -> String {
        "/nonexistent/lh-fixture/" + name
    }

    static func subject(_ name: String, id: String? = nil) -> LoginSubject {
        LoginSubject(id: id ?? name, configDir: directory(name))
    }

    static func service(_ name: String) -> String {
        guard case .service(let service) = LoginSlotNaming.service(forConfigDir: directory(name)) else {
            preconditionFailure("합성 경로는 언제나 슬롯을 유도한다")
        }
        return service
    }

    static func slot(_ name: String) -> KeychainSlot {
        KeychainSlot(service: service(name), account: userName)
    }

    /// 카나리 액세스 토큰. `sk-ant-` 와 오류 가림 패턴 어느 것에도 맞지 않는다.
    static func accessCanary(_ index: Int) -> String {
        "LHCANARYACCESS\(index)QZXWVUTSRQPONM"
    }

    static func refreshCanary(_ index: Int) -> String {
        "LHCANARYREFRESH\(index)MNOPQRSTUVWXZQ"
    }

    static func bearer(_ index: Int) -> LoginBearerToken {
        LoginBearerToken(accessCanary(index))
    }

    static func liveBlob(access: String, refresh: String, expiresAt: Int64,
                         scopes: [String] = profileScopes, refreshTokenExpiresAt: Int64? = nil) -> Data {
        let scopeList = scopes.map { "\"\($0)\"" }.joined(separator: ",")
        var fields = "\"accessToken\":\"\(access)\",\"refreshToken\":\"\(refresh)\",\"expiresAt\":\(expiresAt),"
            + "\"scopes\":[\(scopeList)]"
        if let refreshTokenExpiresAt { fields += ",\"refreshTokenExpiresAt\":\(refreshTokenExpiresAt)" }
        return Data("{\"claudeAiOauth\":{\(fields)},\"organizationUuid\":\"LHCANARYORG0000\"}".utf8)
    }

    static func live(_ index: Int, expiresAt: Int64, scopes: [String] = profileScopes) -> LoginCredentialRead {
        .blob(liveBlob(access: accessCanary(index), refresh: refreshCanary(index), expiresAt: expiresAt,
                       scopes: scopes))
    }

    static let deadBlob = Data("{\"claudeAiOauth\":{\"accessToken\":\"\",\"refreshToken\":\"\",\"expiresAt\":0,\"scopes\":[]}}".utf8)
}

/// 시험 판정기 한 벌.
struct LoginJudgeRig {
    let clock: LoginTestClock
    let credentials: LoginScriptedCredentials
    let plaintext: LoginScriptedPlaintext
    let remote: LoginScriptedRemote
    let arming: LoginTestDeadlineArming
    let sleeper: LoginTestSleeper
    let relay: LoginKeychainRelay
    let judge: LoginJudge

    init(clock: LoginTestClock = LoginTestClock(),
         credentials: LoginScriptedCredentials = LoginScriptedCredentials(),
         plaintext: LoginScriptedPlaintext = LoginScriptedPlaintext(),
         remote: LoginScriptedRemote? = nil,
         relay: LoginKeychainRelay? = nil,
         failingSleep: Bool = false,
         onSleep: (@Sendable () async -> Void)? = nil,
         policy: LoginJudgePolicy = LoginJudgePolicy(remoteCheckAllowed: { true })!) {
        self.clock = clock
        self.credentials = credentials
        self.plaintext = plaintext
        let remote = remote ?? LoginScriptedRemote(clock: clock, answers: [])
        self.remote = remote
        let arming = LoginTestDeadlineArming()
        self.arming = arming
        let sleeper = LoginTestSleeper(clock: clock, failing: failingSleep, onSleep: onSleep)
        self.sleeper = sleeper
        let relay = relay ?? LoginKeychainRelay(reader: credentials)
        self.relay = relay
        judge = LoginJudge(keychain: relay, plaintext: plaintext, remote: remote,
                           account: LoginKeychainAccount(environmentUser: LoginFixtures.userName,
                                                         systemUserName: nil),
                           now: { clock.now() }, sleep: { try await sleeper.sleep($0) },
                           deadlineArming: arming, policy: policy)
    }
}

func loginRequest(_ name: String, depth: LoginProbeDepth = .remote, previous: LoginCarry? = nil,
                  id: String? = nil) -> LoginRequest {
    LoginRequest(subject: LoginFixtures.subject(name, id: id), depth: depth, previous: previous)
}
