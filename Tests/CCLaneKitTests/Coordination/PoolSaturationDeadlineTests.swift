import Testing
import Foundation
import Dispatch
import CCLaneKit

/// 협력 스레드풀이 포화된 상태에서도 데드라인이 발화한다.
///
/// 이 방어는 CI 게이트가 아니라 **전용 테스트**다. 결함을 드러내는 환경 조건(폭 1·배경 부하)을
/// 겨냥한 방어는 다른 수정이 그 조건의 노출력을 없애는 순간 조용히 무력해지므로, 결함 자체를
/// 겨냥한다 — 판정 기준은 "타이머를 협력 풀로 되돌리면 기본 폭에서도 빨개지는가"다.
///
/// 형상의 핵심은 **홀더 수를 정확히 알 필요가 없다**는 것이다. 부족하면 카나리가 돌아 red, 과하면
/// 오퍼레이션이 시작하지 못해 red이므로 어떤 오차도 거짓 초록이 아니라 큰 소리의 red가 된다.
/// 그래서 홀더 수를 코어 수로 산정하지 않는다 — 폭을 좁힌 실행에서도 코어 수는 그대로 보고되므로
/// 폭의 대리값이 아니다.
///
/// **배치**: 전용 잡 전용이다. 병렬 스위트에 넣으면 이 하네스가 워커를 쥐어 다른 테스트를 굶기고,
/// 직렬 실행이면 앞선 테스트의 유기된 오퍼레이션이 워커를 아직 쥐고 있어 자기 전제가 붕괴한다.
@Suite struct PoolSaturationDeadlineTests {

    /// 홀더 점유 확인 상한.
    static let tStart: TimeInterval = 2
    /// 카나리 실행 관측 창.
    static let tCanary: TimeInterval = 0.25
    /// 오퍼레이션 시작 확인 상한.
    static let tOp: TimeInterval = 2
    /// 종단 결과 backstop.
    static let tOutcome: TimeInterval = 5
    /// 하네스 전체 상한.
    static let tTotal: TimeInterval = 60

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CC_LANE_POOL_SATURATION"] == "1",
                   "CC_LANE_POOL_SATURATION 미설정 — 전용 잡에서만 실행(병렬 스위트에 넣으면 다른 테스트를 굶긴다)"))
    func deadlineFiresWhenCooperativePoolIsSaturated() throws {
        let harness = SaturationHarness()
        let finished = DispatchSemaphore(value: 0)
        // 1~6단계 전체를 전용 스레드에서 돌린다 — 테스트 본문이 협력 워커를 쥔 채 자기 하네스의
        // 포화를 기다리면 그 워커 하나가 곧 전제 붕괴의 원인이 된다.
        let thread = Thread {
            harness.run()
            finished.signal()
        }
        thread.name = "cc-lane.test.saturation"
        thread.stackSize = 1 << 20
        thread.start()

        let timedOut = finished.wait(timeout: .now() + Self.tTotal) == .timedOut
        harness.releaseAll()
        #expect(!timedOut, "하네스가 T_total \(Self.tTotal)초 안에 끝나지 않았다 — 어느 대기가 무계로 남아 있다")
        for failure in harness.failures { Issue.record(Comment(rawValue: failure)) }
    }
}

/// 자기 교정 탐색 프로토콜의 구현.
///
/// 실패는 `Issue.record`로 즉시 남기지 않고 모아 둔다 — 하네스가 테스트 러너의 태스크 밖 전용
/// 스레드에서 돌기 때문에 귀속이 보장되지 않는다.
final class SaturationHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var holderReleases: [DispatchSemaphore] = []
    private var vault: URL?

    var failures: [String] { lock.lock(); defer { lock.unlock() }; return recorded }

    private func fail(_ message: String) { lock.lock(); recorded.append(message); lock.unlock() }

    /// 남은 홀더를 전원 해제한다. **정리 경로는 어떤 경우에도 오퍼레이션의 완료를 기다리지 않는다.**
    func releaseAll() {
        lock.lock()
        let releases = holderReleases
        holderReleases = []
        let directory = vault
        vault = nil
        lock.unlock()
        for release in releases { release.signal() }
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func run() {
        defer { releaseAll() }

        let mech = FakeMutationMechanism()
        mech.configure {
            // 협력 워커 점유가 이 하네스가 재현하려는 조건의 일부다.
            $0.applyBlocksOnPool = true
            $0.applyDelay = .milliseconds(800)
        }
        let coordinator: MutationCoordinator
        do {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("cc-lane-saturation-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            lock.lock(); vault = directory; lock.unlock()
            coordinator = MutationCoordinator(vaultDirectory: directory,
                                              laneLock: try LaneLock(vaultDirectory: directory),
                                              mechanism: mech,
                                              childSpawner: NoopChildSpawner(),
                                              audit: InMemoryAuditLog(),
                                              sidecarWriter: InMemoryAtomicWriter(),
                                              config: CoordinatorConfig(stuckDeadline: .milliseconds(200)))
        } catch {
            fail("전제 불성립: 하네스 픽스처를 만들지 못했다 — \(error)")
            return
        }

        // ── 1단계. 홀더를 하나씩 늘리며 포화점을 찾는다 ─────────────────────────
        let cap = ProcessInfo.processInfo.activeProcessorCount * 2
        var saturationPoint: Int?
        var n = 0
        while n < cap {
            n += 1
            let started = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            lock.lock(); holderReleases.append(release); lock.unlock()
            Task.detached {
                started.signal()
                // 해제는 **이미 점유한 스레드 위에서 제자리로 깨어난다.** 해제가 협력 풀로의 새
                // enqueue를 요구하면 완전 포화 상태에서 해제 자체가 진행되지 않는다.
                blockUntilSignalled(release)
            }
            if started.wait(timeout: .now() + PoolSaturationDeadlineTests.tStart) == .timedOut {
                // 이 만료는 "홀더가 더 필요하다"가 아니라 **협력 풀에 이 테스트가 쓸 여유가 없다**는
                // 뜻이다. 절대로 n을 늘리지 않고 그 자리에서 멈춘다.
                fail("점유 홀더 \(n)번을 T_start 안에 시작시키지 못했다 — 협력 풀에 여유 워커가 없다 (그 시점 홀더 수 \(n - 1))")
                return
            }
            if canaryRuns(within: PoolSaturationDeadlineTests.tCanary) {
                continue
            }
            saturationPoint = n
            break
        }
        guard let saturationPoint else {
            fail("홀더 상한 \(cap)에 도달했는데도 카나리가 계속 돌았다 — 포화점을 확정하지 못했다(무한 성장 금지)")
            return
        }

        // ── 2단계. 홀더 하나를 제자리에서 해제한다 ────────────────────────────
        lock.lock()
        let freed = holderReleases.popLast()
        lock.unlock()
        freed?.signal()

        // ── 3단계. 변형을 발행하고 시작을 유계로 확인한다 ─────────────────────
        let sink = OutcomeSink()
        let handle = coordinator.submit(
            MutationRequest(intent: .rebind(lane: .cc, targetSlug: "b"), precondition: .none,
                            actor: .unattended, coalescingKey: .rebind(.cc)))
        Task.detached { sink.set(await handle.outcome) }

        let opDeadline = Date().addingTimeInterval(PoolSaturationDeadlineTests.tOp)
        var opStarted = false
        while Date() < opDeadline {
            if mech.read({ $0.applyCount }) >= 1 { opStarted = true; break }
            usleep(10_000)
        }
        guard opStarted else {
            // 시작하지 않은 오퍼레이션의 완료를 기다리는 것이 hang의 본체다 — 곧바로 정리로 간다.
            fail("오퍼레이션이 T_op 안에 시작하지 못했다 (포화점 \(saturationPoint)) — 이 러너가 이 하네스를 지탱하지 못한다")
            return
        }

        // ── 4단계. 풀이 여전히 포화 상태임을 확인한다 ─────────────────────────
        if canaryRuns(within: PoolSaturationDeadlineTests.tCanary) {
            fail("오퍼레이션 시작 이후에도 카나리가 돌았다 — 풀이 포화되지 않아 이 하네스가 재려던 조건이 성립하지 않았다")
            return
        }

        // ── 5단계. 종단 결과를 본다 ───────────────────────────────────────────
        let outcomeDeadline = Date().addingTimeInterval(PoolSaturationDeadlineTests.tOutcome)
        var outcome: MutationOutcome?
        while Date() < outcomeDeadline {
            if let value = sink.value { outcome = value; break }
            usleep(10_000)
        }
        guard let outcome else {
            fail("T_outcome 안에 종단 결과가 오지 않았다 (포화점 \(saturationPoint))")
            return
        }
        guard case .fault(.unreapableChildLockRetained) = outcome else {
            fail("포화 상태에서 데드라인이 발화하지 않았다 — 종단이 \(outcome) (포화점 \(saturationPoint))")
            return
        }
    }

    /// 카나리를 enqueue하고 창 안에 도는지 본다. 대기는 유계다.
    private func canaryRuns(within seconds: TimeInterval) -> Bool {
        let ran = DispatchSemaphore(value: 0)
        Task.detached { ran.signal() }
        return ran.wait(timeout: .now() + seconds) == .success
    }
}
