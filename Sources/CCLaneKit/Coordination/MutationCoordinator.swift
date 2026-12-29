import Darwin
import Foundation
import os

/// submit이 반환하는 핸들. outcome은 continuation 기반으로 non-blocking await한다.
package struct MutationHandle: Sendable {
    package let id: UUID
    private let box: OutcomeBox

    init(id: UUID, box: OutcomeBox) {
        self.id = id
        self.box = box
    }

    /// 이 요청의 종단 결과. **축약된 요청은 대상 변형의 결과를 그대로 받는다** — 축약 술어가
    /// intent·precondition 동일성이므로 대상의 결과가 곧 이 요청이 원한 결과다. 따라서 이 값은
    /// 대상이 종단할 때까지 해소되지 않으며, 대상이 실패하면 같은 fault·같은 exit code가 나온다.
    package var outcome: MutationOutcome {
        get async { await box.value() }
    }
}

/// MutationHandle의 결과 전달 상자. 프로듀서 1(코디네이터)·컨슈머 N(await) 안전.
///
/// 해소된 값을 계속 들고 있으므로 **이미 끝난 변형의 상자를 뒤늦게 await해도 즉시 반환한다** —
/// 축약 체이닝이 대상의 완료 시점과 무관하게 성립하는 근거가 이 성질이다.
final class OutcomeBox: Sendable {
    private struct Waiting {
        var resolved: MutationOutcome?
        var waiters: [CheckedContinuation<MutationOutcome, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: Waiting())

    func fulfill(_ outcome: MutationOutcome) {
        let pending: [CheckedContinuation<MutationOutcome, Never>] = state.withLock { s in
            if s.resolved != nil { return [] }
            s.resolved = outcome
            let waiting = s.waiters
            s.waiters = []
            return waiting
        }
        for waiter in pending { waiter.resume(returning: outcome) }
    }

    func value() async -> MutationOutcome {
        await withCheckedContinuation { continuation in
            let settled: MutationOutcome? = state.withLock { s in
                if let outcome = s.resolved { return outcome }
                s.waiters.append(continuation)
                return nil
            }
            if let settled { continuation.resume(returning: settled) }
        }
    }
}

/// 레인 락을 쥔 쪽이 자기를 밝히는 값. 모르는 칸은 빈 문자열로 둔다.
package struct LaneLockHolder: Sendable, Equatable {
    package let slug: String
    package let lane: String
    package let actor: String
    package let startedAt: Date
    package let pid: pid_t

    package init(slug: String, lane: String, actor: String, startedAt: Date, pid: pid_t) {
        self.slug = slug
        self.lane = lane
        self.actor = actor
        self.startedAt = startedAt
        self.pid = pid
    }
}

/// 레인 락 옆의 홀더 사이드카. 락을 쥐는 쪽은 변형 코디네이터든 수집기든 모두 이 한 형식으로 쓴다.
///
/// **쓰기와 지우기는 락을 쥔 동안에만 한다** — 쥐지 않고 지우면 다른 보유자의 것을 지운다.
/// 관측을 돕는 기록일 뿐이라 쓰기 실패는 변형도 갱신도 막지 않는다.
package struct LaneLockHolderSidecar: Sendable {
    private let url: URL

    package init(vaultDirectory: URL) {
        url = vaultDirectory.appendingPathComponent("cc-lane.lock.holder")
    }

    package func write(_ holder: LaneLockHolder, with writer: any AtomicFileWriting) {
        let fields: [String: AuditValue] = [
            "slug": .string(holder.slug),
            "lane": .string(holder.lane),
            "actor": .string(holder.actor),
            "startedAt": .string(Self.iso(holder.startedAt)),
            "pid": .int(Int(holder.pid)),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(fields) else { return }
        try? writer.writeAtomic(data, to: url)
    }

    package func clear() {
        try? FileManager.default.removeItem(at: url)
    }

    /// 경합 관측값을 읽는다. **읽히지 않으면 값을 지어내지 않고 nil을 돌려준다** — 추정한 pid·시각은
    /// 실재하는 형태를 갖고 있어 하류에서 관측값과 구별되지 않는다.
    package func read(waitedFor: Duration) -> LaneLockContention? {
        let read: Data?
        do { read = try StoreIO.readData(at: url) } catch { return nil }
        guard let data = read else { return nil }
        guard let holder = try? JSONDecoder().decode([String: AuditValue].self, from: data) else { return nil }
        guard case .int(let pid)? = holder["pid"] else { return nil }
        guard case .string(let started)? = holder["startedAt"],
              let heldSince = Self.makeISOFormatter().date(from: started) else { return nil }
        return LaneLockContention(holderPid: pid_t(pid), heldSince: heldSince, waitedFor: waitedFor)
    }

    static func iso(_ date: Date) -> String {
        makeISOFormatter().string(from: date)
    }

    /// `ISO8601DateFormatter`는 `Sendable`이 아니므로 공유 인스턴스를 두지 않는다. 사이드카
    /// 쓰기·읽기는 락을 쥘 때마다 한 번씩이라 재생성 비용이 문제되는 자리가 아니다.
    private static func makeISOFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }
}

/// 단일 직렬 실행자 액터. 정확히 하나의 LaneLock을 소유해 모든 forward 변형·롤백·리프레시가 하나의
/// open file description을 통과한다.
///
/// 전용 DispatchSerialQueue 실행자가 덮는 것은 **액터 상태 전이와 코디네이터 자신이 발행하는
/// blocking**(flock)이다. 자격증명 서브프로세스의 blocking은 `BoundChildSpawner`가 전용 스레드로
/// 오프로드하므로 이 실행자도 협력 스레드풀도 덮지 않는다. 동시 blocking을 1로 묶는 것은
/// 실행자가 아니라 아래 in-process 게이트다 — actor isolation은 await 경계를 가로지르는 상호배제를
/// 주지 않기 때문이다.
package actor MutationCoordinator {
    private let laneLock: LaneLock
    private let mechanism: any MutationMechanism
    /// 자격증명 서브프로세스 seam. timeout이 값에 바인딩돼 있어 mechanism은 그것을 공급할 수 없다.
    private let boundSpawner: BoundChildSpawner
    /// 유기 시점에 어떤 자식이 in-flight였는지 보고하기 위한 미러(보고 전용, kill 대상 아님).
    private let childTracker: ChildProcessTracker
    private let audit: any AuditLogWriting
    private let sidecarWriter: any AtomicFileWriting
    private let config: CoordinatorConfig
    private let now: @Sendable () -> Date
    private let vaultDirectory: URL
    /// 차용 배선. 없으면 차용 의도는 적용 전에 거부되고 배제 검사도 돌지 않는다.
    private let borrow: BorrowWiring?
    private let _clock = MutationClock()

    private let queue = DispatchSerialQueue(label: "cc-lane.coordinator")
    package nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// 데드라인 타이머의 기본 큐. **타입 단위 1개이고 직렬이다.**
    ///
    /// 이 큐의 이벤트 핸들러는 절대 blocking하지 않는다 — 타입 단위 공유 직렬 큐이므로 핸들러가
    /// 블록하면 다른 코디네이터 인스턴스의 데드라인까지 함께 지연된다. 핸들러가 하는 일은
    /// 락 갱신 두 번뿐이며 어떤 blocking도 발행하지 않는다.
    private static let defaultDeadlineQueue = DispatchQueue(label: "cc-lane.coordinator.deadline")

    /// 이 인스턴스의 데드라인 타이머가 도는 큐. 앱 경로는 `defaultDeadlineQueue`를 쓴다.
    /// 시험은 자기 직렬 큐를 넘겨 그 큐를 막으면 타이머 핸들러가 예정 시각보다 늦게 도는 조건을
    /// 호스트 부하 없이 만들 수 있다.
    private let deadlineQueue: DispatchQueue

    /// 데드라인 발화 **시점의** 사실을 담는 증인. 라이브 tracker를 유기 이후에 읽으면 그 사이
    /// 늦게 끝난 스텝이 미러를 비워 "자식 없음"으로 보고된다.
    private struct DeadlineWitness: Sendable {
        var operationStarted = false
        var inFlightPids: [pid_t] = []
    }
    private let deadlineWitness = OSAllocatedUnfairLock(initialState: DeadlineWitness())

    /// 직전 변형이 자식 수확 불가로 락을 의도적으로 보유 중이면 세팅. 이후 변형은 즉시
    /// .lockHeldByStuckHolder로 거부된다.
    ///
    /// **종단이다 — 한 번 세팅되면 nil로 돌아가지 않는다.** 유기된 오퍼레이션이 아직 자식을 쥔 채
    /// 실행 중일 수 있으므로 in-process 해제 경로를 두지 않으며, 회복은 프로세스 종료로만 일어난다
    /// (커널이 flock을 해제한다). 게이트 봉인이 이 종단성 위에 서 있다.
    ///
    /// 감사 이벤트의 `step_started == false`를 **봉인 해제 허가로 취급해서는 안 된다** — 유기된
    /// 태스크는 뒤늦게 시작해 변형을 수행할 수 있다. "아직 아무 일도 없었으니 풀어도 된다"는
    /// 최적화가 곧 single-writer 붕괴의 재구성이다.
    private var stuckHolder: StuckHolderReport?
    /// 디바운스 원장(메뉴바 submit 한정).
    private var debounceTable: [CoalescingKey: DebounceEntry] = [:]
    /// 이미 경고로 보고한 감사 유실 누적치. 같은 유실을 변형마다 반복 경고하지 않는다.
    private var reportedDroppedAppends = 0

    private static let logger = Logger(subsystem: "cc-lane", category: "coordinator")

    // MARK: - in-process 큐잉 게이트
    //
    // 액터 격리는 `await`를 가로지르는 상호배제를 주지 않고, flock은 같은 open file description
    // 재취득에서 rc=0 no-op이다. 따라서 변형 **라이프사이클 전체**를 감싸는 비재진입 async 게이트가
    // 필요하다 — 이것이 in-process 배제의 유일한 원천이며 레인 락은 cross-process 전용이다.
    //
    // 비-async 락은 불가하다(반증됨): NSLock·os_unfair_lock은 `noasync`라 `await`를 가로질러
    // 보유하면 컴파일되지 않고, 비-async 래퍼로 우회하면 코디네이터의 단일 DispatchSerialQueue가
    // 보유자와 재진입자를 같은 스레드에 올려 즉시 하드 교착한다. 미래의 "정리"가 게이트를 다시
    // 락으로 되돌리지 않도록 이 사실을 여기 남긴다.

    /// 현재 게이트 소유자. 봉인 시에는 wedge된 변형 id에 고정된다.
    private var gateHolder: UUID?
    /// FIFO 대기열. 병합 술어가 요청을 읽어야 하므로 요청을 함께 보유한다.
    private var gateWaiters: [GateWaiter] = []

    private struct GateWaiter {
        let id: UUID
        let request: MutationRequest
        let box: OutcomeBox
        let continuation: CheckedContinuation<GateAdmission, Never>
    }

    /// 파킹 continuation의 페이로드. 축약은 파킹 **이전에만** 일어나므로 여기 들어가지 않는다.
    private enum GateAdmission: Sendable {
        case admitted
        case refusedStuckHolder
    }

    private enum GateOutcome {
        case admitted
        case refusedStuckHolder
        /// 대상의 결과 상자. 축약된 요청은 이 상자가 해소하는 값을 그대로 자기 결과로 삼는다.
        case coalesced(into: OutcomeBox)
    }

    private struct DebounceEntry {
        let id: UUID
        let at: Date
        let intent: MutationIntent
        let precondition: MutationPrecondition
        let box: OutcomeBox
    }

    /// 변형의 종단 처리 분류. 케이스마다 종단 동작이 다르다.
    private enum Disposition {
        /// 락을 보유한 정상 경로.
        case completed
        /// 게이트는 보유했으나 락 취득에 실패한 경로.
        case abortedBeforeLock
        /// 게이트를 한 번도 소유하지 못한 경로(봉인 상태의 거부).
        case refusedAtGate
        /// 자식 수확 불가로 락을 의도적으로 보유하는 stuck 종단.
        case lockRetained
    }

    private struct Step {
        let outcome: MutationOutcome
        let disposition: Disposition
        init(_ outcome: MutationOutcome, _ disposition: Disposition = .completed) {
            self.outcome = outcome
            self.disposition = disposition
        }
    }

    /// vaultDirectory는 holder 사이드카(cc-lane.lock.holder) 경로를 도출하는 데 쓴다.
    ///
    /// `now`는 데드라인 산술의 시계다. 원점은 실시계와 달라도 되지만 **실시간과 같은 속도로
    /// 흘러야 한다** — 데드라인 타이머는 이 시계로 잰 남은 시간을 실시간으로 기다리므로, 멈춘
    /// 시계를 넣으면 스텝마다 남은 시간이 다시 전액이 되어 변형 단위 데드라인이 스텝 단위로
    /// 퇴화한다.
    package init(vaultDirectory: URL,
                 laneLock: LaneLock,
                 mechanism: any MutationMechanism,
                 childSpawner: any ChildProcessSpawning,
                 audit: any AuditLogWriting,
                 sidecarWriter: any AtomicFileWriting,
                 config: CoordinatorConfig = .init(),
                 now: @escaping @Sendable () -> Date = Date.init,
                 borrow: BorrowWiring? = nil) {
        self.init(vaultDirectory: vaultDirectory,
                  laneLock: laneLock,
                  mechanism: mechanism,
                  childSpawner: childSpawner,
                  audit: audit,
                  sidecarWriter: sidecarWriter,
                  config: config,
                  now: now,
                  borrow: borrow,
                  deadlineQueue: Self.defaultDeadlineQueue)
    }

    /// 데드라인 타이머 큐를 고르는 초기화 경로. `@testable import`로만 닿는다.
    init(vaultDirectory: URL,
         laneLock: LaneLock,
         mechanism: any MutationMechanism,
         childSpawner: any ChildProcessSpawning,
         audit: any AuditLogWriting,
         sidecarWriter: any AtomicFileWriting,
         config: CoordinatorConfig,
         now: @escaping @Sendable () -> Date,
         borrow: BorrowWiring?,
         deadlineQueue: DispatchQueue) {
        self.deadlineQueue = deadlineQueue
        self.vaultDirectory = vaultDirectory
        self.borrow = borrow
        self.laneLock = laneLock
        self.mechanism = mechanism
        let tracker = ChildProcessTracker()
        self.childTracker = tracker
        self.boundSpawner = BoundChildSpawner(spawner: childSpawner,
                                              timeout: config.securitySpawnTimeout,
                                              tracker: tracker)
        self.audit = audit
        self.sidecarWriter = sidecarWriter
        self.config = config
        self.now = now
    }

    // MARK: - 진입점

    /// 앱 진입: enqueue, 즉시 반환. nonisolated ⇒ 호출자가 락 취득에 절대 suspend 안 됨.
    @discardableResult
    package nonisolated func submit(_ request: MutationRequest) -> MutationHandle {
        let id = UUID()
        let box = OutcomeBox()
        if #available(macOS 15, *) {
            // 변형 태스크를 **코디네이터 큐 위에서** 만든다. 격리된 문맥에서 만든 태스크는 첫 조각이
            // 이 큐로 곧장 enqueue되어 협력 풀을 거치지 않는다 — 풀이 포화돼도 변형 시작이 밀리지
            // 않는다. 큐 블록 안에서 격리를 단언하려면 런타임의 `checkIsolated`가 필요해 macOS 15부터다.
            //
            // 변형 태스크는 스텝 실행기를 선호한다. 게이트 파킹·디바운스·축약은 continuation으로
            // 기다리는데, 실행기 선호가 없는 태스크의 continuation 재개는 코디네이터 격리와 무관하게
            // 먼저 협력 풀로 enqueue된다 — 풀이 포화되면 앞 변형이 hand-off를 마쳐도 파킹된 변형이
            // 풀이 풀릴 때까지 깨어나지 못한다. 선호가 있으면 재개가 그 실행기로 곧장 가서 코디네이터
            // 큐로 넘어간다. `Task(executorPreference:)`로 띄우지 않는 이유는 그 태스크가 코디네이터
            // 격리를 물려받지 못해 첫 조각이 다른 큐에서 시작하고, 제출 순서가 큐 도착 순서로 보장되지
            // 않기 때문이다.
            queue.async {
                _ = self.assumeIsolated { coordinator in
                    Task {
                        // 격리된 매개변수를 캡처해야 태스크가 코디네이터 격리를 물려받는다.
                        _ = coordinator
                        await withTaskExecutorPreference(StepExecutor()) {
                            let outcome = await coordinator.run(request, id: id, box: box, allowDebounce: true)
                            box.fulfill(outcome)
                        }
                    }
                }
            }
        } else {
            // macOS 14 런타임에서는 변형 태스크의 첫 조각과 스텝 태스크가 협력 풀을 거친다.
            // 이 경로는 CI가 돌지 않는다.
            Task.detached { [self] in
                let outcome = await run(request, id: id, box: box, allowDebounce: true)
                box.fulfill(outcome)
            }
        }
        return MutationHandle(id: id, box: box)
    }

    /// CLI 진입: 취득까지 대기 후 실행. 같은 직렬 execute. 디바운스 우회.
    package func runBlocking(_ request: MutationRequest) async -> MutationOutcome {
        // 상자를 만들어 주는 이유는 이 요청이 축약의 **대상**이 될 수 있기 때문이다. 축약 술어에서
        // actor는 제외되므로 같은 스왑을 앱이 뒤이어 요청하면 이 요청으로 병합된다.
        let box = OutcomeBox()
        let outcome = await run(request, id: UUID(), box: box, allowDebounce: false)
        box.fulfill(outcome)
        return outcome
    }

    /// out-of-actor 타임스탬프 미러. watchdog·종료 경로가 non-blocking으로 읽는다.
    package nonisolated var clock: MutationClock { _clock }

    // MARK: - 디바운스 + 디스패치

    private func run(_ request: MutationRequest, id: UUID, box: OutcomeBox, allowDebounce: Bool) async -> MutationOutcome {
        if allowDebounce {
            let t = now()
            pruneDebounceTable(asOf: t)
            // 히트 조건은 키 동일성만으로는 부족하다 — CoalescingKey는 rebind/rollback에서 대상을
            // 담지 않으므로, 키만 비교하면 레인 A를 B로 바꾸는 요청과 C로 바꾸는 요청이 같은 키가
            // 되어 사용자의 최신 의도가 exit 0으로 조용히 사라진다.
            if let prior = debounceTable[request.coalescingKey],
               t.timeIntervalSince(prior.at) < config.debounceWindow.asTimeInterval,
               prior.intent == request.intent,
               prior.precondition == request.precondition {
                return await prior.box.value()
            }
            debounceTable[request.coalescingKey] = DebounceEntry(
                id: id, at: t, intent: request.intent, precondition: request.precondition, box: box)
        }
        return await execute(request, id: id, box: box, allowDebounce: allowDebounce)
    }

    /// 만료 항목 정리. 장기 데몬에서 서로 다른 refresh(slug:) 키가 무한 누적되는 것을 막는다.
    private func pruneDebounceTable(asOf t: Date) {
        let window = config.debounceWindow.asTimeInterval
        debounceTable = debounceTable.filter { t.timeIntervalSince($0.value.at) < window }
    }

    // MARK: - 상태 기계

    private func execute(_ request: MutationRequest, id: UUID, box: OutcomeBox, allowDebounce: Bool) async -> MutationOutcome {
        // 게이트 취득은 **디바운스 검사 이후**여야 한다. 앞으로 옮기면 디바운스 조기 반환이
        // hand-off 없이 게이트를 들고 나가 이후 모든 변형이 영구 파킹된다(컴파일 신호 없음).
        switch await acquireGate(request, id: id, box: box, allowDebounce: allowDebounce) {
        case .coalesced(let target):
            // 게이트를 취득하지 않았으므로 Disposition 대상이 아니다.
            return await target.value()
        case .refusedStuckHolder:
            return terminate(Step(.fault(.lockHeldByStuckHolder), .refusedAtGate), owner: id)
        case .admitted:
            break
        }

        // L1 관측성 — 미러는 **락 취득 이전에** 찍는다. 취득 이후에 찍으면 락 대기가 watchdog에
        // 보이지 않아, 다른 프로세스가 락을 붙들고 있는 동안 이 프로세스가 "변형 없음"으로 보고된다.
        let beganAt = now()
        _clock.markStarted(beganAt)
        // P2-4 — 데드라인은 **변형 단위 절대값**이다. 스텝마다 새로 주면 apply→verify→
        // auto-rollback이 각각 전액을 받아 소비자 관점 상한이 세 배가 된다.
        let mutationDeadline = beganAt.addingTimeInterval(config.stuckDeadline.asTimeInterval)

        let acquisition: LaneLockAcquisition
        do {
            acquisition = try laneLock.acquireExclusive(within: config.lockAcquireBudget)
        } catch let error as LockError {
            // 프리미티브 고장이며 경합이 아니다. 하나로 뭉개면 "다른 프로세스가 쥐고 있다"와
            // "flock이 고장났다"가 같은 exit code·같은 문장으로 보고된다.
            audit.append(event: "lane_lock_primitive_failed",
                         actor: request.actor,
                         fields: ["error": .string(String(describing: error))])
            return terminate(Step(.fault(.laneLockUnavailable(error)), .abortedBeforeLock), owner: id)
        } catch {
            return terminate(Step(.fault(.configCorrupt), .abortedBeforeLock), owner: id)
        }

        if acquisition == .timedOut {
            let contention = sidecar.read(waitedFor: config.lockAcquireBudget)
            audit.append(event: "lane_lock_contended",
                         actor: request.actor,
                         fields: ["waited_ms": .int(Int(config.lockAcquireBudget.asTimeInterval * 1000)),
                                  "holder_pid": contention.map { .int(Int($0.holderPid)) } ?? .null])
            return terminate(Step(.fault(.lockHeldByOtherProcess(contention)), .abortedBeforeLock), owner: id)
        }

        let lockedAt = now()
        writeSidecar(request, startedAt: lockedAt)

        // 차용 중 배제. 잠금 아래에서 기록을 읽어야 판독과 변형 사이에 차용이 끼지 않는다. `observe` 와
        // 같은 이유로 데드라인 밖에서 돌므로 크기 상한을 둔 차용 기록 판독 하나만 하고 spawn·flock·발행은
        // 하지 않는다. 거부는 아무것도 쓰지 않은 정상 종단이라 잠금 해제와 hand-off 를 그대로 거친다.
        if let borrow, let refusal = borrow.exclusion.check(request.intent, record: borrow.recordStore.read()) {
            return terminate(Step(.fault(refusal)), owner: id)
        }

        let step: Step
        switch request.intent {
        case .rollback(let lane):
            step = await userRollbackPath(lane: lane, request: request, startedAt: lockedAt, deadline: mutationDeadline)
        case .rebind, .refresh, .migrate:
            step = await forwardPath(request: request, startedAt: lockedAt, deadline: mutationDeadline)
        case .borrow, .unborrow, .reconcileBorrow:
            step = await forwardPath(request: request, startedAt: lockedAt, deadline: mutationDeadline)
        }
        return terminate(step, owner: id)
    }

    /// 의도별 메커니즘. 차용 의도 셋은 차용 배선의 것이고, 배선이 없으면 `nil` 이다.
    ///
    /// 적용·검증·자동 롤백만 이것으로 고른다. 사용자 롤백과 그 검증, 정방향 CAS 의 `observe` 는 리바인드
    /// 계열에만 있으므로 기존 메커니즘을 그대로 쓴다.
    private func mechanism(for intent: MutationIntent) -> (any MutationMechanism)? {
        switch intent {
        case .rebind, .rollback, .refresh, .migrate:
            return mechanism
        case .borrow, .unborrow, .reconcileBorrow:
            return borrow?.mechanism
        }
    }

    private func forwardPath(request: MutationRequest, startedAt: Date, deadline: Date) async -> Step {
        // S1 forward CAS — rebind + .expect일 때만. refresh/.none은 laneless라 observe 미호출.
        // migrate는 대상 slug가 없어 비교할 기대값 자체가 없다.
        if case .rebind(let lane, _) = request.intent, case .expect(let expectSlug, let expectGen) = request.precondition {
            let observation: LaneObservation
            do {
                observation = try mechanism.observe(lane)
            } catch let fault as MutationFault {
                return Step(.fault(fault))
            } catch let error as StoreError {
                return Step(.fault(.store(error)))
            } catch {
                return Step(.fault(.configCorrupt))
            }
            if observation.boundSlug != expectSlug || observation.laneGeneration != expectGen {
                return Step(.droppedPreconditionMismatch(expected: request.precondition, observed: observation))
            }
        }

        // S3 apply(각 spawn은 mechanism이 securitySpawnTimeout으로 감쌈).
        let intent = request.intent
        // 배선 없는 차용 의도는 어떤 메커니즘도 부르지 않고 거부한다 — 리바인드 메커니즘으로 떨어지면
        // 그 메커니즘이 모르는 의도를 받아 타입 없는 오류가 되고, 레인 롤백까지 이어진다.
        guard let mechanism = mechanism(for: intent) else {
            return Step(.fault(.borrowRefused(.wiringAbsent)))
        }
        let applyStep = await withDeadline(until: deadline) { [mechanism, boundSpawner] in
            do { return .value(try await mechanism.apply(intent, spawn: boundSpawner)) }
            catch let fault as MutationFault { return .fault(fault) }
            catch { return .failed(Self.stepFailure(from: error)) }
        }
        switch applyStep {
        case .none:
            return stuckExit(request: request, startedAt: startedAt)
        case .fault(let fault):
            return Step(.fault(fault))
        case .failed(let cause):
            return await forwardFailure(cause: cause, request: request, mechanism: mechanism,
                                        startedAt: startedAt, deadline: deadline, trigger: .applyThrew)
        case .value(let applied):
            // S4 verify.
            let verifyStep = await withDeadline(until: deadline) { [mechanism, boundSpawner] in
                do { try await mechanism.verify(intent, spawn: boundSpawner); return .value(()) }
                catch let fault as MutationFault { return .fault(fault) }
                catch { return .failed(Self.stepFailure(from: error)) }
            }
            switch verifyStep {
            case .none:
                return stuckExit(request: request, startedAt: startedAt)
            case .fault(let fault):
                return Step(.fault(fault))
            case .failed(let cause):
                return await forwardFailure(cause: cause, request: request, mechanism: mechanism,
                                            startedAt: startedAt, deadline: deadline, trigger: .verifyFailed)
            case .value:
                switch applied {
                case .rebound(let binding):  return Step(.applied(binding))
                case .refreshed(let slug):   return Step(.refreshed(slug: slug))
                case .migrated(let binding): return Step(.applied(binding))
                case .borrowTransitioned(let transition): return Step(.borrowTransitioned(transition))
                }
            }
        }
    }

    /// forward apply/verify 실패 복구. rebind·migrate·borrow → auto-rollback(S5), refresh → .refreshFailed(S5′, laneless),
    /// unborrow·reconcileBorrow → .borrowStepFailed(단계 유지).
    ///
    /// `mechanism` 은 실패한 적용·검증을 맡았던 메커니즘이다. 자동 롤백은 그것으로 한다 — 차용 적용의
    /// 실패를 리바인드 메커니즘이 되돌리면 리바인드 백업이 가리키는 엉뚱한 계정으로 레인이 돌아간다.
    private func forwardFailure(cause: StepFailure, request: MutationRequest, mechanism: any MutationMechanism,
                                startedAt: Date, deadline: Date, trigger: RollbackTrigger) async -> Step {
        switch request.intent {
        case .refresh(let slug):
            return Step(.fault(.refreshFailed(slug: slug, cause: cause)))
        case .rebind(let lane, _):
            return await autoRollback(lane: lane, request: request, mechanism: mechanism, startedAt: startedAt,
                                      deadline: deadline, trigger: trigger, cause: cause)
        case .migrate(let lane):
            // 마이그레이션도 레인을 건드리므로 되돌릴 스냅샷이 있다 — rebind와 같은 복구 경로다.
            return await autoRollback(lane: lane, request: request, mechanism: mechanism, startedAt: startedAt,
                                      deadline: deadline, trigger: trigger, cause: cause)
        case .borrow(let lane, _):
            return await autoRollback(lane: lane, request: request, mechanism: mechanism, startedAt: startedAt,
                                      deadline: deadline, trigger: trigger, cause: cause)
        case .unborrow, .reconcileBorrow:
            // 반환·진행은 되돌리지 않는다. 기록이 그 단계에 남아 있고 다음 진행이 거기서 이어 간다.
            return Step(.fault(.borrowStepFailed(.step(cause))))
        case .rollback(let lane):
            return Step(.fault(.rollbackFailedStateUnknown(
                RollbackFailure(lane: lane, stage: "forward", cause: cause))))
        }
    }

    /// S5 auto-rollback(forward 실패 복구). 드리프트 단언 실패는 mechanism.rollback이 .rollbackRefusedLaneDrifted를 던진다.
    ///
    /// `deadline`은 전진 경로의 변형 단위 데드라인이다. 전진 스텝이 그것을 거의 다 쓰고 실패하면
    /// 그대로 물려받은 롤백은 대기 0으로 유기되어, 깨끗하게 되돌릴 수 있었던 실패가 락 유지 종단이
    /// 된다. 그래서 롤백에는 `rollbackBudget`만큼의 잔여를 보장하되, 전진 데드라인 + 그 예산을
    /// 절대 상한으로 둔다 — 상한이 없으면 스텝마다 전액을 새로 주는 형태로 되돌아간다.
    private func autoRollback(lane: LaneID, request: MutationRequest, mechanism: any MutationMechanism,
                              startedAt: Date, deadline: Date, trigger: RollbackTrigger,
                              cause: StepFailure) async -> Step {
        let budget = config.rollbackBudget.asTimeInterval
        let rollbackDeadline = min(max(deadline, now().addingTimeInterval(budget)),
                                   deadline.addingTimeInterval(budget))
        let step = await withDeadline(until: rollbackDeadline) { [mechanism, boundSpawner] in
            do { return .value(try await mechanism.rollback(lane, spawn: boundSpawner)) }
            catch let fault as MutationFault { return .fault(fault) }
            catch { return .failed(Self.stepFailure(from: error)) }
        }
        switch step {
        case .none:
            return stuckExit(request: request, startedAt: startedAt)
        case .fault(let fault):
            return Step(.fault(fault))   // .rollbackRefusedLaneDrifted → 스냅샷 보존, health 무변경
        case .failed(let rollbackCause):
            return Step(.fault(.rollbackFailedStateUnknown(
                RollbackFailure(lane: lane, stage: "auto_rollback", cause: rollbackCause))))
        case .value(let report):
            // 레인은 코디네이터의 권위값이다 — mechanism의 에코를 신뢰하지 않는다.
            return Step(.autoRolledBack(RollbackReport(lane: lane,
                                                       restoredGeneration: report.restoredGeneration,
                                                       reason: trigger,
                                                       cause: cause)))
        }
    }

    /// RB 경로(사용자 undo). forward S1/S3/S4 우회. rollback → verify(.rollback).
    private func userRollbackPath(lane: LaneID, request: MutationRequest, startedAt: Date, deadline: Date) async -> Step {
        let rollbackStep = await withDeadline(until: deadline) { [mechanism, boundSpawner] in
            do { return .value(try await mechanism.rollback(lane, spawn: boundSpawner)) }
            catch let fault as MutationFault { return .fault(fault) }
            catch { return .failed(Self.stepFailure(from: error)) }
        }
        switch rollbackStep {
        case .none:
            return stuckExit(request: request, startedAt: startedAt)
        case .fault(let fault):
            return Step(.fault(fault))
        case .failed(let cause):
            return Step(.fault(.rollbackFailedStateUnknown(
                RollbackFailure(lane: lane, stage: "user_rollback", cause: cause))))
        case .value(let report):
            let verifyStep = await withDeadline(until: deadline) { [mechanism, boundSpawner] in
                do { try await mechanism.verify(.rollback(lane: lane), spawn: boundSpawner); return .value(()) }
                catch let fault as MutationFault { return .fault(fault) }
                catch { return .failed(Self.stepFailure(from: error)) }
            }
            switch verifyStep {
            case .none:
                return stuckExit(request: request, startedAt: startedAt)
            case .fault(let fault):
                return Step(.fault(fault))
            case .failed(let cause):
                return Step(.fault(.rollbackFailedStateUnknown(
                    RollbackFailure(lane: lane, stage: "user_rollback_verify", cause: cause))))
            case .value:
                // 사용자 의도 롤백에는 촉발한 forward 실패가 없다 — 원인을 지어내지 않는다.
                return Step(.rolledBack(RollbackReport(lane: lane,
                                                       restoredGeneration: report.restoredGeneration,
                                                       reason: .userRequested,
                                                       cause: nil)))
            }
        }
    }

    // MARK: - 게이트 연산

    /// 게이트 입장. 진행 중이면 FIFO로 파킹하고 자기 차례에 **전체 본문**을 실행한다.
    /// 파킹 continuation의 실패 타입은 `Never`이고 취소 핸들러를 달지 않는다 — 취소가 여기로
    /// 전달되면 자격증명 변형이 반쯤 적용된 채 끊길 수 있고, 그 보장에는 컴파일 신호가 없다.
    private func acquireGate(_ request: MutationRequest, id: UUID, box: OutcomeBox, allowDebounce: Bool) async -> GateOutcome {
        if stuckHolder != nil { return .refusedStuckHolder }

        if gateHolder == nil {
            gateHolder = id
            return .admitted
        }

        // 큐 내 동일 키 축약. CLI(runBlocking)는 디바운스를 의도적으로 우회하는 진입점이므로
        // 축약도 걸지 않는다 — 걸면 명시적 CLI 변형이 무동작이 되어 계약이 뚫린다.
        if allowDebounce, let target = coalescingTarget(for: request) {
            return .coalesced(into: target)
        }

        // 대기열 깊이에 상한을 두지 않는다 — 상한은 "지금 필요한 변형"을 버리는 장치가 된다.
        // 대신 깊이를 관측 가능하게 남겨, 무한 성장이 사후에라도 드러나게 한다.
        audit.append(event: "gate_parked",
                     actor: request.actor,
                     fields: ["queue_depth": .int(gateWaiters.count + 1)])

        let admission = await withCheckedContinuation { (continuation: CheckedContinuation<GateAdmission, Never>) in
            gateWaiters.append(GateWaiter(id: id, request: request, box: box, continuation: continuation))
        }
        switch admission {
        case .admitted: return .admitted
        case .refusedStuckHolder: return .refusedStuckHolder
        }
    }

    /// 축약 대상 waiter의 결과 상자를 찾는다. 술어는 키 동일성이 아니라 **요청 동일성**이다.
    ///
    /// 키만 비교하면 대상이 다른 스왑이 조용히 삼켜진다(CoalescingKey는 rebind/rollback에서 대상을
    /// 담지 않는다). 술어를 요청 동일성으로 좁힌 결과 같은 키를 가진 waiter가 여럿 파킹돼 있는 것이
    /// 정상 상태이므로, 판정은 인덱스 조회 1회가 아니라 **대기열 전체 스캔**이어야 한다 — 인덱스
    /// 하나로는 큐 뒤쪽의 일치 waiter를 놓쳐 같은 스왑이 두 번 실행된다.
    ///
    /// `actor`는 술어에서 제외한다 — 포함하면 같은 스왑을 앱과 CLI가 각각 요청했을 때 병합되지 않아
    /// 축약의 목적이 무너진다.
    private func coalescingTarget(for request: MutationRequest) -> OutcomeBox? {
        switch request.intent {
        case .rollback, .migrate, .borrow, .unborrow:
            // 병합 술어의 숨은 전제는 intent가 **멱등**이라는 것인데 이 넷은 상태 상대적이고 레인
            // 외에 구분자가 없어 연속된 두 요청이 항상 동일하게 비교되어 항상 병합된다(차용과 반환은
            // 기록 단계에 따라 하는 일이 다르다). 멱등성은 mechanism 소관이라 여기서 정산할 수 없으므로
            // 보수적으로 제외한다.
            // **이 제외는 큐 축약에만 적용되고 디바운스 창 조회에는 적용하지 않는다** — 제외의
            // 근거가 "병합 창이 무상한 게이트 대기로 넓어졌다"인데 디바운스 창은 더블클릭 규모라
            // 그 근거가 성립하지 않는다.
            return nil
        case .rebind, .refresh, .reconcileBorrow:
            // 진행은 기록이 정한 다음 단계를 밟을 뿐이라, 대기 중인 둘은 같은 일을 한다.
            break
        }
        // 현재 holder는 병합 대상이 아니다 — 이미 실행 중인 변형이 그 뒤에 제출된 요청까지
        // 대변한다고 볼 수 없다. 여럿이 일치하면 가장 앞(가장 오래 기다린) waiter로 병합한다.
        return gateWaiters.first {
            $0.request.coalescingKey == request.coalescingKey
                && $0.request.intent == request.intent
                && $0.request.precondition == request.precondition
        }?.box
    }

    /// 다음 waiter에게 게이트를 넘긴다. **direct hand-off** — resume 이전에 `gateHolder`를 대입해
    /// free 상태를 거치지 않는다.
    private func handOffGate(from owner: UUID) {
        // 소유한 적 없는 변형의 hand-off가 봉인을 푸는 경로를 구조적으로 막는다.
        precondition(owner == gateHolder, "hand-off는 게이트 소유자만 호출할 수 있다")
        guard !gateWaiters.isEmpty else {
            gateHolder = nil
            return
        }
        let next = gateWaiters.removeFirst()
        gateHolder = next.id
        next.continuation.resume(returning: .admitted)
    }

    /// stuck 종단의 봉인. `gateHolder`를 wedge된 변형 id에 고정한 채 파킹된 waiter를 전원 거부한다 —
    /// 아니면 그들의 `handle.outcome`이 영구 미해소로 남아 고치려던 증상 그 자체가 된다.
    private func sealGate(owner: UUID) {
        precondition(owner == gateHolder, "봉인은 게이트 소유자만 호출할 수 있다")
        let parked = gateWaiters
        gateWaiters = []
        for waiter in parked { waiter.continuation.resume(returning: .refusedStuckHolder) }
    }

    // MARK: - teardown / 종료 헬퍼

    /// 데드라인 초과: 자식을 수확할 수 없으므로 락을 의도적으로 보유(release·markFinished 안 함).
    /// clock non-nil 유지 → watchdog가 시끄럽게. 이후 변형은 .lockHeldByStuckHolder로 거부.
    private func stuckExit(request: MutationRequest, startedAt: Date) -> Step {
        // 라이브 tracker가 아니라 **데드라인 발화 시점의 증인**을 읽는다. 라이브 값을 유기 이후에
        // 읽으면 그 사이 늦게 끝난 스텝이 미러를 비워 "자식 없음"으로 보고된다.
        let witnessed = deadlineWitness.withLock { $0 }
        let report = StuckHolderReport(lane: lane(of: request.intent),
                                       slug: slug(of: request.intent),
                                       childPid: witnessed.inFlightPids.first,
                                       heldSince: startedAt)
        stuckHolder = report

        var fields: [String: AuditValue] = [
            // 부재 시 키를 생략하지 않고 `.null`로 내보낸다 — 키 누락은 "이 버전이 그 필드를 쓰지
            // 않는다"와 구분되지 않는다.
            "lane": report.lane.map { AuditValue.string($0.rawValue) } ?? .null,
            "held_since": .string(LaneLockHolderSidecar.iso(startedAt)),
            // 두 `nil`의 구분은 여기서 해소한다 — "자식 없음"과 "스텝 미시작(관측 불가)".
            "step_started": .bool(witnessed.operationStarted),
            "human_initiated": .bool(request.actor.isHumanInitiated),
        ]
        if let slug = report.slug { fields["slug"] = .string(slug) }
        if let childPid = report.childPid { fields["child_pid"] = .int(Int(childPid)) }
        audit.append(event: "stuck_holder_lock_retained", actor: request.actor, fields: fields)
        return Step(.fault(.unreapableChildLockRetained(report)), .lockRetained)
    }

    /// 접힌 단일 종단 처리. **`laneLock.release()` 호출부는 이 함수 한 곳뿐이며 게이트 소유자만
    /// 도달한다.** 케이스별 동작이 다르므로 한 줄씩 대조할 것.
    @discardableResult
    private func terminate(_ step: Step, owner: UUID) -> MutationOutcome {
        switch step.disposition {
        case .completed:
            // 순서 고정: 회전 → 사이드카 지우기 → release → 미러 → hand-off.
            //
            // 사이드카를 락을 쥔 동안 지워야 한다. 놓은 뒤에 지우면 그 사이 락을 얻은 다음 보유자가
            // 적어 둔 사이드카를 지워, 그 보유자에게 막힌 쪽이 보유자를 모르게 된다.
            //
            // hand-off가 release보다 앞서면 다음 변형이 같은 프로세스에서 락을 취득하는데, 그것은
            // **같은 open file description 재취득이라 rc=0 no-op**이다. 두 변형이 임계 구역에
            // 동시에 들어가고, 이어지는 두 번의 LOCK_UN 중 첫 번째가 description 전체를 해제해
            // cross-process 배제까지 무너진다 — 컴파일 신호가 전혀 없다.
            //
            // 회전이 락 보유 구간 안에 있어야 하는 이유도 같은 축이다: 회전 자체가 내재 배제를
            // 갖추기 전까지는 레인 락이 유일한 교차프로세스 회전 가드다.
            audit.rotateIfNeeded()
            sidecar.clear()
            try? laneLock.release()
            _clock.markFinished()
            warnIfAuditDropped()
            handOffGate(from: owner)
        case .abortedBeforeLock:
            // 게이트는 보유했으나 락을 취득하지 못한 경로. 여기서 rotateIfNeeded()를 부르면
            // 락 미보유 회전이 되어 가드가 조용히 사라지고, 취득한 적 없는 락에 LOCK_UN을
            // 발행하게 된다. 사이드카는 락 취득 이후에만 쓰이므로 정리할 것이 없다.
            //
            // 반면 미러는 **반드시 내린다** — L1이 `markStarted`를 락 취득 이전으로 옮겼으므로
            // 이 경로도 미러를 켠 채 도달한다. 빠뜨리면 watchdog이 끝난 변형을 영원히 in-flight로
            // 읽고, 그 오보가 바로 L1이 만든 새 창이다.
            _clock.markFinished()
            // 게이트는 정상 취득된 상태이므로 hand-off는 **필수**다 — 빠뜨리면 후속 변형이
            // 영구 파킹된다.
            handOffGate(from: owner)
        case .refusedAtGate:
            // 이 변형은 게이트를 한 번도 소유한 적이 없다(봉인 상태에서는 gateHolder가 wedge된
            // 변형 id에 고정돼 있고 direct hand-off의 대입이 일어나지 않는다). 여기서 hand-off하면
            // 봉인이 풀려 락이 의도적으로 보유된 레인에 새 변형이 입장한다. 파킹된 waiter는
            // sealGate가 이미 전원 거부로 해소했으므로 영구 파킹 우려도 없다.
            break
        case .lockRetained:
            // stuck 종단. 락을 의도적으로 보유하므로 회전·release를 하지 않는다.
            sealGate(owner: owner)
        }
        return step.outcome
    }

    /// 감사 유실이 새로 생겼으면 한 번 경고한다. `droppedAppends`를 읽는 곳이 없으면 그 카운터는
    /// 존재만 하고 아무것도 알리지 않는다.
    private func warnIfAuditDropped() {
        let dropped = audit.droppedAppends
        guard dropped > reportedDroppedAppends else { return }
        reportedDroppedAppends = dropped
        Self.logger.warning("감사 append 유실 누적 \(dropped, privacy: .public)건 — 추적에 구멍이 있다")
    }

    // MARK: - 사이드카

    private func writeSidecar(_ request: MutationRequest, startedAt: Date) {
        sidecar.write(LaneLockHolder(slug: slug(of: request.intent) ?? "",
                                     lane: lane(of: request.intent)?.rawValue ?? "",
                                     actor: request.actor.rawValue,
                                     startedAt: startedAt,
                                     pid: getpid()),
                      with: sidecarWriter)
    }

    private var sidecar: LaneLockHolderSidecar { LaneLockHolderSidecar(vaultDirectory: vaultDirectory) }

    // MARK: - intent 투영

    private func lane(of intent: MutationIntent) -> LaneID? {
        switch intent {
        case .rebind(let lane, _): return lane
        case .rollback(let lane): return lane
        case .migrate(let lane): return lane
        case .refresh: return nil
        case .borrow(let lane, _): return lane
        case .unborrow(let lane): return lane
        case .reconcileBorrow(let lane): return lane
        }
    }

    private func slug(of intent: MutationIntent) -> String? {
        switch intent {
        case .rebind(_, let targetSlug): return targetSlug
        case .refresh(let slug): return slug
        // 마이그레이션은 이미 그 레인에 묶여 있는 계정을 옮기므로 대상 slug가 없다. 롤백도 같다.
        case .rollback, .migrate: return nil
        case .borrow(_, let donor): return donor.id
        // 반환과 진행의 기증자는 기록에 있고 의도에는 없다. 지어내지 않는다.
        case .unborrow, .reconcileBorrow: return nil
        }
    }

    /// 스텝 실패를 타입 있는 원인으로 접는다. 자식 계층 실패는 타입 그대로 싣고, 그 밖의 것만
    /// 레드액션을 거친 문자열로 담는다.
    static func stepFailure(from error: any Error) -> StepFailure {
        if let spawnError = error as? ChildSpawnError { return .childSpawn(spawnError) }
        return .other(ErrorRedaction.describe(error))
    }

    // MARK: - 데드라인 레이스

    private enum StepResult<T: Sendable>: Sendable {
        case value(T)
        case fault(MutationFault)
        case failed(StepFailure)
    }

    /// mechanism 스텝 클로저의 타입. 비격리 클로저이므로 본문과 그 안의 비격리 async 호출은 태스크가
    /// 선호하는 실행기에서 돈다 — 스텝 태스크는 스텝마다 만든 전용 실행기를 선호한다.
    private typealias StepOperation<T: Sendable> = @Sendable () async -> StepResult<T>

    /// 1-producer/1-consumer 단일 승자 relay. 프로듀서는 둘(오퍼레이션 완료·데드라인 만료)이지만
    /// 먼저 도착한 쪽만 승자가 되고 세마포어를 정확히 한 번 올린다. 어느 쪽이 무엇을 들고 도착하는지는
    /// relay가 아니라 `withDeadline`의 시각 비교가 정한다 — 예정 시각 뒤에 끝난 스텝은 결과가 아니라
    /// 만료를 들고 온다.
    ///
    /// 대기는 continuation이 아니라 **세마포어 위의 동기 블록**이다. continuation의 재개는 대기자의
    /// 격리와 무관하게 먼저 전역 협력 실행자로 enqueue되므로, 풀이 포화되면 데드라인이 발화해도 그
    /// 효과가 풀이 풀릴 때까지 전달되지 않는다. 블록은 협력 스레드가 아닌 대기 액터의 전용 큐
    /// 스레드에서만 일어난다.
    ///
    /// **취소 불응이 이 타입의 계약이다**: 세마포어 대기는 취소를 관측하지 않는다. 취소가 relay를 통해
    /// 전달되면 실행 중인 자격증명 변형이 반쯤 적용된 채 끊길 수 있으므로, "취소 응답성 개선"으로
    /// `withTaskCancellationHandler`나 시한부 대기를 얹는 것이 정확히 그 회귀다. 시한이 없는 대기가
    /// 끝나는 근거는 타이머다 — 타이머를 무장한 **뒤에** 스텝을 띄우고 대기하므로 핸들러가 반드시
    /// 승자를 정한다.
    private final class StepRelay<T: Sendable>: Sendable {
        private struct Settlement {
            var isSettled = false
            var value: StepResult<T>?
        }
        private let state = OSAllocatedUnfairLock(initialState: Settlement())
        private let settled = DispatchSemaphore(value: 0)

        /// 오퍼레이션 완료. 이미 승자가 있으면(유기된 태스크의 뒤늦은 도착) 조용히 버린다.
        func fulfill(_ value: StepResult<T>) { settle(value) {} }

        /// 데드라인 만료. 승자가 됐을 때만 `record`를 부르고, 대기자를 깨우기 **전에** 부른다 —
        /// 대기자는 깨어난 뒤 증인을 읽으므로 기록이 그보다 앞서야 하고, 진 쪽이 기록하면 승자가
        /// 남긴 발화 시점의 사실을 덮는다.
        func timedOut(_ record: () -> Void) { settle(nil, record) }

        private func settle(_ value: StepResult<T>?, _ record: () -> Void) {
            let won: Bool = state.withLock { s in
                if s.isSettled { return false }
                s.isSettled = true
                s.value = value
                return true
            }
            guard won else { return }
            record()
            settled.signal()
        }

        /// 승자가 정해질 때까지 **호출 스레드를** 막는다. 동기 함수라 async 문맥에서도 부를 수 있다.
        func blockingWait() -> StepResult<T>? {
            settled.wait()
            return state.withLock { $0.value }
        }
    }

    /// 스텝 하나를 기다리는 액터. 코디네이터는 이 액터를 await하며 **블록되지 않고 suspend**한다 —
    /// 그래서 스텝 동안에도 뒤이은 요청이 코디네이터 큐에서 디바운스·게이트 파킹·축약을 지금처럼
    /// 거친다. 코디네이터 큐를 직접 막으면 그 요청들이 스텝이 끝날 때까지 줄을 서 축약 계약이 뒤집힌다.
    ///
    /// 액터 간 호출과 반환은 대상 실행자로 곧장 enqueue되므로 협력 풀을 거치지 않는다. 대기와 스텝
    /// 실행은 서로 다른 큐여야 한다 — 같은 큐라면 스텝의 첫 조각이 블록된 대기 뒤에 줄을 서 모든
    /// 스텝이 데드라인까지 간다.
    private actor StepWaiter {
        private let queue = DispatchSerialQueue(label: "cc-lane.coordinator.wait")
        nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

        func race<T: Sendable>(_ relay: StepRelay<T>,
                               due: DispatchTime,
                               witness: OSAllocatedUnfairLock<DeadlineWitness>,
                               expire: @escaping @Sendable () -> Void,
                               _ operation: @escaping StepOperation<T>) -> StepResult<T>? {
            let step: @Sendable () async -> Void = {
                witness.withLock { $0.operationStarted = true }
                let result = await operation()
                // 완료 시각을 예정 시각과 비교한다. 주입 시계가 아니라 타이머와 같은 단조 시계라
                // 원점이 어긋나지 않고, 주입 시계는 여전히 코디네이터 큐에서만 읽힌다.
                if DispatchTime.now() >= due {
                    expire()
                } else {
                    relay.fulfill(result)
                }
            }
            // 취소하지 않고 버릴 수 있도록 구조화되지 않은 태스크로 띄운다. 이 액터를 캡처하지 않으므로
            // 태스크는 비격리다.
            if #available(macOS 15, *) {
                // 시작·재개·본문이 전부 스텝 실행기의 큐에서 돈다. 스텝마다 새 실행기라, 유기된 스텝이
                // 자기 지연을 다 쓰는 동안 그 스레드를 쥐고 있어도 다음 스텝과 스레드를 나누지 않는다.
                Task(executorPreference: StepExecutor()) { await step() }
            } else {
                // macOS 14에서는 스텝이 협력 풀에서 돈다. 데드라인은 아래 대기가 풀 밖에서 받으므로
                // 그대로 끊지만, 스텝의 진행은 풀 포화에 밀린다. 이 경로는 CI가 돌지 않는다.
                Task.detached { await step() }
            }
            return relay.blockingWait()
        }
    }

    /// 받은 잡을 자기 직렬 큐에서 돌리는 태스크 실행기. 이것을 선호하는 스텝 태스크는 시작과 재개가
    /// 협력 풀을 거치지 않는다. 변형 태스크도 continuation 재개가 풀을 거치지 않도록 이것을 선호한다 —
    /// 변형 태스크의 본문은 코디네이터 격리라 이 큐에서 도는 것은 재개 홉뿐이다.
    @available(macOS 15, *)
    private final class StepExecutor: TaskExecutor {
        private let queue = DispatchQueue(label: "cc-lane.coordinator.step")

        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
        }
    }

    /// mechanism 비동기 스텝을 코디네이터의 **변형 단위 절대 데드라인**과 경쟁시킨다. 타임아웃이면
    /// nil을 돌려주고 오퍼레이션 태스크는 **취소하지 않고 버린다(abandon)** — 취소는 협력적일 뿐이라
    /// blocking 시스콜 안의 스텝을 선점하지 못하며, 억지로 끊으면 자격증명 변형이 반쯤 적용된 채
    /// 남는다. 유기된 태스크는 뒤늦게 자기 I/O를 마치며, 그때 락은 여전히 보유·게이트는 봉인
    /// 상태라 그것이 프로세스·시스템 통틀어 유일한 writer다.
    ///
    /// `absolute`는 주입 시계 `now`의 눈금이다. 예정 시각 `due`는 그 시계로 잰 남은 시간을 단조
    /// `DispatchTime`에 더한 값이다 — 원점은 주입 시계, 경과는 실시간이다.
    ///
    /// **만료는 도착 순서가 아니라 시각으로 정한다.** 스텝이 끝나면 그 자리에서 `DispatchTime.now()`를
    /// `due`와 비교해, `due` 이상이면 결과를 버리고 만료 루틴을, 이르면 결과를 relay에 넘긴다.
    /// 타이머는 **끝나지 않는 스텝을 끊는 근거**다. 그래서 타이머 핸들러가 예정 시각보다 늦게
    /// 돌아도 결과는 타이머가 제때 발화했을 때와 같다. 두 만료 경로는 같은 만료 루틴(발화 시점의
    /// in-flight 자식 pid를 증인에 적고 relay를 만료로 정산)을 부르며, relay는 먼저 온 하나만 받는다.
    ///
    /// **타이머는 협력 스레드풀 밖에 있다.** 풀이 포화되면 협력 태스크로 만든 타이머는 자기 시각에
    /// 스케줄되지 못해 발화하지 않고, 감시 대상(취소 불응 blocking 스텝)이 바로 그 포화의 원인이라
    /// 이 조합은 정상 동작에서 도달 가능하다. `DispatchSource` 타이머는 자기 큐를 가지므로 그 결합이
    /// 끊어진다.
    ///
    /// **효과 전달도 협력 스레드풀 밖에 있다.** 이 함수는 코디네이터 격리로 돌고, 스텝은 스텝 실행기의
    /// 큐에서 시작하며, 대기는 대기 액터 큐의 동기 블록이고, 결과는 액터 간 반환으로 돌아온다. 창 안에
    /// 협력 풀 잡이 없으므로 풀이 포화돼도 발화한 데드라인의 효과가 밀리지 않는다.
    ///
    /// **알려진 한계**: 스텝 태스크가 데드라인 발화 **이후에** 시작하면 증인이 비어
    /// `childPid`가 `nil`이 된다. 그 `nil`은 "자식 없음"이 아니라 **미상**이며, 감사 이벤트의
    /// `step_started`가 둘을 가른다. 예정 시각 뒤에 끝난 스텝이 만료를 정하면 그 순간 자식은 이미
    /// 끝났으므로 증인의 pid 목록이 비어 `childPid`는 `nil`, `step_started`는 `true`가 된다 — 수확할
    /// 살아 있는 자식이 없다는 사실 그대로다.
    ///
    /// 변형 본문에는 **취소를 전파하는 suspension point가 없어야 한다** — mechanism 스텝을 감싸는
    /// 유일한 대기 지점이 이 relay여야 하며, 취소 전파형 await를 본문에 추가하면 위 보장이 컴파일
    /// 신호 없이 깨진다.
    private func withDeadline<T: Sendable>(
        until absolute: Date,
        _ operation: @escaping StepOperation<T>
    ) async -> StepResult<T>? {
        let relay = StepRelay<T>()
        let witness = deadlineWitness
        let tracker = childTracker
        witness.withLock { $0 = DeadlineWitness() }

        // 남은 시간은 절대 데드라인을 만든 **같은 주입 시계**로 잰다. 벽시계로 재면 원점이 다른
        // 시계를 주입했을 때 즉시 발화하거나 발화하지 않는다. 기다리는 것은 그 남은 시간뿐이며
        // 단조 `DispatchTime`으로 기다린다. 예정 시각은 여기서 한 번만 정하고 타이머 예약과
        // 스텝 쪽 판정이 함께 쓴다.
        let due = DispatchTime.now() + max(0, absolute.timeIntervalSince(now()))

        // 두 만료 경로(타이머 발화·예정 시각 뒤에 끝난 스텝)가 함께 부르는 만료 루틴. blocking하지
        // 않는다 — 락 갱신 두 번이 전부다.
        let expire: @Sendable () -> Void = {
            relay.timedOut {
                let pids = tracker.inFlightPids()
                witness.withLock { $0.inFlightPids = pids }
            }
        }

        let timer = DispatchSource.makeTimerSource(queue: deadlineQueue)
        // 승자가 확정되면 타이머를 회수한다. 없으면 유기된 타이머가 계속 살아 큐를 점유한다.
        defer { timer.cancel() }
        timer.schedule(deadline: due)
        timer.setEventHandler(handler: expire)
        timer.resume()

        return await StepWaiter().race(relay, due: due, witness: witness, expire: expire, operation)
    }
}
