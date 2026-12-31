import Testing
import Foundation
@testable import CCLaneKit

private struct GraceAuthorizer: NotificationAuthorizing {
    func authorizationStatus() async -> NotificationAuthorization { .authorized }
    func requestAuthorization() async -> Bool { false }
}

// 앱 시작과 잠자기 복귀 직후의 낡음 안내 유예. 실제 파일을 판독기로 읽어 상태에 반영하고, 시각은 고정된 시작 시각에
// 더한 값만 쓴다. 다음 판독 시각은 상태가 낸 간격으로 정하므로 실제로 기다리지 않는다.
@MainActor
@Suite(.offPool) struct UsagePublishGraceTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// 임시 디렉터리의 사용량 파일과 그것을 읽는 상태 하나.
    @MainActor
    private final class Bench {
        let state = EngineState(notifications: NotificationGate(authorizer: GraceAuthorizer()))
        private let directory: URL
        private let file: URL

        init() throws {
            directory = try presentationTemporaryDirectory()
            file = directory.appendingPathComponent("usage.json")
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }

        static func date(_ offset: TimeInterval) -> Date { start.addingTimeInterval(offset) }

        /// 시작에서 `offset` 초 지난 때에 발행한 파일을 쓴다.
        func publish(at offset: TimeInterval) throws {
            let written = Int(Self.date(offset).timeIntervalSince1970)
            let document = """
                {"schema":"cc-lane-usage v1","written_at_epoch":\(written),"publish_interval_s":60,
                 "accounts":[{"id":"a","windows":{"five_hour":{"utilization":0.4,"source":"oauth-usage",
                 "observed_at_epoch":\(written),"resets_at_epoch":\(written + 14_400)}}}]}
                """
            try Data(document.utf8).write(to: file)
        }

        /// 시작에서 `offset` 초 지난 때의 틱.
        func tick(at offset: TimeInterval) {
            let now = Self.date(offset)
            let usage = UsageSnapshotReader(path: file).read(now: now)
            state.applyTick(TickResult(usage: usage, keychain: .unlocked), at: now)
        }

        func nextCheck(at offset: TimeInterval) -> TimeInterval? {
            state.publishCheckInterval(at: Self.date(offset))
        }

        /// `offset` 부터 틱을 돌리고, 상태가 간격을 내는 동안 그 간격대로 이어 간다. 안내가 선 첫 시각과 마지막 틱의
        /// 시각을 돌려준다.
        func follow(from offset: TimeInterval) -> (noticeAt: TimeInterval?, lastAt: TimeInterval) {
            var at = offset
            var noticeAt: TimeInterval?
            tick(at: at)
            if state.showsStaleUsageNotice { noticeAt = at }
            // 간격이 줄지 않는 결함이 있어도 시험이 끝나도록 횟수를 묶는다.
            for _ in 0..<100 {
                guard let interval = nextCheck(at: at) else { break }
                at += interval
                tick(at: at)
                if noticeAt == nil, state.showsStaleUsageNotice { noticeAt = at }
            }
            return (noticeAt, at)
        }

        var fiveHour: WindowReading { state.usage.usage(for: "a").fiveHour }
    }

    private static let published = WindowReading.known(utilization: 0.4, resetsAtEpoch: 1_800_014_407)

    /// 발행 전: 파일이 없어도 상한 전까지 안내가 없고 5초마다 다시 읽는다.
    @Test func missingFileBeforeTheFirstPublishStaysQuiet() throws {
        let bench = try Bench()
        defer { bench.remove() }
        bench.state.beginPublishGrace(at: Self.start)
        for offset in stride(from: 0.0, through: 55, by: 5) {
            bench.tick(at: offset)
            #expect(bench.state.usageFileFailure == .fileMissing)
            #expect(!bench.state.showsStaleUsageNotice, "\(offset)")
            #expect(bench.nextCheck(at: offset) == 5, "\(offset)")
        }
        bench.tick(at: 59.5)
        #expect(!bench.state.showsStaleUsageNotice)
        #expect(bench.nextCheck(at: 59.5) == 0.5)
    }

    /// 발행 직후: 다음 확인이 사용량을 보이고 추가 확인이 멈추며, 상한이 지나도 안내가 없다.
    @Test func firstPublishShowsAtTheNextCheck() throws {
        let bench = try Bench()
        defer { bench.remove() }
        bench.state.beginPublishGrace(at: Self.start)
        bench.tick(at: 0)
        bench.tick(at: 5)
        #expect(bench.nextCheck(at: 5) == 5)
        try bench.publish(at: 7)
        bench.tick(at: 10)
        #expect(bench.fiveHour == Self.published)
        #expect(!bench.state.showsStaleUsageNotice)
        #expect(bench.nextCheck(at: 10) == nil)
        for offset in [30.0, 60, 90] {
            bench.tick(at: offset)
            #expect(!bench.state.showsStaleUsageNotice, "\(offset)")
        }
        #expect(bench.state.publishGrace == nil)
    }

    /// 발행 실패: 상한의 확인에서 안내가 서고 추가 확인이 멈춘다. 첫 판독이 5의 배수가 아닌 때여도 마지막 확인은
    /// 상한에 온다.
    @Test(arguments: [0.0, 2.5]) func failedPublishRaisesTheNoticeAtTheLimit(first: TimeInterval) throws {
        let bench = try Bench()
        defer { bench.remove() }
        bench.state.beginPublishGrace(at: Self.start)
        let run = bench.follow(from: first)
        #expect(run.noticeAt == 60)
        #expect(run.lastAt == 60)
        #expect(bench.state.publishGrace == nil)
    }

    /// 오래 꺼 둔 뒤: 한 시간 전 파일로 시작해도 안내가 없고, 새 파일이 오면 그대로 없다.
    @Test func oldFileAtLaunchWaitsForTheNewPublish() throws {
        let bench = try Bench()
        defer { bench.remove() }
        try bench.publish(at: -3600)
        bench.state.beginPublishGrace(at: Self.start)
        bench.tick(at: 0)
        #expect(bench.state.usageFileFailure == .fileStale)
        #expect(!bench.state.showsStaleUsageNotice)
        #expect(bench.nextCheck(at: 0) == 5)
        try bench.publish(at: 7)
        let run = bench.follow(from: 5)
        #expect(run.noticeAt == nil)
        #expect(bench.fiveHour == Self.published)
        bench.tick(at: 60)
        #expect(!bench.state.showsStaleUsageNotice)
    }

    /// 오래 꺼 둔 뒤 새 파일이 오지 않으면 상한에 안내가 선다.
    @Test func oldFileAtLaunchRaisesTheNoticeWithoutANewPublish() throws {
        let bench = try Bench()
        defer { bench.remove() }
        try bench.publish(at: -3600)
        bench.state.beginPublishGrace(at: Self.start)
        let run = bench.follow(from: 0)
        #expect(run.noticeAt == 60)
        #expect(run.lastAt == 60)
    }

    /// 시작 유예가 끝난 뒤 한 시간을 자고 깨어난 상태. 깨어난 때는 시작에서 3600초 뒤다.
    private static func wokenBench() throws -> Bench {
        let bench = try Bench()
        try bench.publish(at: 0)
        bench.state.beginPublishGrace(at: start)
        bench.tick(at: 60)
        #expect(bench.state.publishGrace == nil)
        bench.state.invalidateUsageOnWake(at: Bench.date(3600))
        #expect(bench.state.usageFileFailure == .invalidatedOnWake)
        #expect(bench.state.publishGrace == UsagePublishGrace(startedAt: Bench.date(3600)))
        return bench
    }

    /// 잠자기 복귀 직후: 옛 파일을 읽어도 안내가 없고, 새 파일이 오면 그대로 없다.
    @Test func wakeWaitsForTheNewPublish() throws {
        let bench = try Self.wokenBench()
        defer { bench.remove() }
        bench.tick(at: 3600)
        #expect(bench.state.usageFileFailure == .fileStale)
        #expect(!bench.state.showsStaleUsageNotice)
        #expect(bench.nextCheck(at: 3600) == 5)
        try bench.publish(at: 3604)
        bench.tick(at: 3605)
        #expect(bench.state.usageFileFailure == nil)
        #expect(bench.nextCheck(at: 3605) == nil)
        bench.tick(at: 3660)
        #expect(!bench.state.showsStaleUsageNotice)
    }

    /// 잠자기 복귀 뒤 새 파일이 오지 않으면 복귀에서 상한만큼 지난 때에 안내가 선다.
    @Test func wakeRaisesTheNoticeWithoutANewPublish() throws {
        let bench = try Self.wokenBench()
        defer { bench.remove() }
        let run = bench.follow(from: 3600)
        #expect(run.noticeAt == 3660)
        #expect(run.lastAt == 3660)
    }

    /// 유예 중에 다시 깨어나면 그때부터 새로 센다.
    @Test func wakingAgainRestartsTheGrace() throws {
        let bench = try Bench()
        defer { bench.remove() }
        bench.state.beginPublishGrace(at: Self.start)
        bench.state.invalidateUsageOnWake(at: Bench.date(40))
        bench.tick(at: 60)
        #expect(!bench.state.showsStaleUsageNotice)
        bench.tick(at: 100)
        #expect(bench.state.showsStaleUsageNotice)
    }

    /// 시작할 때 쓸 수 있던 파일이 유예 중에 낡아져도 상한까지 안내가 없다.
    @Test func fileTurningStaleWithinTheGraceStaysQuiet() throws {
        let bench = try Bench()
        defer { bench.remove() }
        try bench.publish(at: -170)
        bench.state.beginPublishGrace(at: Self.start)
        bench.tick(at: 0)
        #expect(bench.state.usageFileFailure == nil)
        #expect(bench.nextCheck(at: 0) == nil)
        bench.tick(at: 30)
        #expect(bench.state.usageFileFailure == .fileStale)
        #expect(!bench.state.showsStaleUsageNotice)
        #expect(bench.nextCheck(at: 30) == 5)
        bench.tick(at: 60)
        #expect(bench.state.showsStaleUsageNotice)
        #expect(bench.nextCheck(at: 60) == nil)
    }

    /// 유예가 끝난 뒤 쓰던 중에 발행이 멈추면, 파일이 문턱을 넘은 첫 틱에서 바로 안내가 선다.
    @Test func publishStoppingInUseRaisesTheNoticeAtOnce() throws {
        let bench = try Bench()
        defer { bench.remove() }
        bench.state.beginPublishGrace(at: Self.start)
        try bench.publish(at: 60)
        bench.tick(at: 60)
        #expect(bench.state.publishGrace == nil)
        bench.tick(at: 240)
        #expect(!bench.state.showsStaleUsageNotice)
        bench.tick(at: 241)
        #expect(bench.state.usageFileFailure == .fileStale)
        #expect(bench.state.showsStaleUsageNotice)
        #expect(bench.nextCheck(at: 241) == nil)
    }

    /// 유예 중에도 경로를 풀지 못한 안내와 등록 실패 줄은 바로 보인다.
    @Test func causesAPublishCannotFixShowDuringTheGrace() {
        let state = EngineState(notifications: NotificationGate(authorizer: GraceAuthorizer()))
        state.beginPublishGrace(at: Self.start)
        let usage = UsageSnapshotReader(path: nil).read(now: Self.start)
        state.applyTick(TickResult(usage: usage, keychain: .unlocked), at: Self.start)
        #expect(state.publishGrace != nil)
        #expect(state.usageFileFailure == .pathUnresolved)
        #expect(state.showsStaleUsageNotice)
        #expect(state.publishCheckInterval(at: Self.start) == nil)

        state.applyPublishAgentProblem("등록 실패")
        #expect(state.publishAgentProblem == "등록 실패")
        #expect(!state.showsStaleUsageNotice)
    }

    /// 기다리는 사유는 낡음 안내의 사유에서 경로 미해석만 뺀 것이다.
    @Test func awaitedReasonsAreTheStaleReasonsWithoutThePath() {
        #expect(UsagePublishGrace.awaitedReasons == EngineState.staleUsageReasons.subtracting([.pathUnresolved]))
    }

    /// 벽시계가 상한 이상 뒤로 가면 유예가 끝난 것으로 본다.
    @Test func clockGoingBackEndsTheGrace() {
        let grace = UsagePublishGrace(startedAt: Self.start)
        #expect(!grace.isOver(at: Bench.date(-59)))
        #expect(grace.nextCheck(after: .fileMissing, now: Bench.date(-59)) == 1)
        #expect(grace.isOver(at: Bench.date(-60)))
        #expect(grace.nextCheck(after: .fileMissing, now: Bench.date(-60)) == nil)
    }
}
