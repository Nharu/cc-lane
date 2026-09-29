import Testing
import Foundation
import Darwin
import CCLaneKit

/// 유계 락 취득의 회귀 게이트.
///
/// 무바운드 취득에서는 이 네 술어가 전부 관측 불가능했다 — 대기가 미러에도 감사에도 나타나지 않고,
/// 취득 실패 경로 자체가 도달 불가능한 죽은 분기였다. 유계 취득이 그 분기를 살려낸 뒤에야 종단
/// 의무(미러 정리·hand-off)를 고정하는 것이 의미를 갖는다.
///
/// 홀더는 **별도 프로세스**다. 같은 프로세스에서 재취득하면 같은 open file description이라 rc=0
/// no-op이 되어 경합이 아예 만들어지지 않는다.
@Suite struct LockContentionTests {
    private let trash = FixtureTrash()

    private struct Fixture {
        let vault: URL
        let lockPath: String
        let scriptURL: URL
    }

    private func makeFixture() throws -> Fixture {
        let vault = testTemporaryRoot
            .appendingPathComponent("cc-lane-contend-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        trash.track(vault)
        return Fixture(vault: vault,
                       lockPath: vault.appendingPathComponent("cc-lane.lock").path,
                       scriptURL: try FlockHelper.materialize(trash: trash))
    }

    private func makeCoordinator(_ fixture: Fixture,
                                 mechanism: FakeMutationMechanism,
                                 budget: Duration,
                                 audit: InMemoryAuditLog = InMemoryAuditLog()) throws -> MutationCoordinator {
        MutationCoordinator(vaultDirectory: fixture.vault,
                            laneLock: try LaneLock(vaultDirectory: fixture.vault),
                            mechanism: mechanism,
                            childSpawner: NoopChildSpawner(),
                            audit: audit,
                            // 사이드카 쓰기를 메모리에 둔다 — 이 스위트는 **홀더가 남긴** 사이드카를
                            // 읽는 쪽을 재므로, 우리 쪽 쓰기가 그 파일을 덮어써서는 안 된다.
                            sidecarWriter: InMemoryAtomicWriter(),
                            config: CoordinatorConfig(lockAcquireBudget: budget,
                                                      debounceWindow: .zero))
    }

    private func rebind(_ target: String) -> MutationRequest {
        MutationRequest(intent: .rebind(lane: .cc, targetSlug: target),
                        precondition: .none, actor: .menubar, coalescingKey: .rebind(.cc))
    }

    /// 홀더가 남겼을 사이드카를 흉내낸다. 값은 전부 사이드카에서 온 것이며 우리가 추정한 것이 없다.
    private func writeHolderSidecar(_ fixture: Fixture, pid: Int, startedAt: String) throws {
        let json = """
        {"actor":"cli","lane":"cc","pid":\(pid),"slug":"held","startedAt":"\(startedAt)"}
        """
        try Data(json.utf8).write(to: fixture.vault.appendingPathComponent("cc-lane.lock.holder"))
    }

    /// 락 대기가 watchdog 미러에 보인다.
    ///
    /// 미러를 취득 **이후에** 찍는 구현에서는 이 대기 구간 전체가 "변형 없음"으로 보고된다 —
    /// 관측하려던 정체가 정확히 그 구간에 있는데 사각지대가 된다.
    @Test func lockWaitIsVisibleToWatchdog() async throws {
        let fixture = try makeFixture()
        let mech = FakeMutationMechanism()
        let coord = try makeCoordinator(fixture, mechanism: mech, budget: .seconds(5))
        let holder = try await FlockHelper.startHolder(scriptURL: fixture.scriptURL,
                                                 lockPath: fixture.lockPath, seconds: 1.2)
        defer { kill(holder.processIdentifier, SIGKILL); holder.release() }

        let handle = coord.submit(rebind("b"))

        // 홀더가 살아 있는 동안 미러가 켜져 있어야 한다. 대기는 유계다.
        var seenInFlight = false
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            if coord.clock.inFlightSince() != nil { seenInFlight = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(seenInFlight, "락 대기 구간이 clock 미러에 나타나지 않았다 — 미러를 취득 이후에 찍고 있다")
        #expect(mech.read { $0.applyCount } == 0, "전제 불성립: 락을 이미 취득해 대기 구간이 없었다")

        let sink = OutcomeSink()
        Task.detached { sink.set(await handle.outcome) }
        let outcome = await sink.wait(upTo: 8)
        #expect(outcome != nil, "홀더가 물러난 뒤에도 변형이 종단하지 않았다")
    }

    /// 락을 취득하지 못하고 종단한 변형은 미러를 반드시 내린다.
    ///
    /// 미러를 취득 이전으로 옮긴 변경이 새로 만든 창이 정확히 이것이다 — 그 경로가 미러를 켠 채
    /// 도달하므로, 정리를 빠뜨리면 watchdog이 끝난 변형을 영원히 in-flight로 읽는다.
    @Test func abortedBeforeLockClearsClockMirror() async throws {
        let fixture = try makeFixture()
        let mech = FakeMutationMechanism()
        let coord = try makeCoordinator(fixture, mechanism: mech, budget: .milliseconds(150))
        let holder = try await FlockHelper.startHolder(scriptURL: fixture.scriptURL,
                                                 lockPath: fixture.lockPath, seconds: 2.0)
        defer { kill(holder.processIdentifier, SIGKILL); holder.release() }

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.lockHeldByOtherProcess) = outcome else {
            Issue.record("전제 불성립: 경합이 만들어지지 않아 종단이 \(outcome)"); return
        }
        #expect(coord.clock.inFlightSince() == nil, "락 취득 실패 경로가 미러를 켜 둔 채 종단했다")
        #expect(mech.read { $0.applyCount } == 0)
    }

    /// 예산이 소진되면 홀더 관측값을 실은 fault가 나온다. 값은 **사이드카에서 읽은 것뿐**이다.
    @Test func lockContentionSurfacesHolderFault() async throws {
        let fixture = try makeFixture()
        try writeHolderSidecar(fixture, pid: 424242, startedAt: "2026-01-01T00:00:00.000Z")
        let mech = FakeMutationMechanism()
        let audit = InMemoryAuditLog()
        let coord = try makeCoordinator(fixture, mechanism: mech, budget: .milliseconds(150), audit: audit)
        let holder = try await FlockHelper.startHolder(scriptURL: fixture.scriptURL,
                                                 lockPath: fixture.lockPath, seconds: 2.0)
        defer { kill(holder.processIdentifier, SIGKILL); holder.release() }

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.lockHeldByOtherProcess(let contention)) = outcome else {
            Issue.record("전제 불성립: 경합이 만들어지지 않아 종단이 \(outcome)"); return
        }
        #expect(ProcessExitCode.code(for: outcome) == 1)
        #expect(contention?.holderPid == 424242)
        #expect(contention?.waitedFor == .milliseconds(150))
        // 경합은 프리미티브 고장과 다른 사건이며 감사에서도 갈린다.
        #expect(audit.last(event: "lane_lock_contended") != nil)
        #expect(audit.last(event: "lane_lock_primitive_failed") == nil)
    }

    /// 사이드카가 없으면 값을 **지어내지 않고** 예산 소진 자체만 보고한다.
    @Test func lockContentionWithoutSidecarInventsNothing() async throws {
        let fixture = try makeFixture()
        let mech = FakeMutationMechanism()
        let coord = try makeCoordinator(fixture, mechanism: mech, budget: .milliseconds(150))
        let holder = try await FlockHelper.startHolder(scriptURL: fixture.scriptURL,
                                                 lockPath: fixture.lockPath, seconds: 2.0)
        defer { kill(holder.processIdentifier, SIGKILL); holder.release() }

        let outcome = await coord.runBlocking(rebind("b"))
        guard case .fault(.lockHeldByOtherProcess(let contention)) = outcome else {
            Issue.record("전제 불성립: 경합이 만들어지지 않아 종단이 \(outcome)"); return
        }
        #expect(contention == nil)
    }

    /// 락 취득 실패 경로도 게이트를 반드시 넘긴다.
    ///
    /// 이 경로는 게이트를 **정상 취득한 상태**로 도달하므로 hand-off를 빠뜨리면 뒤따르는 변형이
    /// 영구 파킹된다. 그 실패는 값이 아니라 **미해소**로 나타나므로, 아래 대기는 유계여야 한다 —
    /// 무계로 두면 결함이 실패가 아니라 hang이 된다.
    @Test func lockContentionAbortsBeforeLockAndHandsOffGate() async throws {
        let fixture = try makeFixture()
        let mech = FakeMutationMechanism()
        let coord = try makeCoordinator(fixture, mechanism: mech, budget: .milliseconds(150))
        let requestB = rebind("b")
        let requestC = rebind("c")
        let diag = C13Diag()
        defer { diag.emit() }
        diag.stamp("start-holder-called")
        diag.startSampler()
        // 경합 구성은 홀더의 전용 스레드가 "ACQUIRED" 직후에 한다. 테스트 태스크에서 하면 태스크의 재개
        // 홉이 홀더 보유 시간을 잠식해, 첫 변형이 락을 시도할 때 홀더가 이미 물러나 있다.
        let (holder, handles) = try await FlockHelper.startHolder(scriptURL: fixture.scriptURL,
                                                                  lockPath: fixture.lockPath, seconds: 0.5) {
            diag.stamp("hA")
            diag.startLockAttemptPoller(coord)
            let first = coord.submit(requestB)
            diag.stamp("s1")
            let spacing: Duration = .milliseconds(40)   // 두 번째가 게이트에 파킹하도록 구성
            // off-pool: 홀더 전용 스레드 위의 간격이며 협력 스레드를 붙잡지 않는다
            Thread.sleep(forTimeInterval: Double(spacing.components.seconds)
                                          + Double(spacing.components.attoseconds) / 1e18)
            let second = coord.submit(requestC)
            diag.stamp("s2")
            return (first: first, second: second)
        }
        diag.stamp("holder-returned")
        defer { holder.release() }
        let (first, second) = handles

        let firstSink = OutcomeSink()
        let secondSink = OutcomeSink()
        Task.detached { firstSink.set(await first.outcome) }
        Task.detached { secondSink.set(await second.outcome) }

        guard let firstOutcome = await firstSink.wait(upTo: 5) else {
            diag.stamp("o1", "outcome=none")
            Issue.record("첫 변형이 종단하지 않았다"); return
        }
        diag.stamp("o1", "outcome=\(firstOutcome)".replacingOccurrences(of: " ", with: "_"))
        guard case .fault(.lockHeldByOtherProcess) = firstOutcome else {
            Issue.record("전제 불성립: 경합이 만들어지지 않아 첫 종단이 \(firstOutcome)"); return
        }
        let secondOutcome = await secondSink.wait(upTo: 5)
        #expect(secondOutcome != nil, "락 취득 실패 경로가 게이트를 넘기지 않아 후속 변형이 영구 파킹됐다")

        kill(holder.processIdentifier, SIGKILL)
        await holder.reap()

        // 홀더가 물러난 뒤에는 정상 변형이 통과한다 — 게이트도 락도 남아 있지 않다.
        let recovered = await coord.runBlocking(rebind("d"))
        guard case .applied = recovered else {
            Issue.record("경합 이후 정상 변형이 통과하지 못했다: \(recovered)"); return
        }
    }
}

/// 진단 전용(병합하지 않음). C13 창의 시각을 협력 풀 밖에서 찍어 두었다가, 판정이 끝난 뒤 한 번에
/// stderr 로 낸다. 창 안에서는 아무것도 쓰지 않는다.
final class C13Diag: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func stamp(_ event: String, _ extra: String = "") {
        let wall = Date().timeIntervalSince1970
        let uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let thread = Thread.current.name.flatMap { $0.isEmpty ? nil : $0 } ?? (Thread.isMainThread ? "main" : "anon")
        let line = String(format: "CC_DIAG c13 ev=%@ wall=%.6f up_ns=%llu thread=%@",
                          event, wall, uptime, thread) + (extra.isEmpty ? "" : " " + extra)
        lock.lock(); lines.append(line); lock.unlock()
    }

    /// 첫 변형의 락 시도 시각(L1)을 잰다. 조율기는 `acquireExclusive` 직전에 in-flight 미러를 켜므로,
    /// 미러가 처음 켜진 값이 곧 L1 이다. 폴러는 전용 스레드에서 1 ms 마다 읽고 2 초에 멈춘다.
    func startLockAttemptPoller(_ coord: MutationCoordinator) {
        let thread = Thread { [self] in
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                if let began = coord.clock.inFlightSince() {
                    stamp("L1", String(format: "began=%.6f", began.timeIntervalSince1970))
                    return
                }
                usleep(1000)
            }
            stamp("L1", "began=none")
        }
        thread.name = "cc-lane.test.diag-poller"
        thread.stackSize = 512 * 1024
        thread.start()
    }

    /// 이 프로세스를 `sample` 로 2 초 떠서, 호출 나무의 스레드 머리줄과 이 레포 모듈 프레임 가운데
    /// 표본 20 개 이상인 줄, 스택 꼭대기 요약을 stderr 로 낸다. 기동·대기·읽기는 모두 전용 스레드에서 하며, 쓰기는 표본
    /// 창이 끝난 뒤에만 한다.
    func startSampler() {
        let pid = getpid()
        let thread = Thread {
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("cc-lane-c13-sample-\(pid)-\(UUID().uuidString).txt").path
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            proc.arguments = [String(pid), "2", "1", "-mayDie", "-file", path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            let launched = Date().timeIntervalSince1970
            do { try proc.run() } catch {
                FileHandle.standardError.write(Data("CC_DIAG c13-sample launch-failed \(error)\n".utf8))
                return
            }
            proc.waitUntilExit()
            defer { try? FileManager.default.removeItem(atPath: path) }
            let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            let lines = text.components(separatedBy: "\n")
            var out = [String(format: "CC_DIAG c13-sample begin launched=%.6f rc=%d lines=%d",
                              launched, proc.terminationStatus, lines.count)]
            var inGraph = false
            var inTop = false
            for line in lines {
                if line.hasPrefix("Call graph") { inGraph = true; continue }
                if line.hasPrefix("Total number in stack") { inGraph = false }
                if line.hasPrefix("Sort by top of stack") { inTop = true }
                if line.hasPrefix("Binary Images") { inTop = false }
                if inTop { out.append("CC_SAMPLE top " + line); continue }
                guard inGraph else { continue }
                let isThreadHeader = line.hasPrefix("    ") && line.contains(" Thread_")
                    && line.dropFirst(4).first?.isNumber == true
                if isThreadHeader { out.append("CC_SAMPLE graph " + line); continue }
                let digits = line.drop { " +!:|".contains($0) }.prefix { $0.isNumber }
                if let count = Int(digits), count >= 20, line.contains("(in CCLaneKit") {
                    out.append("CC_SAMPLE graph " + line)
                }
            }
            out.append("CC_DIAG c13-sample end")
            FileHandle.standardError.write(Data((out.joined(separator: "\n") + "\n").utf8))
        }
        thread.name = "cc-lane.test.diag-sampler"
        thread.stackSize = 512 * 1024
        thread.start()
    }

    func emit() {
        let attempt = ProcessInfo.processInfo.environment["GITHUB_RUN_ATTEMPT"] ?? "-"
        lock.lock(); let snapshot = lines; lock.unlock()
        let body = snapshot.map { "\($0) pid=\(getpid()) attempt=\(attempt)" }.joined(separator: "\n") + "\n"
        FileHandle.standardError.write(Data(body.utf8))
    }
}
