import Foundation
import Testing
@testable import CCLaneKit

/// 앱 컨트롤러 생존 신호 파일. 쓰고 읽기, 손상 판정, 살아 있음의 시각 경계, 사용 불가의 상태 문자열.
@Suite(.offPool) struct BorrowControllerHeartbeatTests {
    private typealias F = BorrowPolicyFixture

    private let trash = FixtureTrash()
    private static let period = BorrowPolicyConfig.tickPeriodSeconds

    private func file() throws -> BorrowControllerHeartbeatFile {
        let directory = trash.track(FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-heartbeat-\(UUID().uuidString)", isDirectory: true))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return BorrowControllerHeartbeatFile(url: BorrowControllerHeartbeatFile.file(usageDirectory: directory))
    }

    private func plant(_ text: String, in heartbeat: BorrowControllerHeartbeatFile) throws {
        try Data(text.utf8).write(to: heartbeat.url)
    }

    /// 쓴 시각을 그대로 읽는다. 파일 이름은 사용량 디렉터리의 `borrow-controller.json` 이다.
    @Test func writtenTickIsReadBack() throws {
        let heartbeat = try file()
        #expect(heartbeat.url.lastPathComponent == "borrow-controller.json")
        heartbeat.beat(at: F.now)
        #expect(heartbeat.read() == .valid(tickedAt: F.now))
        heartbeat.beat(at: F.now + 30)
        #expect(heartbeat.read() == .valid(tickedAt: F.now + 30))
        let text = String(decoding: try Data(contentsOf: heartbeat.url), as: UTF8.self)
        #expect(text.contains(#""schema""#) && text.contains("cc-lane-borrow-controller v1"))
        #expect(text.contains(#""ticked_at_epoch""#))
    }

    /// 파일이 없으면 없음이다.
    @Test func missingFileIsAbsent() throws {
        let heartbeat = try file()
        #expect(heartbeat.read() == .absent)
        #expect(heartbeat.signal(now: F.now) == .absent)
        #expect(heartbeat.signal(now: F.now).state == "absent")
    }

    /// 파싱할 수 없거나 스키마·형이 맞지 않으면 손상이다. 모르는 키는 무시한다.
    @Test(arguments: [
        "not json",
        #"{"schema":"cc-lane-borrow-controller v2","ticked_at_epoch":100}"#,
        #"{"ticked_at_epoch":100}"#,
        #"{"schema":1,"ticked_at_epoch":100}"#,
        #"{"schema":"cc-lane-borrow-controller v1","ticked_at_epoch":"100"}"#,
        #"{"schema":"cc-lane-borrow-controller v1","ticked_at_epoch":1.5}"#,
        #"{"schema":"cc-lane-borrow-controller v1"}"#,
        #"["cc-lane-borrow-controller v1",100]"#,
    ])
    func mismatchedContentIsCorrupt(_ text: String) throws {
        let heartbeat = try file()
        try plant(text, in: heartbeat)
        #expect(heartbeat.read() == .corrupt)
        #expect(heartbeat.signal(now: F.now) == .corrupt)
        #expect(heartbeat.signal(now: F.now).state == "corrupt")
    }

    @Test func unknownKeysAreIgnored() throws {
        let heartbeat = try file()
        try plant(#"{"extra":true,"schema":"cc-lane-borrow-controller v1","ticked_at_epoch":100}"#, in: heartbeat)
        #expect(heartbeat.read() == .valid(tickedAt: 100))
    }

    /// 틱 주기 세 번까지 지난 신호는 살아 있고, 1초 넘으면 낡음이다.
    @Test func ageBoundaryIsThreeTickPeriods() {
        let tickedAt = F.now
        #expect(BorrowControllerSignal.judge(.valid(tickedAt: tickedAt), now: tickedAt) == .live)
        #expect(BorrowControllerSignal.judge(.valid(tickedAt: tickedAt), now: tickedAt + 3 * Self.period) == .live)
        let stale = BorrowControllerSignal.judge(.valid(tickedAt: tickedAt), now: tickedAt + 3 * Self.period + 1)
        #expect(stale == .stale(seconds: 3 * Self.period + 1))
        #expect(stale.state == "stale:\(3 * Self.period + 1)")
    }

    /// 틱 주기 한 번까지의 미래 시각은 살아 있고, 그보다 먼 미래는 음수 초의 낡음이다.
    @Test func futureBoundaryIsOneTickPeriod() {
        let now = F.now
        #expect(BorrowControllerSignal.judge(.valid(tickedAt: now + Self.period), now: now) == .live)
        let ahead = BorrowControllerSignal.judge(.valid(tickedAt: now + Self.period + 1), now: now)
        #expect(ahead == .stale(seconds: -(Self.period + 1)))
        #expect(ahead.state == "stale:-\(Self.period + 1)")
    }

    /// 살아 있는 신호에는 상태 문자열이 없다.
    @Test func liveSignalHasNoState() throws {
        let heartbeat = try file()
        heartbeat.beat(at: F.now)
        #expect(heartbeat.signal(now: F.now + 10) == .live)
        #expect(heartbeat.signal(now: F.now + 10).state == nil)
    }
}
