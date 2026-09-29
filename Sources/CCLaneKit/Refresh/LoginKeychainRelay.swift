import Dispatch
import Foundation
import os

// 판정기의 모든 keychain 호출이 지나는 릴레이와, 판정 호출 하나의 마감.
//
// keychain 계층의 호출에는 취소 처리기가 없어서, 구조적 경쟁(작업 그룹 + 취소)으로는 멈춘 호출
// 위에서 마감에 돌아오지 못한다. 그래서 호출 하나를 detached 작업에서 돌리고, 단일 재개 릴레이로
// 그 결과와 마감을 경주시킨다. 마감이 이기면 호출을 기다리지 않고 버린다. 버린 작업은 계속 돌고,
// 돌아올 때까지 릴레이는 쐐기 상태다.
//
// 릴레이는 대기열을 두지 않는다. 다른 판정 호출의 살아 있는 keychain 호출을 기다리면 제 마감을
// 넘길 수 있으므로, 점유·쐐기 상태를 만난 단계는 호출을 시작하지 않고 거부를 받는다.

protocol LoginDeadlineArming: Sendable {
    func arm(after: Duration, _ fire: @escaping @Sendable () -> Void) -> any LoginDeadlineDisarming
}

protocol LoginDeadlineDisarming: Sendable {
    func disarm()
}

/// 프로덕션 마감 무장. 협력 스레드풀이 멈춘 keychain 호출로 포화돼도 제 시각에 울리도록 자기 직렬
/// 큐 위의 DispatchSource 타이머를 쓴다.
struct LoginDispatchDeadlineArming: LoginDeadlineArming {
    private let queue = DispatchQueue(label: "cc-lane.login-judge.deadline")

    init() {}

    func arm(after: Duration, _ fire: @escaping @Sendable () -> Void) -> any LoginDeadlineDisarming {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + max(0, loginInterval(after)))
        source.setEventHandler(handler: fire)
        source.resume()
        return LoginDispatchDisarming(source: source)
    }
}

/// 타이머 소스의 취소는 어느 스레드에서 불러도 안전하다.
private final class LoginDispatchDisarming: LoginDeadlineDisarming, @unchecked Sendable {
    private let source: any DispatchSourceTimer

    init(source: any DispatchSourceTimer) {
        self.source = source
    }

    func disarm() {
        source.cancel()
    }
}

/// 판정 호출 하나에 속하는 마감. 울리면 그 호출의 진행 중 대기를 모두 정산한다. 다른 호출의 대기에는
/// 닿지 않으므로, 일찍 돌아온 호출의 마감이 뒤늦게 울려도 다음 호출을 포기시키지 않는다.
final class LoginBatchDeadline: Sendable {
    private struct State: Sendable {
        var fired = false
        var nextHook = 0
        var hooks: [Int: @Sendable () -> Void] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {}

    var hasFired: Bool {
        state.withLock { $0.fired }
    }

    func fire() {
        let hooks: [@Sendable () -> Void] = state.withLock { s in
            if s.fired { return [] }
            s.fired = true
            let pending = Array(s.hooks.values)
            s.hooks = [:]
            return pending
        }
        for hook in hooks { hook() }
    }

    /// 이미 울렸으면 nil 이고 훅은 등록되지 않는다.
    fileprivate func register(_ hook: @escaping @Sendable () -> Void) -> Int? {
        state.withLock { s in
            if s.fired { return nil }
            s.nextHook += 1
            s.hooks[s.nextHook] = hook
            return s.nextHook
        }
    }

    fileprivate func unregister(_ id: Int) {
        _ = state.withLock { $0.hooks.removeValue(forKey: id) }
    }

    /// 원격 창의 호출 하나를 마감과 경주시킨다. 마감이나 호출자 취소가 이기면 값 없이 돌아오고 작업을
    /// 취소한다. keychain 호출과 달리 네트워크 작업은 취소를 따른다. 작업이 송신 시각을 적었으면
    /// 결과가 버려져도 그 시각은 돌려준다.
    func race<T: Sendable>(_ operation: @escaping @Sendable (LoginSendMark) async -> T)
        async -> (value: T?, sentAt: Date?) {
        let mark = LoginSendMark()
        if hasFired { return (nil, nil) }
        let settlement = LoginSettlement<T>()
        let task = Task.detached {
            settlement.fulfill(await operation(mark))
        }
        let expire: @Sendable () -> Void = {
            if settlement.expire() { task.cancel() }
        }
        guard let hook = register(expire) else {
            expire()
            return (await settlement.wait(), mark.sentAt)
        }
        let value = await withTaskCancellationHandler {
            await settlement.wait()
        } onCancel: {
            expire()
        }
        unregister(hook)
        return (value, mark.sentAt)
    }
}

/// 원격 작업이 실제로 송신한 시각을 적는 자리.
final class LoginSendMark: Sendable {
    private let state = OSAllocatedUnfairLock<Date?>(initialState: nil)

    init() {}

    func record(_ date: Date) {
        state.withLock { $0 = date }
    }

    var sentAt: Date? {
        state.withLock { $0 }
    }
}

/// 릴레이 호출의 결과.
enum LoginRelayOutcome<T: Sendable>: Sendable {
    case value(T)
    /// 다른 호출이 진행 중이거나 버린 호출이 아직 돌아오지 않았다. 호출을 시작하지 않았다.
    case refused(since: Date)
    /// 이 판정 호출의 마감이 울려 호출을 버렸거나 시작하지 않았다.
    case abandoned
}

final class LoginKeychainRelay: Sendable {
    private enum Phase: Sendable {
        case idle
        case busy(since: Date, call: UInt64)
        case wedged(since: Date, call: UInt64)
    }

    private struct State: Sendable {
        var phase: Phase = .idle
        var lastCall: UInt64 = 0
    }

    private enum Claim {
        case granted(UInt64)
        case refused(Date)
    }

    private let reader: any LoginCredentialReading
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(reader: any LoginCredentialReading) {
        self.reader = reader
    }

    /// 진행 중이거나 버린 호출이 시작된 시각. 비어 있으면 nil.
    var occupiedSince: Date? {
        state.withLock { s in
            switch s.phase {
            case .idle: return nil
            case .busy(let since, _), .wedged(let since, _): return since
            }
        }
    }

    /// `operation` 을 detached 작업에서 돌리고 결과와 `deadline` 을 경주시킨다. `startedAt` 은 판정기의
    /// 주입 시계로 잰 시작 시각이며 쐐기 판정의 `since` 가 된다.
    func run<T: Sendable>(startedAt: Date, deadline: LoginBatchDeadline,
                          _ operation: @escaping @Sendable (any LoginCredentialReading) async -> T)
        async -> LoginRelayOutcome<T> {
        if deadline.hasFired { return .abandoned }
        let claim: Claim = state.withLock { s in
            switch s.phase {
            case .idle:
                s.lastCall += 1
                s.phase = .busy(since: startedAt, call: s.lastCall)
                return .granted(s.lastCall)
            case .busy(let since, _), .wedged(let since, _):
                return .refused(since)
            }
        }
        let call: UInt64
        switch claim {
        case .refused(let since):
            return .refused(since: since)
        case .granted(let granted):
            call = granted
        }

        let settlement = LoginSettlement<T>()
        let reader = self.reader
        Task.detached { [self] in
            let value = await operation(reader)
            // 완료 훅: 결과가 무엇이든 점유·쐐기 표시를 지운다. 정산보다 먼저 지워야, 결과를 받은
            // 판정 호출의 다음 keychain 단계가 자기 자신의 점유를 만나지 않는다.
            self.release(call)
            // 늦게 도착한 값은 정산이 버리고 어디에도 남지 않는다.
            settlement.fulfill(value)
        }
        let expire: @Sendable () -> Void = { [self] in
            if settlement.expire() { self.markWedged(call) }
        }
        guard let hook = deadline.register(expire) else {
            expire()
            return await settlement.wait().map { .value($0) } ?? .abandoned
        }
        let result = await settlement.wait()
        deadline.unregister(hook)
        return result.map { .value($0) } ?? .abandoned
    }

    private func release(_ call: UInt64) {
        state.withLock { s in
            switch s.phase {
            case .busy(_, let current), .wedged(_, let current):
                if current == call { s.phase = .idle }
            case .idle:
                break
            }
        }
    }

    private func markWedged(_ call: UInt64) {
        state.withLock { s in
            if case .busy(let since, let current) = s.phase, current == call {
                s.phase = .wedged(since: since, call: call)
            }
        }
    }
}

/// 생산자 둘(작업 완료·마감) 중 먼저 온 쪽만 이기는 단일 재개 릴레이. 연속은 락 밖에서 승자만
/// 재개하고 같은 임계 구역에서 치우므로 두 번 재개될 수 없다. 대기는 취소에 응하지 않는다.
private final class LoginSettlement<T: Sendable>: Sendable {
    private struct State: @unchecked Sendable {
        var isSettled = false
        var value: T?
        var waiter: CheckedContinuation<T?, Never>?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    @discardableResult
    func fulfill(_ value: T) -> Bool { settle(value) }

    @discardableResult
    func expire() -> Bool { settle(nil) }

    private func settle(_ value: T?) -> Bool {
        let outcome: (won: Bool, waiter: CheckedContinuation<T?, Never>?) = state.withLock { s in
            if s.isSettled { return (false, nil) }
            s.isSettled = true
            guard let waiting = s.waiter else {
                s.value = value
                return (true, nil)
            }
            s.waiter = nil
            return (true, waiting)
        }
        outcome.waiter?.resume(returning: value)
        return outcome.won
    }

    func wait() async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let settled: T?? = state.withLock { s in
                if s.isSettled {
                    let value = s.value
                    s.value = nil
                    return .some(value)
                }
                s.waiter = continuation
                return nil
            }
            if let settled { continuation.resume(returning: settled) }
        }
    }
}
