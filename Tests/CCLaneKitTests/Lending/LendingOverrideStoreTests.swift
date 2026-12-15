import Foundation
import Testing
@testable import CCLaneKit

/// 대여 덮어쓰기 파일과 `cc-lane lending` 코어. 모든 경로가 임시 홈 아래다.
@Suite(.offPool) struct LendingOverrideStoreTests {
    private let trash = FixtureTrash()
    private static let now = Int64(UsageFixture.nowEpoch)

    private func store(_ fixture: UsageFixture) -> LendingOverrideStore {
        LendingOverrideStore(file: fixture.environment.lendingOverrideFile)
    }

    private func writeRaw(_ fixture: UsageFixture, _ text: String) throws {
        let file = fixture.environment.lendingOverrideFile
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    // MARK: 판독과 기록

    @Test func absentFileIsAuto() throws {
        let fixture = try UsageFixture(trash: trash)
        #expect(store(fixture).read() == .auto)
    }

    @Test func overrideFileLivesBesideTheInventory() throws {
        let fixture = try UsageFixture(trash: trash)
        #expect(fixture.environment.lendingOverrideFile.deletingLastPathComponent().path
                    == fixture.environment.inventory.inventoryFile.deletingLastPathComponent().path)
        #expect(fixture.environment.lendingOverrideFile.lastPathComponent == "lending.json")
        #expect(fixture.environment.lendingStateFile.deletingLastPathComponent().path
                    == fixture.environment.usageFile.deletingLastPathComponent().path)
    }

    @Test func writtenOverridesReadBackWithMode600() throws {
        let fixture = try UsageFixture(trash: trash)
        let store = store(fixture)
        try store.writeOpen(untilEpoch: Self.now + 3600, setAtEpoch: Self.now)
        #expect(store.read() == .open(untilEpoch: Self.now + 3600, setAtEpoch: Self.now))
        let attributes = try FileManager.default.attributesOfItem(atPath: store.file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        try store.writeClose(setAtEpoch: Self.now + 1)
        #expect(store.read() == .close(setAtEpoch: Self.now + 1))

        try store.remove()
        #expect(store.read() == .auto)
        try store.remove()
        #expect(store.read() == .auto)
    }

    @Test func brokenOrUnknownFilesAreUnreadable() throws {
        let fixture = try UsageFixture(trash: trash)
        let cases = [
            "{",
            "[]",
            "{\"schema\": \"cc-lane-lending v2\", \"mode\": \"close\", \"set_at_epoch\": 1}",
            "{\"mode\": \"close\", \"set_at_epoch\": 1}",
            "{\"schema\": \"cc-lane-lending v1\", \"mode\": \"open\", \"set_at_epoch\": 1}",
            "{\"schema\": \"cc-lane-lending v1\", \"mode\": \"open\", \"until_epoch\": \"9\", \"set_at_epoch\": 1}",
            "{\"schema\": \"cc-lane-lending v1\", \"mode\": \"close\"}",
            "{\"schema\": \"cc-lane-lending v1\", \"mode\": \"auto\", \"set_at_epoch\": 1}",
        ]
        for text in cases {
            try writeRaw(fixture, text)
            let read = store(fixture).read()
            guard case .unreadable = read else {
                Issue.record("읽혀서는 안 된다: \(text) → \(read)"); continue
            }
            #expect(read.modeToken == "close", "\(text)")
        }
    }

    @Test func expiredOpenReadsAsAuto() throws {
        let fixture = try UsageFixture(trash: trash)
        try store(fixture).writeOpen(untilEpoch: Self.now, setAtEpoch: Self.now - 600)
        let read = store(fixture).read()
        #expect(read == .open(untilEpoch: Self.now, setAtEpoch: Self.now - 600))
        #expect(read.effective(now: Self.now) == .auto)
        #expect(read.effective(now: Self.now - 1) == read)
    }

    // MARK: 기한과 기간

    @Test func openDeadlineIsTheEarliestBound() {
        typealias S = LendingOverrideStore
        let far = Double(Self.now + 100_000)
        #expect(S.openDeadline(now: Self.now, requestedSeconds: nil, sevenDayResetEpoch: far)
                    == .until(Self.now + 43_200))
        #expect(S.openDeadline(now: Self.now, requestedSeconds: 3600, sevenDayResetEpoch: far)
                    == .until(Self.now + 3600))
        #expect(S.openDeadline(now: Self.now, requestedSeconds: 90_000, sevenDayResetEpoch: far)
                    == .until(Self.now + 43_200))
        #expect(S.openDeadline(now: Self.now, requestedSeconds: nil, sevenDayResetEpoch: Double(Self.now) + 500.9)
                    == .until(Self.now + 500))
        #expect(S.openDeadline(now: Self.now, requestedSeconds: nil, sevenDayResetEpoch: nil) == .resetUnknown)
        #expect(S.openDeadline(now: Self.now, requestedSeconds: nil, sevenDayResetEpoch: .nan) == .resetUnknown)
        #expect(S.openDeadline(now: Self.now, requestedSeconds: nil, sevenDayResetEpoch: Double(Self.now) + 0.5)
                    == .notAfterNow)
    }

    @Test func durationsParseHoursMinutesAndSeconds() {
        typealias S = LendingOverrideStore
        #expect(S.parseDuration("8h") == 28_800)
        #expect(S.parseDuration("90m") == 5400)
        #expect(S.parseDuration("1h30m") == 5400)
        #expect(S.parseDuration("45s") == 45)
        #expect(S.parseDuration("1h1m1s") == 3661)
        for bad in ["", "0h", "h", "1h1h", "1.5h", "-1h", "1d", "1234567890s", "8", "1h 30m", "8H", "0h0m"] {
            #expect(S.parseDuration(bad) == nil, "\(bad)")
        }
    }

    // MARK: 명령 코어

    /// 대여 등록 인벤토리와 수집 상태를 쓰고 한 번 발행해 둔 임시 홈.
    private func enrolled(ccWeeklyResetIn: Int64 = 86_400) throws -> UsageFixture {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeLendingInventory()
        try fixture.writeLendingCollection(ccWeeklyResetIn: ccWeeklyResetIn)
        try fixture.publisher(sources: fixture.lendingSources()).publishOnce(now: UsageFixture.now)
        return fixture
    }

    /// 즉시 발행 자리. 가짜 원천으로 같은 시각에 한 번 발행하고 종료 0 을 낸다.
    private func publish(_ fixture: UsageFixture) -> () -> Int32 {
        {
            do {
                try fixture.publisher(sources: fixture.lendingSources()).publishOnce(now: UsageFixture.now)
                return 0
            } catch {
                return 1
            }
        }
    }

    @Test func writeVerbsNeverTouchTheInventory() throws {
        let fixture = try enrolled()
        let before = try Data(contentsOf: fixture.environment.inventory.inventoryFile)
        let core = LendingCommandCore(environment: fixture.environment)
        #expect(core.open(requestedSeconds: nil, now: Self.now, publish: publish(fixture)).exitCode == 0)
        #expect(core.close(now: Self.now, publish: publish(fixture)).exitCode == 0)
        #expect(core.auto(publish: publish(fixture)).exitCode == 0)
        #expect(core.status(now: Self.now).exitCode == 0)
        #expect(try Data(contentsOf: fixture.environment.inventory.inventoryFile) == before)
    }

    /// 강제 열기는 다른 조건으로 닫혀 있어도 종료 0 이고, 새 결정의 state·reason 을 낸다.
    @Test func openReportsTheRefreshedDecisionEvenWhenClosed() throws {
        let fixture = try enrolled()
        let report = LendingCommandCore(environment: fixture.environment)
            .open(requestedSeconds: nil, now: Self.now, publish: publish(fixture))
        #expect(report.exitCode == 0)
        #expect(report.err.isEmpty)
        #expect(report.out == ["lending 덮어쓰기: open until_epoch=\(Self.now + 43_200)",
                               "lending: state=closed reason=history-short account=cc"])
        let lending = try #require(try fixture.publishedLending("cc"))
        #expect(LendingCommandCore.token(lending.get("mode")) == "open")
        #expect(LendingCommandCore.token(lending.get("until_epoch")) == String(Self.now + 43_200))
    }

    @Test func openRefusesWithoutAKnownReset() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeLendingInventory()
        var published = false
        let report = LendingCommandCore(environment: fixture.environment)
            .open(requestedSeconds: nil, now: Self.now, publish: { published = true; return 0 })
        #expect(report.exitCode == 1)
        #expect(report.err.first?.hasPrefix("cc-lane: 거부: lending-reset-unknown") == true)
        #expect(!published)
        #expect(LendingOverrideStore(file: fixture.environment.lendingOverrideFile).read() == .auto)
    }

    @Test func openRefusesWithoutAnEnrolledAccount() throws {
        let fixture = try UsageFixture(trash: trash)
        let work = try fixture.account("work", org: UsageFixture.orgA)
        try fixture.writeInventory([("work", work)])
        let report = LendingCommandCore(environment: fixture.environment)
            .open(requestedSeconds: 3600, now: Self.now, publish: { 0 })
        #expect(report.exitCode == 1)
        #expect(report.err.first?.hasPrefix("cc-lane: 거부: lending-not-enrolled") == true)
    }

    /// 즉시 발행이 거부되면 덮어쓰기는 남고, 그 사실과 발행의 종료 코드를 낸다.
    @Test func refusedPublishKeepsTheOverride() throws {
        let fixture = try enrolled()
        let report = LendingCommandCore(environment: fixture.environment).close(now: Self.now, publish: { 1 })
        #expect(report.exitCode == 1)
        #expect(report.out == ["lending 덮어쓰기: close"])
        #expect(report.err == ["cc-lane: 덮어쓰기는 남았고 결정은 갱신되지 않았다 — 상주 발행이 다음 주기에 읽는다"])
        #expect(LendingOverrideStore(file: fixture.environment.lendingOverrideFile).read() == .close(setAtEpoch: Self.now))
    }

    /// 즉시 발행의 종료 4 도 다른 0 아닌 종료와 같다 — 문서가 쓰였더라도 결정을 내지 않고 그 코드를 돌려준다.
    @Test func publishExitFourIsARefusedPublish() throws {
        let fixture = try enrolled()
        let refresh = publish(fixture)
        let report = LendingCommandCore(environment: fixture.environment).close(now: Self.now, publish: {
            _ = refresh()
            return 4
        })
        #expect(report.exitCode == 4)
        #expect(report.out == ["lending 덮어쓰기: close"])
        #expect(report.err == ["cc-lane: 덮어쓰기는 남았고 결정은 갱신되지 않았다 — 상주 발행이 다음 주기에 읽는다"])
    }

    @Test func statusShowsTheDecisionAndItsParts() throws {
        let fixture = try enrolled()
        let report = LendingCommandCore(environment: fixture.environment).status(now: Self.now)
        #expect(report.exitCode == 0)
        #expect(report.out.first == "덮어쓰기: auto")
        #expect(report.out.contains("lending: state=closed reason=history-short account=cc mode=auto"))
        #expect(report.out.contains("5시간: u5=1250 bp / 상한 5000"))
        #expect(report.out.contains("대여 임대: lent_live=0"))
        #expect(report.out.contains("net_armed=true donor_ready=true"))
        #expect(report.out.contains("트립와이어: trip_until_epoch=-"))
        #expect(!report.out.contains(LendingCommandCore.pWaivedWarning))
    }

    /// 리셋 15시간 안의 강제 열기는 P 를 면제하고, status 가 그것을 경고한다.
    @Test func statusWarnsWhenPIsWaived() throws {
        let fixture = try enrolled(ccWeeklyResetIn: 10 * 3600)
        let core = LendingCommandCore(environment: fixture.environment)
        let open = core.open(requestedSeconds: 3600, now: Self.now, publish: publish(fixture))
        #expect(open.out.last == "lending: state=open reason=- account=cc")
        let status = core.status(now: Self.now)
        #expect(status.out.first == "덮어쓰기: open until_epoch=\(Self.now + 3600)")
        #expect(status.out.contains("keep: 1500 bp = P 0 + M 1500 (r=50 bp/h source=floor) ceiling=8500 lendable=4000"))
        #expect(status.out.last == LendingCommandCore.pWaivedWarning)
    }

    @Test func statusWithoutADecisionSaysClosed() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeLendingInventory()
        let report = LendingCommandCore(environment: fixture.environment).status(now: Self.now)
        #expect(report.out == ["덮어쓰기: auto", "lending: 닫힘(결정 없음) account=cc"])
    }

    /// 상태 줄의 5시간 줄. 한도 없음이면 상한을 적용하지 않는다고 내고, 기본(거짓)이면 지금 문구다.
    @Test func statusLinesNameTheFiveHourLimitState() {
        var lending = JSONObject()
        lending.set("state", .mint("open"))
        let limited = LendingCommandCore.statusLines(lending, fiveHourUtilization: 0.6, account: "cc")
        #expect(limited[2] == "5시간: u5=6000 bp / 상한 5000")
        let unlimited = LendingCommandCore.statusLines(lending, fiveHourUtilization: 0.6, account: "cc",
                                                       fiveHourUnlimited: true)
        #expect(unlimited[2] == "5시간: 한도 없음 (상한 적용 안 함)")
        #expect(unlimited.count == limited.count)
        #expect(LendingCommandCore.statusLines(lending, fiveHourUtilization: nil, account: "cc",
                                               fiveHourUnlimited: true)[2] == "5시간: 한도 없음 (상한 적용 안 함)")
    }

    /// 발행본 판독은 행의 `five_hour_limit.state` 가 `unlimited` 일 때만 한도 없음으로 옮긴다.
    @Test func publishedRowReadsTheFiveHourLimitState() throws {
        let fixture = try UsageFixture(trash: trash)
        let file = fixture.environment.usageFile
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
            {"schema":"cc-lane-usage v1","written_at_epoch":\(Self.now),"publish_interval_s":60,"accounts":[
              {"id":"a","five_hour_limit":{"state":"unlimited","source":"manual"},"lending":{"state":"open"}},
              {"id":"b","five_hour_limit":{"state":"limited","source":"auto"}},
              {"id":"c","five_hour_limit":{"state":"unknown","source":"auto"}},
              {"id":"d"}]}
            """.utf8).write(to: file)
        let flags = ["a", "b", "c", "d"].map { LendingPublishedRow.read(usageFile: file, id: $0)?.fiveHourUnlimited }
        #expect(flags == [true, false, false, false])
    }

    @Test func statusNamesAnUnreadableOverride() throws {
        let fixture = try enrolled()
        try writeRaw(fixture, "{")
        let report = LendingCommandCore(environment: fixture.environment).status(now: Self.now)
        #expect(report.out.first == "덮어쓰기: 읽을 수 없음 — 닫힘(override-unreadable)")
    }
}
