import Testing
import Foundation
@testable import CCLaneKit

/// 사용량 판독. 같은 바이트를 앱 판독기(`UsageSnapshotReader`, 시험 타깃에는 심볼릭 링크로 컴파일된다)와
/// Kit 판독기·규칙에 넣어 창마다 알려짐·리셋 지남·모름의 분류가 같은지 본다. Kit 에만 있는 규칙
/// (깨어남, 미래 날짜)은 공유 픽스처의 시각을 그 규칙에 닿지 않게 두고 따로 시험한다.
@Suite struct ReservedUsageReaderParityTests {
    private let trash = FixtureTrash()
    private static let now: Double = 1_700_000_000
    /// 패리티 비교에서는 깨어남이 파일보다 앞선다.
    private static let wakeBeforeFile: Double = now - 3600

    /// 비교 단위. 모름의 이유는 두 판독기가 이름을 달리 붙이므로 비교하지 않는다.
    private enum Class: Equatable {
        case known(Double, Double?)
        case resetElapsed
        case unknown
    }

    private static func app(_ reading: WindowReading) -> Class {
        switch reading {
        case .known(let utilization, let resetsAt): return .known(utilization, resetsAt)
        case .resetElapsed: return .resetElapsed
        case .unknown: return .unknown
        }
    }

    private static func kit(_ usage: WindowUsage) -> Class {
        switch usage {
        case .known(let utilization, let resetsAt): return .known(utilization, resetsAt)
        case .resetElapsed: return .resetElapsed
        case .unknown: return .unknown
        }
    }

    private static func window(_ fields: String) -> String { "{\(fields)}" }

    private static func file(writtenAgo: Double = 10, interval: String = "60", accounts: String) -> String {
        #"{"schema":"cc-lane-usage v1","written_at_epoch":\#(now - writtenAgo),"publish_interval_s":\#(interval),"accounts":\#(accounts)}"#
    }

    private static let windows = """
        [
          {"id":"fresh","config_dir":"/acct/fresh","org_hash":"g1","login":"ok",
           "windows":{"five_hour":{"utilization":0.42,"resets_at_epoch":\(now + 600),"observed_at_epoch":\(now - 60),"source":"oauth-usage"},
                      "seven_day":{"utilization":1.07,"observed_at_epoch":\(now - 1800),"source":"oauth-usage"}}},
          {"id":"stale","windows":{"five_hour":{"utilization":0.1,"observed_at_epoch":\(now - 1801),"source":"oauth-usage"},
                                   "seven_day":{"utilization":0.1,"resets_at_epoch":\(now - 1),"observed_at_epoch":\(now - 9000),"source":"oauth-usage"}}},
          {"id":"sources","windows":{"five_hour":{"utilization":0.1,"observed_at_epoch":\(now - 5),"source":"api"},
                                     "seven_day":{"utilization":0.1,"observed_at_epoch":\(now - 5)}}},
          {"id":"legacy","windows":{"five_hour":{"utilization":0.1,"observed_at_epoch":\(now - 5),"source":"tracker"}}},
          {"id":"shapes","windows":{"five_hour":null,"seven_day":"0.5"}},
          {"id":"numbers","windows":{"five_hour":{"utilization":true,"observed_at_epoch":\(now - 5),"source":"oauth-usage"},
                                     "seven_day":{"utilization":0.3,"observed_at_epoch":false,"source":"oauth-usage"}}},
          {"id":"missing-utilization","windows":{"five_hour":{"observed_at_epoch":\(now - 5),"source":"oauth-usage"}}},
          {"id":"no-windows"},
          {"id":"","windows":{"five_hour":{"utilization":0.9,"observed_at_epoch":\(now - 5),"source":"oauth-usage"}}},
          "not an object",
          {"id":"dup","windows":{"five_hour":{"utilization":0.2,"observed_at_epoch":\(now - 5),"source":"oauth-usage"}}},
          {"id":"dup","windows":{"five_hour":{"utilization":0.8,"observed_at_epoch":\(now - 5),"source":"oauth-usage"}}}
        ]
        """

    private static let ids = ["fresh", "stale", "sources", "legacy", "shapes", "numbers", "missing-utilization", "no-windows",
                              "dup", "", "absent"]

    private func assertParity(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let data = Data(text.utf8)
        let snapshot = UsageSnapshotReader.decode(data, now: Date(timeIntervalSince1970: Self.now))
        let facts = ReservedUsageReader.decode(data)
        for id in Self.ids {
            let appUsage = snapshot.usage(for: id)
            let row = facts.account(id: id)
            for kind in UsageWindowKind.allCases {
                let appReading = kind == .fiveHour ? appUsage.fiveHour : appUsage.sevenDay
                let kitUsage = UsageRules.usage(row, kind, in: facts, now: Self.now, wakeEpoch: Self.wakeBeforeFile)
                #expect(Self.app(appReading) == Self.kit(kitUsage), "id \(id) \(kind)", sourceLocation: sourceLocation)
            }
        }
    }

    // MARK: - 패리티

    @Test func windowClassificationMatchesAppReader() {
        assertParity(Self.file(accounts: Self.windows))
    }

    @Test(arguments: [
        "not json",
        "[]",
        #"{"schema":"cc-lane-usage v2","written_at_epoch":1699999990,"publish_interval_s":60,"accounts":[]}"#,
        #"{"written_at_epoch":1699999990,"publish_interval_s":60,"accounts":[]}"#,
        #"{"schema":"cc-lane-usage v1","publish_interval_s":60,"accounts":[]}"#,
        #"{"schema":"cc-lane-usage v1","written_at_epoch":1699999990,"accounts":[]}"#,
        #"{"schema":"cc-lane-usage v1","written_at_epoch":1699999990,"publish_interval_s":0,"accounts":[]}"#,
        #"{"schema":"cc-lane-usage v1","written_at_epoch":1699999990,"publish_interval_s":-60,"accounts":[]}"#,
        #"{"schema":"cc-lane-usage v1","written_at_epoch":true,"publish_interval_s":60,"accounts":[]}"#,
        #"{"schema":"cc-lane-usage v1","written_at_epoch":1699999990,"publish_interval_s":60,"accounts":{}}"#,
        #"{"schema":"cc-lane-usage v1","written_at_epoch":1699999990,"publish_interval_s":60}"#,
    ])
    func fileFailuresMatchAppReader(_ text: String) {
        assertParity(text)
    }

    @Test func staleFileMatchesAppReader() {
        assertParity(Self.file(writtenAgo: 181, accounts: Self.windows))
        assertParity(Self.file(writtenAgo: 180, accounts: Self.windows))
    }

    @Test func fixtureIsNotAllUnknown() {
        let facts = ReservedUsageReader.decode(Data(Self.file(accounts: Self.windows).utf8))
        let fresh = facts.account(id: "fresh")
        #expect(UsageRules.usage(fresh, .fiveHour, in: facts, now: Self.now, wakeEpoch: Self.wakeBeforeFile)
                == .known(utilization: 0.42, resetsAt: Self.now + 600))
        #expect(UsageRules.usage(facts.account(id: "stale"), .sevenDay, in: facts, now: Self.now,
                                 wakeEpoch: Self.wakeBeforeFile) == .resetElapsed)
        #expect(UsageRules.usage(facts.account(id: "dup"), .fiveHour, in: facts, now: Self.now,
                                 wakeEpoch: Self.wakeBeforeFile) == .known(utilization: 0.8, resetsAt: nil))
        // `tracker` 는 이제 TTL 없는 출처다 — 갓 관측한 창도 모름이다.
        #expect(Self.kit(UsageRules.usage(facts.account(id: "legacy"), .fiveHour, in: facts, now: Self.now,
                                          wakeEpoch: Self.wakeBeforeFile)) == .unknown)
    }

    // MARK: - Kit 전용 규칙

    /// 날것 epoch 를 그대로 넘긴다 — 정책이 자기 시계로 규칙을 다시 적용한다.
    @Test func rawEpochsArePassedThrough() {
        let facts = ReservedUsageReader.decode(Data(Self.file(accounts: Self.windows).utf8))
        guard case .present(let writtenAt, let interval, _) = facts else {
            Issue.record("유효한 파일이다")
            return
        }
        #expect(writtenAt == Self.now - 10)
        #expect(interval == 60)
        let row = facts.account(id: "fresh")
        #expect(row?.configDir == "/acct/fresh")
        #expect(row?.orgHash == "g1")
        #expect(row?.login == "ok")
        #expect(row?.fiveHour == .observed(WindowObservation(utilization: 0.42, resetsAtEpoch: Self.now + 600,
                                                             observedAtEpoch: Self.now - 60, source: "oauth-usage")))
    }

    /// 시작은 깨어남이다. 깨어남 이후에 쓰인 파일이 아니면 모든 창이 모름이다.
    @Test func fileWrittenAtOrBeforeWakeIsUnknown() {
        let facts = ReservedUsageReader.decode(Data(Self.file(accounts: Self.windows).utf8))
        let writtenAt = Self.now - 10
        #expect(UsageRules.fileFailure(facts, now: Self.now, wakeEpoch: writtenAt) == .writtenBeforeWake)
        #expect(UsageRules.fileFailure(facts, now: Self.now, wakeEpoch: writtenAt - 0.001) == nil)
        #expect(UsageRules.usage(facts.account(id: "fresh"), .fiveHour, in: facts, now: Self.now, wakeEpoch: writtenAt)
                == .unknown(.writtenBeforeWake))
    }

    @Test func fileFromTheFutureIsUnknown() {
        let beyond = ReservedUsageReader.decode(Data(Self.file(writtenAgo: -61, accounts: Self.windows).utf8))
        #expect(UsageRules.fileFailure(beyond, now: Self.now, wakeEpoch: 0) == .fileFromFuture)
        let within = ReservedUsageReader.decode(Data(Self.file(writtenAgo: -60, accounts: Self.windows).utf8))
        #expect(UsageRules.fileFailure(within, now: Self.now, wakeEpoch: 0) == nil)
    }

    @Test func observationFromTheFutureIsUnknown() {
        let future = WindowFacts.observed(WindowObservation(utilization: 0.1, resetsAtEpoch: nil,
                                                            observedAtEpoch: Self.now + 61, source: "oauth-usage"))
        #expect(UsageRules.classify(future, now: Self.now) == .unknown(.observedInFuture))
        let edge = WindowFacts.observed(WindowObservation(utilization: 0.1, resetsAtEpoch: nil,
                                                          observedAtEpoch: Self.now + 60, source: "oauth-usage"))
        #expect(UsageRules.classify(edge, now: Self.now) == .known(utilization: 0.1, resetsAt: nil))
    }

    /// `five_hour_limit.state` 가 `unlimited` 인 행만 참이다. 키가 없거나 객체가 아니거나 다른 값이면 거짓이고,
    /// 창의 분류는 그 키와 상관없이 앱 판독기와 같다.
    @Test func fiveHourUnlimitedReadsOnlyTheUnlimitedState() {
        let text = Self.file(accounts: """
            [
              {"id":"fresh","windows":{"five_hour":{"utilization":0,"resets_at_epoch":\(Self.now + 18_000),"observed_at_epoch":\(Self.now - 5),"source":"oauth-usage"},
                                       "seven_day":{"utilization":0.3,"observed_at_epoch":\(Self.now - 5),"source":"oauth-usage"}},
               "five_hour_limit":{"state":"unlimited","source":"manual"}},
              {"id":"stale","windows":{"five_hour":null},"five_hour_limit":{"state":"unlimited","source":"auto"}},
              {"id":"sources","five_hour_limit":{"state":"limited","source":"auto"}},
              {"id":"shapes","five_hour_limit":{"state":"unknown","source":"auto"}},
              {"id":"numbers","five_hour_limit":"unlimited"},
              {"id":"missing-utilization","five_hour_limit":{"state":true,"source":"manual"}},
              {"id":"no-windows"}
            ]
            """)
        let facts = ReservedUsageReader.decode(Data(text.utf8))
        let flags = ["fresh", "stale", "sources", "shapes", "numbers", "missing-utilization", "no-windows"]
            .map { facts.account(id: $0)?.fiveHourUnlimited }
        #expect(flags == [true, true, false, false, false, false, false])
        assertParity(text)
    }

    /// 새 키가 없는 기존 픽스처의 모든 행은 거짓이다.
    @Test func rowsWithoutTheLimitKeyReadLimited() {
        let facts = ReservedUsageReader.decode(Data(Self.file(accounts: Self.windows).utf8))
        for id in Self.ids {
            #expect(facts.account(id: id)?.fiveHourUnlimited != true, "id \(id)")
        }
    }

    // MARK: - 파일 입출력

    @Test func missingAndOversizeFilesAreUnusable() throws {
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        let file = root.appendingPathComponent("usage.json")
        #expect(ReservedUsageReader(usageFile: file).read() == .unusable(.fileUnavailable))

        try Data(count: ReservedUsageReader.readLimit + 1).write(to: file)
        #expect(ReservedUsageReader(usageFile: file).read() == .unusable(.fileOversize))

        try Data(Self.file(accounts: Self.windows).utf8).write(to: file)
        #expect(ReservedUsageReader(usageFile: file).read() == ReservedUsageReader.decode(Data(Self.file(accounts: Self.windows).utf8)))
    }
}
