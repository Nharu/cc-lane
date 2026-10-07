import Foundation
import Testing
@testable import CCLaneKit

// 상주 루프의 시간 규칙. 원격 기한·진행 중 배치·한 호출·이중 시계·잠자기·원격 비용·원격 기억·수명 안
// 단조 주기를 잰다.

@Suite struct LoginFeedScheduleTests {
    private let trash = FixtureTrash()
    private typealias B = LoginFeedLedgerBytes

    private static let t0 = Date(timeIntervalSince1970: 1_900_000_000)
    private static var t0Ms: Int64 { loginMilliseconds(t0) }
    private static let schedule = LoginFeedSchedule(policy: LoginFeedFixture.policy)

    private func harness(_ names: [String] = ["a"], inner: (any LoginFeedJudging)? = nil,
                         startedAt: Int64? = nil, finishedAt: Int64? = nil) throws -> LoginFeedHarness {
        let ledger = startedAt == nil && finishedAt == nil
            ? nil : try B.data([], startedAt: startedAt, finishedAt: finishedAt)
        return try LoginFeedHarness(trash: trash, names: names, inner: inner,
                                    clocks: LoginFeedTestClocks(wall: LoginTestClock(Self.t0)), ledger: ledger)
    }

    private func depths(_ harness: LoginFeedHarness) -> [LoginProbeDepth] {
        harness.judge.batches.compactMap { $0.first?.depth }
    }

    // MARK: - 정책에서 유도

    @Test func periodsComeFromThePublishIntervalAndThePolicy() {
        #expect(LoginFeedSchedule.tick == .seconds(PublishSchedule.intervalSeconds))
        #expect(Self.schedule.spacing == LoginFeedFixture.policy.minRemoteSpacing)
        #expect(Self.schedule.batchDeadline == LoginFeedFixture.policy.batchDeadline)
        #expect(Self.schedule.unfinishedSpacing == .seconds(720))
    }

    // MARK: - P1 완료 + 간격

    @Test func finishedBatchOpensTheRemoteAfterSpacing() async throws {
        let marker = LoginFeedRemoteBatch(startedAt: Self.t0Ms - 1000, finishedAt: Self.t0Ms)
        #expect(Self.schedule.firstRemoteDeadline(marker: marker, loadedAt: Self.t0) == Self.t0.addingTimeInterval(600))

        let harness = try harness(startedAt: Self.t0Ms - 1000, finishedAt: Self.t0Ms)
        await harness.start()
        await harness.drain()
        for _ in 0..<8 {
            await harness.tick()
            await harness.drain()
        }
        harness.clocks.advance(59)
        await harness.tick()          // 599초
        await harness.drain()
        // 첫 배치는 조립 뒤 첫 틱(60초)에 시작한다.
        #expect(depths(harness).allSatisfy { $0 == .presence })
        #expect(depths(harness).count == 9)

        let exact = try self.harness(startedAt: Self.t0Ms - 1000, finishedAt: Self.t0Ms)
        await exact.start()
        await exact.drain()
        for _ in 0..<9 {
            await exact.tick()
            await exact.drain()
        }
        await exact.tick()            // 600초
        await exact.drain()
        #expect(depths(exact).last == .remote)
        #expect(depths(exact).dropLast().allSatisfy { $0 == .presence })
    }

    // MARK: - P2 끝나지 못한 배치

    @Test func unfinishedBatchWaitsSpacingPlusDeadline() {
        let started = LoginFeedRemoteBatch(startedAt: Self.t0Ms - 100_000, finishedAt: nil)
        #expect(Self.schedule.firstRemoteDeadline(marker: started, loadedAt: Self.t0)
                == Self.t0.addingTimeInterval(-100 + 720))
        // 앞 완료가 새 시작보다 앞이면 그 시작은 끝나지 못한 배치다.
        let restarted = LoginFeedRemoteBatch(startedAt: Self.t0Ms - 100_000, finishedAt: Self.t0Ms - 200_000)
        #expect(Self.schedule.firstRemoteDeadline(marker: restarted, loadedAt: Self.t0)
                == Self.t0.addingTimeInterval(-100 + 720))
        #expect(Self.schedule.firstRemoteDeadline(marker: LoginFeedRemoteBatch(), loadedAt: Self.t0)
                == Self.t0.addingTimeInterval(720))
        // 벽시계 기한은 적재 순간의 단조 값에 한 번 붙는다.
        #expect(Self.schedule.continuousDeadline(Self.t0.addingTimeInterval(620), loadedAt: Self.t0,
                                                 loadedContinuous: .seconds(50)) == .seconds(670))
    }

    // MARK: - P3 진행 중 배치

    @Test func batchInFlightBlocksANewBatchEvenPastTheDeadline() async throws {
        let harness = try harness(finishedAt: Self.t0Ms - 3_600_000)
        harness.judge.hold()
        await harness.start()
        await harness.tick()
        await harness.judge.entered(1)
        #expect(harness.judge.batches.count == 1)
        for _ in 0..<5 { await harness.tick() }
        #expect(harness.judge.batches.count == 1)
        #expect(harness.recorder.publishCount == 7)
        harness.judge.release()
        await harness.drain()
        #expect(harness.recorder.publishCount == 8, "완료 직후 다시 발행한다")
    }

    // MARK: - P4 한 호출

    @Test func remoteBatchCarriesEveryAccountInOneCall() async throws {
        let names = ["a", "b", "c"]
        let harness = try harness(names, finishedAt: Self.t0Ms - 3_600_000)
        await harness.begin()
        let batch = try #require(harness.judge.batches.first)
        #expect(batch.map(\.subject.id) == names)
        #expect(batch.allSatisfy { $0.depth == .remote })
        #expect(harness.judge.batches.count == 1)
    }

    // MARK: - P5 이중 시계

    @Test func eitherClockPassingATickPublishes() async throws {
        let harness = try harness()
        await harness.start()
        await harness.drain()
        var published = harness.recorder.publishCount

        let cases: [(wall: Double, continuous: Double)] = [(3600, 0), (-3600, 60), (0, 60)]
        for (wall, continuous) in cases {
            harness.clocks.advance(wall: wall, continuous: continuous, uptime: continuous)
            await harness.poll()
            await harness.drain()
            #expect(harness.recorder.publishCount > published, "벽 \(wall) 단조 \(continuous)")
            published = harness.recorder.publishCount
        }
        // 둘 다 틱 주기에 못 미치면 발행하지 않는다.
        harness.clocks.advance(wall: 59, continuous: 59, uptime: 59)
        await harness.poll()
        #expect(harness.recorder.publishCount == published)
    }

    // MARK: - P6 잠자기 뒤 깨움

    @Test func wakingFromSleepPublishesOnTheNextPoll() async throws {
        let harness = try harness()
        await harness.start()
        await harness.drain()
        let published = harness.recorder.publishCount
        harness.judge.hold()
        // 잠자는 동안 벽시계만 흐른 것으로 읽히는 경우.
        harness.clocks.advance(wall: 3600, continuous: 0, uptime: 0)
        await harness.poll()
        #expect(harness.recorder.publishCount == published + 1)
        #expect(harness.recorder.exits.isEmpty)
        harness.judge.release()
        await harness.drain()
    }

    // MARK: - P7 원격 비용

    @Test func oneHourOfTicksCostsAtMostSixRemoteCalls() async throws {
        let clock = LoginTestClock(Self.t0)
        let rig = LoginFeedFixture.rig(["a"], clock: clock)
        let harness = try LoginFeedHarness(trash: trash, names: ["a"], inner: rig.judge,
                                           clocks: LoginFeedTestClocks(wall: clock),
                                           ledger: try B.data([], finishedAt: Self.t0Ms - 3_600_000))
        await harness.start()
        await harness.drain()
        for _ in 0..<60 {
            await harness.tick()
            await harness.drain()
        }
        let calls = await rig.remote.calls.count
        #expect(calls >= 1)
        #expect(calls <= 6)
        #expect(depths(harness).filter { $0 == .remote }.count <= 6)
    }

    // MARK: - P8 presence 는 원격 기억을 지우지 않는다

    @Test func presenceTicksKeepTheRemoteMemory() async throws {
        let harness = try harness(finishedAt: Self.t0Ms - 3_600_000)
        await harness.begin()
        let remembered = try #require(try harness.ledger().entries["a"]?.record.lastRemoteAttemptAt)
        for _ in 0..<3 {
            await harness.tick()
            await harness.drain()
        }
        #expect(depths(harness) == [.remote, .presence, .presence, .presence])
        #expect(try harness.ledger().entries["a"]?.record.lastRemoteAttemptAt == remembered)
        let previous = try #require(harness.judge.batches.last?.first?.previous)
        #expect(previous.lastRemoteAttemptAt.map(loginMilliseconds) == remembered)
    }

    // MARK: - P9 수명 안 단조 주기

    @Test func remoteCadenceInsideALifetimeFollowsTheMonotonicClock() async throws {
        let harness = try harness(finishedAt: Self.t0Ms - 3_600_000)
        await harness.begin()
        #expect(depths(harness) == [.remote])
        harness.clocks.advance(wall: -3600, continuous: 599, uptime: 599)
        await harness.poll()
        await harness.drain()
        #expect(depths(harness) == [.remote, .presence])
        harness.clocks.advance(wall: 0, continuous: 60, uptime: 60)
        await harness.poll()
        await harness.drain()
        #expect(depths(harness) == [.remote, .presence, .remote])
    }

    // MARK: - 나이 창

    @Test func freshnessWindowIsInclusiveInMilliseconds() {
        #expect(LoginFeedSchedule.isFresh(observedAt: Self.t0Ms - 300_000, now: Self.t0))
        #expect(!LoginFeedSchedule.isFresh(observedAt: Self.t0Ms - 300_001, now: Self.t0))
        #expect(LoginFeedSchedule.isFresh(observedAt: Self.t0Ms, now: Self.t0))
        #expect(!LoginFeedSchedule.isFresh(observedAt: Self.t0Ms + 1, now: Self.t0))
    }
}
