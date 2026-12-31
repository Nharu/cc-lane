import Testing
import Foundation
@testable import CCLaneKit

private struct FixedAuthorizer: NotificationAuthorizing {
    let status: NotificationAuthorization
    func authorizationStatus() async -> NotificationAuthorization { status }
    func requestAuthorization() async -> Bool { false }
}

/// 게시한 배너를 모으는 게시기 페이크.
private actor CollectingPoster: NotificationPosting {
    private(set) var posted: [NotificationContent] = []

    func post(_ content: NotificationContent) async {
        posted.append(content)
    }
}

// 표현 계층의 상태 파일 역할 반전 — 앱이 유일한 writer 이고, durable 만 되읽으며 derived 는
// export 전용이다. 그리고 잠자기 복귀의 사용량 무효화.
@MainActor
@Suite struct EngineStateTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let trash = FixtureTrash()

    private func state(_ status: NotificationAuthorization = .authorized) -> EngineState {
        EngineState(notifications: NotificationGate(authorizer: FixedAuthorizer(status: status)))
    }

    private func knownTick(_ utilization: Double = 0.4, keychain: KeychainLockDisplay = .unlocked) -> TickResult {
        TickResult(usage: UsageSnapshot(fileFailure: nil, accounts: [
            "a": AccountUsage(id: "a", fiveHour: .known(utilization: utilization, resetsAtEpoch: 1_800_003_600),
                              sevenDay: .resetElapsed, exhaustedUntilEpoch: nil, status: "allowed"),
        ]), keychain: keychain)
    }

    @Test func beforeFirstTickEverythingIsUnknown() {
        let s = state()
        #expect(s.usage.fileFailure == .notYetRead)
        #expect(s.health == .usageUnknown)
    }

    @Test func wakeInvalidatesCachedUsage() {
        let s = state()
        s.applyConfig(PolicyConfig(priorityByLane: ["cc": ["a"]], menuBarToggles: [:]))
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.health == .ok)
        s.invalidateUsageOnWake(at: Self.now)
        #expect(s.rows.allSatisfy { $0.usage.fiveHour == .unknown(.invalidatedOnWake) })
        #expect(s.health == .usageUnknown)
    }

    @Test func lockedKeychainOrConfigProblemDegradesHealth() {
        let s = state()
        s.applyTick(knownTick(keychain: .locked), at: Self.now)
        #expect(s.health == .degraded)
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.health == .ok)
        s.applyConfigProblem("설정을 읽지 못했습니다")
        #expect(s.health == .degraded)
        s.applyConfig(.empty)
        #expect(s.health == .ok)
    }

    // MARK: - 틱 침묵 구간

    /// 첫 `nil` 아닌 값이 구간을 열어 사건 하나를 내고, 구간 안에서는 더 내지 않으며, `nil` 이 구간을 닫는다.
    @Test func tickSilenceEpisodeOpensAndClosesOnce() {
        var episode = TickSilenceEpisode()
        #expect(episode.observe(nil) == nil)
        #expect(episode.observe(nil) == nil)
        let opened = episode.observe(.milliseconds(120_400))
        #expect(opened == .opened(elapsedSeconds: 120))
        #expect(episode.isOpen)
        #expect(episode.observe(.seconds(150)) == nil)
        #expect(episode.observe(.seconds(3600)) == nil)
        #expect(episode.observe(nil) == .closed)
        #expect(!episode.isOpen)
        #expect(episode.observe(nil) == nil)
        #expect(episode.observe(.seconds(120)) == .opened(elapsedSeconds: 120))
    }

    /// 사건 값이 남길 감사 행의 이름과 필드.
    @Test func tickSilenceEventsCarryTheirAuditRows() {
        let silent = TickSilenceEpisode.Event.opened(elapsedSeconds: 125).auditEvent
        #expect(silent.event == "scheduler_tick_silent")
        #expect(silent.fields == ["elapsed_seconds": .int(125)])
        let resumed = TickSilenceEpisode.Event.closed.auditEvent
        #expect(resumed.event == "scheduler_tick_resumed")
        #expect(resumed.fields.isEmpty)
    }

    /// 침묵 구간 동안 건강이 강등되고, 닫히면 돌아온다.
    @Test func tickSilenceDegradesHealthWhileOpen() {
        let s = state()
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.health == .ok)
        s.applyTickSilence(.opened(elapsedSeconds: 120))
        #expect(s.tickSilent)
        #expect(s.health == .degraded)
        s.applyTickSilence(.closed)
        #expect(!s.tickSilent)
        #expect(s.health == .ok)
    }

    // MARK: - 대화형 레인 알림

    private static func batch(_ notices: [LaneNotice], dropped: Int = 0) -> LaneNoticeBatch {
        LaneNoticeBatch(notices: notices, dropped: dropped)
    }

    private static func incident(_ kind: LatchKind = .rollbackStateUnknown) -> LatchIncident {
        LatchIncident(id: UUID(), kind: kind, evidenceKey: "e", latchedAt: now)
    }

    /// 레인 알림은 차용 목록과 따로 쌓여, 코어가 차용 목록을 바꿔 끼워도 남는다. 버린 수는 메뉴 줄 하나다.
    @Test func laneNoticesKeepTheirOwnList() {
        let s = state()
        s.applyMenuNotices([notice("b1", ago: 60)])
        s.applyLaneNotices(Self.batch([.interactive(.swapApplied(from: "a", to: "b")), .interactive(.noCandidate)],
                                      dropped: 2), now: Self.now)
        #expect(s.schedulerNotices.map(\.kind) == [.swapApplied, .swapHeld, .noticesDropped])
        #expect(s.schedulerNotices.last?.body?.contains("2건") == true)
        s.applyMenuNotices([])
        #expect(s.menuNotices.isEmpty)
        #expect(s.schedulerNotices.count == 3)
        #expect(s.allMenuNotices.count == 3)
        #expect(Set(s.schedulerNotices.map(\.id)).count == 3)
        #expect(s.health == .usageUnknown)
    }

    /// 레인 알림 목록은 상한을 넘으면 오래된 것부터 버린다.
    @Test func laneNoticeListIsBounded() {
        let s = state()
        let many = (0..<(EngineState.schedulerNoticeLimit + 5)).map { LaneNotice.interactive(.identityMismatch(slug: "s\($0)")) }
        s.applyLaneNotices(Self.batch(many), now: Self.now)
        #expect(s.schedulerNotices.count == EngineState.schedulerNoticeLimit)
        #expect(s.schedulerNotices.first?.body?.contains("s5 ") == true)
    }

    /// 조립 실패 알림은 레인 문제로 남아 건강을 강등하고 상태 줄이 그 사실을 말한다.
    @Test func runtimeUnavailableDegradesHealth() {
        let s = state()
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.health == .ok)
        s.applyLaneNotices(Self.batch([.runtimeUnavailable(reason: "legacy_field_rejected")]), now: Self.now)
        #expect(s.laneProblem?.contains("legacy_field_rejected") == true)
        #expect(s.health == .degraded)
        #expect(s.autoSwapStatusText.contains("조립하지 못함"))
    }

    /// 래치는 게이트 상태를 다시 읽어 정한다. 걸림 동안 해제 항목이 보이고 건강이 강등된다.
    @Test func latchFollowsTheGateState() {
        let s = state()
        var config = PolicyConfig.empty
        config.autoSwap = .enabled
        s.applyConfig(config)
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.autoSwapStatusText == "자동 스왑 켜짐")
        let incident = Self.incident()
        s.applyGateState(.engaged(incident, ongoingHere: false, persisted: true))
        #expect(s.latch == incident)
        #expect(s.health == .degraded)
        #expect(s.autoSwapStatusText.contains("정지"))
        s.applyGateState(.clear)
        #expect(s.latch == nil)
        #expect(s.health == .ok)
        s.applyGateState(.engaged(incident, ongoingHere: true, persisted: false))
        s.applyGateState(nil)
        #expect(s.latch == nil)
    }

    /// 설정이 끄거나 해석되지 않으면 상태 줄이 그렇게 말한다.
    @Test func autoSwapStatusFollowsTheSetting() {
        let s = state()
        var config = PolicyConfig.empty
        config.autoSwap = .disabled
        s.applyConfig(config)
        #expect(s.autoSwapStatusText == "자동 스왑 꺼짐(설정)")
        config.autoSwap = .invalid(.enabledNotABool)
        s.applyConfig(config)
        #expect(s.autoSwapStatusText == "자동 스왑 꺼짐(설정 오류)")
    }

    /// 키 없는 문서를 읽은 상태 줄은 꺼짐(설정)이고, 스위치와 동의가 든 문서는 켜짐이다. 첫 설정을 읽기 전에도 꺼짐이다.
    @Test func statusLineFollowsTheSwitchAndConsent() throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(AppLayout.configFileName)
        try Data(#"{"lanes":{"cc":{"pool":[{"slug":"a","priority":1}]}}}"#.utf8).write(to: url)
        let s = state()
        #expect(s.autoSwapStatusText == "자동 스왑 꺼짐(설정)")
        s.applyConfig(try PolicyConfigDocument(url: url).load())
        #expect(s.autoSwapStatusText == "자동 스왑 꺼짐(설정)")
        #expect(s.configProblem == nil)

        try FeatureSwitch(feature: .autoSwap, file: url).setEnabled(true)
        s.applyConfig(try PolicyConfigDocument(url: url).load())
        #expect(s.autoSwapStatusText == "자동 스왑 꺼짐(설정)")

        try FeatureConsent(file: url).record(.autoSwap, at: Self.now)
        s.applyConfig(try PolicyConfigDocument(url: url).load())
        #expect(s.autoSwapStatusText == "자동 스왑 켜짐")
    }

    /// 인벤토리에만 있는 계정은 틱 뒤 카드 목록에 확인 중으로 보인다. 다음 틱이 인벤토리를 싣지 않으면 빠진다.
    @Test func inventoryOnlyAccountShowsAsPendingAfterATick() throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let environment = try InventoryEnvironment.resolve(home: dir.path, xdgConfigHome: nil, xdgStateHome: nil)
        try FileManager.default.createDirectory(at: environment.inventoryDirectory, withIntermediateDirectories: true)
        try Data(InventoryFixture.document([
            InventoryFixture.account("a", environment.configDirPrefix + "a"),
            InventoryFixture.account("work2", environment.configDirPrefix + "work2"),
        ]).utf8).write(to: environment.inventoryFile)

        let s = state()
        var tick = knownTick()
        tick.inventoryAccounts = TickWork.inventoryAccounts(environment)
        s.applyTick(tick, at: Self.now)
        let pending = try #require(s.orderedAccountRows.first { $0.id == "work2" })
        #expect(pending.usagePending)
        #expect(s.orderedAccountRows.first { $0.id == "a" }?.usagePending == false)

        s.applyTick(knownTick(), at: Self.now)
        #expect(!s.rows.contains { $0.id == "work2" })
    }

    /// 해제 결과: 해제됨은 메뉴 항목만, 거부·실패는 메뉴와 배너, 래치 아님·낡은 사건은 아무것도 없다.
    @Test func latchReleaseResultsFollowTheirSurfaces() async {
        let poster = CollectingPoster()
        let s = EngineState(notifications: NotificationGate(authorizer: FixedAuthorizer(status: .authorized),
                                                            poster: poster))
        await s.notifications.checkAtLaunch()
        let id = UUID()
        s.applyLatchRelease(.notLatched, incident: id, now: Self.now)
        s.applyLatchRelease(.staleIncident(current: UUID()), incident: id, now: Self.now)
        #expect(s.schedulerNotices.isEmpty)
        #expect(s.bannerChain == nil)
        s.applyLatchRelease(.released, incident: id, now: Self.now)
        #expect(s.schedulerNotices.map(\.kind) == [.latchReleased])
        #expect(s.bannerChain == nil)
        s.applyLatchRelease(.refusedEvidencePersists(.stuckMutation), incident: id, now: Self.now)
        s.applyLatchRelease(.unreadableLatch, incident: id, now: Self.now)
        s.applyLatchRelease(.writeFailed, incident: id, now: Self.now)
        #expect(s.schedulerNotices.count == 4)
        await s.bannerChain?.value
        #expect(await poster.posted.map(\.title) == ["해제 거부", "해제 실패", "해제 실패"])
    }

    /// 메뉴 항목은 배출 즉시 붙고, 배너는 앞 묶음의 전달이 끝난 뒤 보낸다 — 묶음 순서대로 게시된다.
    @Test func bannersFollowTheChainInBatchOrder() async {
        let poster = CollectingPoster()
        let s = EngineState(notifications: NotificationGate(authorizer: FixedAuthorizer(status: .authorized),
                                                            poster: poster))
        await s.notifications.checkAtLaunch()
        let first = Self.incident()
        s.applyLaneNotices(Self.batch([.interactive(.latched(incident: first.id, kind: first.kind)),
                                       .interactive(.swapApplied(from: "a", to: "b"))]), now: Self.now)
        #expect(s.schedulerNotices.count == 2)
        s.applyLaneNotices(Self.batch([.tickSilent(elapsedSeconds: 130)]), now: Self.now)
        s.applyLaneNotices(Self.batch([.interactive(.swapRolledBack(target: "b"))]), now: Self.now)
        #expect(s.schedulerNotices.count == 4)
        await s.bannerChain?.value
        #expect(await poster.posted.map(\.identifier) == [
            "scheduler.latched.\(first.id.uuidString)", "scheduler.tick_silent", "scheduler.swap_rolled_back.b",
        ])
    }

    // MARK: - 리셋권 알림

    /// 주간 사용률이 `weekly` 인 계정 `f` 와 그 계정의 주간 리셋권 하나, 만료가 이틀 뒤.
    private static func resetPassTick(weekly: Double = 0.98, kind: ResetPassKind = .sevenDay) -> TickResult {
        let pass = ResetPass(id: "rp-00000001", account: "f", kind: kind, expiresAtEpoch: 1_800_172_800,
                             addedAtEpoch: 1_799_900_000, usedAtEpoch: nil, note: nil)
        return TickResult(usage: UsageSnapshot(fileFailure: nil, accounts: [
            "f": AccountUsage(id: "f", fiveHour: .known(utilization: 0.2, resetsAtEpoch: 1_800_003_600),
                              sevenDay: .known(utilization: weekly, resetsAtEpoch: 1_800_432_000),
                              exhaustedUntilEpoch: nil, status: nil),
        ]), keychain: .unlocked, resetPasses: .present(ResetPassRecord(passes: [pass])))
    }

    private static let resetPassIdentifiers = [
        "resetpass.press.rp-00000001.seven_day.1800432000", "resetpass.expiry.rp-00000001",
    ]

    /// 같은 식별자는 한 번만 낸다 — 다음 틱에도 조건이 서 있어도 다시 게시하지 않는다.
    @Test func resetPassAlertsAreDeliveredOnce() async {
        let poster = CollectingPoster()
        let s = EngineState(notifications: NotificationGate(authorizer: FixedAuthorizer(status: .authorized),
                                                            poster: poster))
        await s.notifications.checkAtLaunch()
        s.applyTick(Self.resetPassTick(), at: Self.now)
        await s.bannerChain?.value
        s.applyTick(Self.resetPassTick(), at: Self.now.addingTimeInterval(30))
        await s.bannerChain?.value
        #expect(await poster.posted.map(\.identifier) == Self.resetPassIdentifiers)
        #expect(s.resetPassLedger == Set(Self.resetPassIdentifiers))
        #expect(s.rows.first { $0.id == "f" }?.resetPassBadges == [.pressNow, .expiringSoon])
    }

    /// 권한을 받기 전에 선 알림도 장부에 적히고 리셋권을 계기로 안내를 연다. 그 알림은 다시 나가지 않는다.
    /// 주간 사용률은 경고 임계 아래로 두어 만료 임박 하나만 서게 한다.
    @Test func resetPassAlertsBeforeAuthorizationAreLedgered() async {
        let poster = CollectingPoster()
        let s = EngineState(notifications: NotificationGate(authorizer: FixedAuthorizer(status: .notDetermined),
                                                            poster: poster))
        await s.notifications.checkAtLaunch()
        s.applyTick(Self.resetPassTick(weekly: 0.5), at: Self.now)
        await s.bannerChain?.value
        #expect(s.resetPassLedger == ["resetpass.expiry.rp-00000001"])
        #expect(s.notifications.primingMoment == .resetPass)
        #expect(await poster.posted.isEmpty)
        s.applyTick(Self.resetPassTick(weekly: 0.5), at: Self.now.addingTimeInterval(30))
        await s.bannerChain?.value
        #expect(s.resetPassLedger == ["resetpass.expiry.rp-00000001"])
        #expect(await poster.posted.isEmpty)
    }

    /// 권한 상태를 확인하기 전의 틱은 알림을 장부에 적지 않는다. 확인 뒤의 틱이 식별자마다 한 번만 게시한다.
    @Test func resetPassAlertsWaitForTheLaunchPermissionCheck() async {
        let poster = CollectingPoster()
        let s = EngineState(notifications: NotificationGate(authorizer: FixedAuthorizer(status: .authorized),
                                                            poster: poster))
        s.applyTick(Self.resetPassTick(), at: Self.now)
        await s.bannerChain?.value
        #expect(s.resetPassLedger.isEmpty)
        #expect(await poster.posted.isEmpty)
        await s.notifications.checkAtLaunch()
        for offset in [5.0, 30] {
            s.applyTick(Self.resetPassTick(), at: Self.now.addingTimeInterval(offset))
            await s.bannerChain?.value
        }
        #expect(await poster.posted.map(\.identifier) == Self.resetPassIdentifiers)
        #expect(s.resetPassLedger == Set(Self.resetPassIdentifiers))
    }

    /// 기록이 없거나 읽지 못했으면 알림이 없다.
    @Test func noResetPassAlertsWithoutARecord() async {
        let s = state()
        await s.notifications.checkAtLaunch()
        for read in [ResetPassRead.absent, .unreadable(reason: "x")] {
            var tick = Self.resetPassTick()
            tick.resetPasses = read
            s.applyTick(tick, at: Self.now)
        }
        #expect(s.resetPassLedger.isEmpty)
        #expect(s.bannerChain == nil)
        #expect(s.rows.first { $0.id == "f" }?.resetPassLine == ResetPassPresentation.unreadableLine)
    }

    /// 첫 틱 전의 판정은 있음이라 지금 표시다. cc-cmds 가 없는 틱을 반영하면 판정이 없음이 되고, 종류를 모르는
    /// 리셋권의 요약 줄에 라우터 꼬리가 없다.
    @Test func ccCmdsAbsentTickDropsTheRouterTail() {
        let s = state()
        #expect(s.ccCmds == .present)
        var tick = Self.resetPassTick(weekly: 0.5, kind: .unknown)
        tick.ccCmds = .absent
        s.applyTick(tick, at: Self.now)
        #expect(s.ccCmds == .absent)
        let line = s.rows.first { $0.id == "f" }?.resetPassLine
        #expect(line?.hasSuffix(" \u{00B7} 모름") == true)
        #expect(line?.contains("라우터 미반영") == false)
    }

    /// 틱의 점유가 행의 실행 수로 닿고, 점유가 없는 틱을 반영하면 수를 모른다.
    @Test func occupancyRidesTheTickIntoTheRows() {
        let s = state()
        var tick = knownTick()
        tick.occupancy = ["a": 2, "elsewhere": 1]
        s.applyTick(tick, at: Self.now)
        #expect(s.rows.map(\.runnerCount) == [2])
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.occupancy == nil)
        #expect(s.rows.map(\.runnerCount) == [nil])
    }

    /// 다시 읽는 중인 계정이 행에 실리고, 틱을 반영해도 남으며, 빈 집합으로 바꾸면 내려간다.
    @Test func readRetryingRidesIntoTheRows() {
        let s = state()
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.rows.map(\.readRetrying) == [false])
        s.applyReadRetrying(["a", "elsewhere"])
        #expect(s.rows.map(\.readRetrying) == [true])
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.rows.map(\.readRetrying) == [true])
        s.applyReadRetrying([])
        #expect(s.rows.map(\.readRetrying) == [false])
    }

    /// 틱의 인벤토리가 행의 역할로 닿고, 인벤토리가 없는 틱을 반영하면 역할을 모른다.
    @Test func inventoryRidesTheTickIntoTheRowRoles() throws {
        let fixture = try InventoryFixture(trash: trash)
        try fixture.write(InventoryFixture.document([
            InventoryFixture.account("a", fixture.accountDirectory("a"), unattended: "enabled"),
        ]))
        let s = state()
        var tick = knownTick()
        tick.inventoryAccounts = try #require(TickWork.inventoryAccounts(fixture.environment))
        s.applyTick(tick, at: Self.now)
        #expect(s.rows.map(\.role) == [.unattended])
        #expect(s.derived(at: Self.now).accounts.map(\.monitorOnly) == [false])
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.inventoryAccounts == nil)
        #expect(s.rows.map(\.role) == [nil])
    }

    /// 같은 리셋권 기록으로 있음 → 없음 틱을 차례로 반영해도 알림 식별자가 같아 다시 나가지 않는다.
    @Test func resetPassAlertsAreNotRedeliveredWhenThePresenceFlips() async {
        let poster = CollectingPoster()
        let s = EngineState(notifications: NotificationGate(authorizer: FixedAuthorizer(status: .authorized),
                                                            poster: poster))
        await s.notifications.checkAtLaunch()
        var present = Self.resetPassTick(kind: .unknown)
        present.ccCmds = .present
        s.applyTick(present, at: Self.now)
        await s.bannerChain?.value
        let first = await poster.posted.map(\.identifier)
        #expect(!first.isEmpty)
        var absent = Self.resetPassTick(kind: .unknown)
        absent.ccCmds = .absent
        s.applyTick(absent, at: Self.now.addingTimeInterval(30))
        await s.bannerChain?.value
        #expect(s.ccCmds == .absent)
        #expect(await poster.posted.map(\.identifier) == first)
        #expect(s.resetPassLedger == Set(first))
    }

    private func notice(_ id: String, kind: MenuNotice.Kind = .borrowed, ago: TimeInterval) -> MenuNotice {
        MenuNotice(id: id, kind: kind, title: id, body: nil, postedAt: Self.now.addingTimeInterval(-ago))
    }

    private static let borrow = BorrowDisplay(
        stage: .borrowed, donorID: "u3", donorFiveHour: .known(utilization: 0.15, resetsAtEpoch: nil),
        homeResetsAt: now.addingTimeInterval(3600), homeResetWindow: .fiveHour, since: now.addingTimeInterval(-600),
        exhausted: false, publishOverdue: false)

    /// 이음매의 기본값은 전부 「차용 없음」이고, 설정자가 그대로 반영된다.
    @Test func seamDefaultsAreNoBorrowAndSettersApply() {
        let s = state()
        #expect(s.borrow == nil)
        #expect(s.menuNotices.isEmpty)
        #expect(s.interactiveAccountID == "cc")
        #expect(s.interactiveCardMode == .gauges)

        s.applyBorrowDisplay(Self.borrow)
        #expect(s.borrow == Self.borrow)
        #expect(s.interactiveCardMode == .borrowed(donorID: "u3"))
        s.applyBorrowDisplay(nil)
        #expect(s.borrow == nil)

        s.applyInteractiveAccountID("main")
        #expect(s.interactiveAccountID == "main")
        s.applyInteractiveAccountID("")
        #expect(s.interactiveAccountID == "cc")
        s.applyInteractiveAccountID("main")
        s.applyInteractiveAccountID(nil)
        #expect(s.interactiveAccountID == "cc")
    }

    /// 받은 목록 가운데 최신 셋만 보이고 나머지는 `외 n건` 으로 센다. 목록은 더해지지 않고 바뀐다.
    @Test func visibleNoticesAreTheNewestThree() {
        let s = state()
        s.applyMenuNotices([notice("c", ago: 300), notice("a", ago: 10), notice("e", ago: 3000),
                            notice("b", ago: 60), notice("d", ago: 900)])
        #expect(s.visibleMenuNotices.map(\.id) == ["a", "b", "c"])
        #expect(s.hiddenMenuNoticeCount == 2)
        s.applyMenuNotices([notice("z", ago: 1)])
        #expect(s.visibleMenuNotices.map(\.id) == ["z"])
        #expect(s.hiddenMenuNoticeCount == 0)
    }

    /// 제목은 대화형 계정의 5시간 창 하나이고, 차용이 걸리면 기증자 표지로 바뀐다.
    @Test func menuBarTitleFollowsInteractiveAccountThenBorrow() {
        let s = state()
        s.applyConfig(PolicyConfig(priorityByLane: ["cc": ["a"]], menuBarToggles: [:]))
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.menuBarTitle.text == "?")
        s.applyInteractiveAccountID("a")
        #expect(s.menuBarTitle.text == "40%")
        #expect(s.menuBarTitle.ring == .utilization(0.4))
        #expect(s.menuBarTitle.tone == .normal)
        s.applyBorrowDisplay(Self.borrow)
        #expect(s.menuBarTitle(now: Self.now, differentiateWithoutColor: false, fits: { _ in true }).text
            .hasPrefix("cc\u{2192}u3 15% \u{00B7} "))
    }

    /// 파일 전체가 쓸 수 없는 이유 가운데 발행기 쪽 원인만 낡음 안내를 세운다.
    @Test func staleUsageNoticeFollowsFileFailureReason() {
        let s = state()
        #expect(s.usageFileFailure == .notYetRead)
        #expect(!s.showsStaleUsageNotice)
        for reason in EngineState.staleUsageReasons {
            s.applyTick(TickResult(usage: .unusable(reason), keychain: .unlocked), at: Self.now)
            #expect(s.usageFileFailure == reason)
            #expect(s.showsStaleUsageNotice, "\(reason)")
        }
        s.applyTick(knownTick(), at: Self.now)
        #expect(s.usageFileFailure == nil)
        #expect(!s.showsStaleUsageNotice)
        s.invalidateUsageOnWake(at: Self.now)
        #expect(s.usageFileFailure == .invalidatedOnWake)
        #expect(!s.showsStaleUsageNotice)
    }

    private static func borrowReport(_ read: BorrowRecordRead, interactive: String? = "main") -> BorrowTickReport {
        BorrowTickReport(recordAtEnd: read, blocked: nil, newBorrowTriggerStood: false, steadyHold: nil,
                         donorFiveHour: BorrowWindowReading(utilizationBP: 1_500, resetsAtEpoch: nil), submitted: nil,
                         publishOverdue: false, lockBusySkipped: false, homeResetsAtEpoch: nil, homeResetWindow: nil,
                         interactiveAccountID: interactive)
    }

    private static let borrowedRecord = BorrowRecordRead.valid(BorrowRecord(
        phase: .borrowed(.steady), laneConfigDir: "/acct/cc",
        donor: BorrowRecordDonor(id: "u3", configDir: "/acct/u3", group: []), triggerWindow: .fiveHour,
        homeWindows: .unknown, home: "cc", sinceEpoch: 1_799_999_400, nonce: "n1", writtenAtEpoch: 1_799_999_400,
        notBeforeEpoch: nil, attempt: 0))

    /// `applyBorrow` 는 설정자 셋으로 표시를 바꾸고 배너 묶음을 게이트에 넘긴다. 게시된 배너는 최근 알림에 없다.
    @Test func applyBorrowGoesThroughTheSettersAndTheGate() async {
        let poster = CollectingPoster()
        let s = EngineState(notifications: NotificationGate(authorizer: FixedAuthorizer(status: .authorized),
                                                            poster: poster))
        await s.notifications.checkAtLaunch()
        await s.applyBorrow(Self.borrowReport(Self.borrowedRecord), now: Self.now)
        #expect(s.borrow?.stage == .borrowed)
        #expect(s.borrow?.donorID == "u3")
        #expect(s.borrow?.donorFiveHour == .known(utilization: 0.15, resetsAtEpoch: nil))
        #expect(s.interactiveAccountID == "main")
        #expect(await poster.posted.map(\.identifier) == ["borrow.borrowed.n1"])
        #expect(s.menuNotices.isEmpty)

        // 보고가 없으면 메뉴 상태는 그대로다.
        await s.applyBorrow(nil, now: Self.now.addingTimeInterval(30))
        #expect(s.borrow?.stage == .borrowed)
        #expect(s.interactiveAccountID == "main")
        #expect(await poster.posted.count == 1)

        await s.applyBorrow(Self.borrowReport(.absent, interactive: nil), now: Self.now.addingTimeInterval(60))
        #expect(s.borrow == nil)
        #expect(s.interactiveAccountID == "cc")
    }

    /// 권한 전의 사건은 게시되지 않고 최근 알림에 가며, 그 묶음이 차용 계기의 안내를 연다.
    @Test func applyBorrowBeforePermissionListsTheEvents() async {
        let poster = CollectingPoster()
        let s = EngineState(notifications: NotificationGate(authorizer: FixedAuthorizer(status: .notDetermined),
                                                            poster: poster))
        await s.notifications.checkAtLaunch()
        await s.applyBorrow(Self.borrowReport(Self.borrowedRecord), now: Self.now)
        #expect(s.menuNotices.map(\.id) == ["borrowed.n1"])
        #expect(s.notifications.phase == .priming)
        #expect(s.notifications.primingMoment == .borrowEvent)
        #expect(await poster.posted.isEmpty)
    }

    /// 배선 불가는 배너 없는 최근 알림 하나다.
    @Test func wiringUnavailableSetsOneNotice() {
        let s = state()
        s.applyBorrowWiringUnavailable(now: Self.now)
        s.applyBorrowWiringUnavailable(now: Self.now.addingTimeInterval(30))
        #expect(s.menuNotices.map(\.kind) == [.wiringUnavailable])
    }

#if DEBUG
    /// 픽스처가 걸려 있으면 차용 보고도 보이는 것을 바꾸지 않는다.
    @Test func fixturePinsTheSceneAgainstBorrowReports() async {
        let s = state()
        s.applyFixture(.notices, now: Self.now)
        let pinnedNotices = s.menuNotices
        await s.applyBorrow(Self.borrowReport(Self.borrowedRecord), now: Self.now)
        s.applyBorrowWiringUnavailable(now: Self.now)
        #expect(s.borrow == nil)
        #expect(s.menuNotices == pinnedNotices)
        #expect(s.interactiveAccountID == "cc")
    }

    /// 픽스처가 걸리면 그 장면이 보이고, 이후의 틱·설정·이음매 설정자는 보이는 것을 바꾸지 않는다.
    @Test func fixturePinsTheSceneAgainstTicksAndSetters() {
        let s = state()
        s.applyReadRetrying(["u3"])
        s.applyFixture(.borrowed, now: Self.now)
        #expect(s.readRetrying.isEmpty)
        let pinned = s.menuBarTitle(now: Self.now, differentiateWithoutColor: false, fits: { _ in true })
        #expect(pinned.text.hasPrefix("cc\u{2192}u3 "))
        #expect(s.borrow?.stage == .borrowed)
        #expect(s.lastTickAt != nil)
        let pinnedNotices = s.menuNotices

        s.applyTick(knownTick(), at: Self.now.addingTimeInterval(30))
        s.applyConfig(.empty)
        s.applyBorrowDisplay(nil)
        s.applyMenuNotices([notice("x", ago: 1)])
        s.applyInteractiveAccountID("other")
        s.applyReadRetrying(["u3"])
        s.invalidateUsageOnWake(at: Self.now)
        #expect(s.readRetrying.isEmpty)
        #expect(s.menuBarTitle(now: Self.now, differentiateWithoutColor: false, fits: { _ in true }) == pinned)
        #expect(s.borrow?.stage == .borrowed)
        #expect(s.menuNotices == pinnedNotices)
        #expect(!s.menuNotices.contains { $0.id == "x" })
        #expect(s.interactiveAccountID == "cc")
        #expect(s.rows.contains { $0.id == "u3" })
    }

    /// 픽스처를 걸면 앞서 건 발행 유예가 사라지고, 걸린 동안에는 시작도 복귀도 유예를 걸지 않는다.
    @Test func fixtureHoldsNoPublishGrace() {
        let s = state()
        s.beginPublishGrace(at: Self.now)
        #expect(s.publishGrace == UsagePublishGrace(startedAt: Self.now))
        s.applyFixture(.borrowed, now: Self.now)
        #expect(s.publishGrace == nil)
        s.beginPublishGrace(at: Self.now)
        #expect(s.publishGrace == nil)
        s.invalidateUsageOnWake(at: Self.now)
        #expect(s.publishGrace == nil)
        #expect(s.publishCheckInterval(at: Self.now) == nil)
    }
#endif

    private func sortTick(a: Double, b: Double) -> TickResult {
        TickResult(usage: UsageSnapshot(fileFailure: nil, accounts: [
            "a": AccountUsage(id: "a", fiveHour: .known(utilization: 0.1, resetsAtEpoch: nil),
                              sevenDay: .known(utilization: a, resetsAtEpoch: nil), exhaustedUntilEpoch: nil,
                              status: "allowed"),
            "b": AccountUsage(id: "b", fiveHour: .known(utilization: 0.1, resetsAtEpoch: nil),
                              sevenDay: .known(utilization: b, resetsAtEpoch: nil), exhaustedUntilEpoch: nil,
                              status: "allowed"),
        ]), keychain: .unlocked)
    }

    /// 기준이 담긴 설정을 받으면 그 순서이고, 사용률을 바꾼 틱 뒤 다음 읽기에서 순서가 바로 바뀐다.
    @Test func orderedRowsFollowTheConfiguredSortAndTheLatestTick() {
        let s = state()
        var config = PolicyConfig(priorityByLane: ["other": ["a", "b"]], menuBarToggles: [:])
        config.accountSort = .weeklyRoom
        s.applyConfig(config)
        #expect(s.accountSort == .weeklyRoom)
        s.applyTick(sortTick(a: 0.8, b: 0.2), at: Self.now)
        #expect(s.orderedAccountRows.map(\.id) == ["b", "a"])
        s.applyTick(sortTick(a: 0.1, b: 0.6), at: Self.now.addingTimeInterval(30))
        #expect(s.orderedAccountRows.map(\.id) == ["a", "b"])
    }

    /// 파일에 쓴 기준을 새 상태가 읽으면 같은 순서다 — 재시작 뒤에도 유지된다.
    @Test func savedSortOrderSurvivesRelaunch() throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(AppLayout.configFileName)
        try Data(#"{"lanes":{"other":{"pool":[{"slug":"a","priority":1},{"slug":"b","priority":2}]}}}"#.utf8).write(to: url)
        let before = state()
        before.applyConfig(try PolicyConfigDocument(url: url).setAccountSort(.weeklyRoom))
        before.applyTick(sortTick(a: 0.8, b: 0.2), at: Self.now)

        let relaunched = state()
        relaunched.applyConfig(try PolicyConfigDocument(url: url).load())
        relaunched.applyTick(sortTick(a: 0.8, b: 0.2), at: Self.now)
        #expect(relaunched.accountSort == .weeklyRoom)
        #expect(relaunched.orderedAccountRows.map(\.id) == ["b", "a"])
        #expect(relaunched.orderedAccountRows.map(\.id) == before.orderedAccountRows.map(\.id))
    }

    @Test func applyAccountSortChangesTheOrder() {
        let s = state()
        s.applyConfig(PolicyConfig(priorityByLane: ["other": ["a", "b"]], menuBarToggles: [:]))
        s.applyTick(sortTick(a: 0.8, b: 0.2), at: Self.now)
        #expect(s.accountSort == .id)
        #expect(s.orderedAccountRows.map(\.id) == ["a", "b"])
        s.applyAccountSort(.weeklyRoom)
        #expect(s.accountSort == .weeklyRoom)
        #expect(s.orderedAccountRows.map(\.id) == ["b", "a"])
        s.applyAccountSort(.id)
        #expect(s.orderedAccountRows.map(\.id) == ["a", "b"])
    }

    /// derived 는 세 상태를 섞지 않고 내보내며, unknown 창에는 수치를 싣지 않는다.
    @Test func derivedExportSeparatesKnownResetAndUnknown() async throws {
        let s = state(.denied)
        await s.notifications.checkAtLaunch()
        s.applyConfig(PolicyConfig(priorityByLane: ["cc": ["a", "b"]], menuBarToggles: ["b": false]))
        s.applyTick(knownTick(1.2), at: Self.now)
        let derived = s.derived(at: Self.now)
        let a = try #require(derived.accounts.first { $0.id == "a" })
        #expect(a.fiveHour.state == "known")
        #expect(a.fiveHour.utilization == 1.2)
        #expect(a.sevenDay.state == "reset_elapsed")
        let b = try #require(derived.accounts.first { $0.id == "b" })
        #expect(b.fiveHour.state == "unknown")
        #expect(b.fiveHour.utilization == nil)
        #expect(b.fiveHour.unknownReason == UsageUnknownReason.accountAbsent.rawValue)
        #expect(!b.showInMenuBar)
        #expect(derived.health == "ok")
        #expect(derived.notificationsDenied)
    }

    /// 앱이 쓴 상태 파일에서 되읽히는 것은 durable 뿐이다. derived 는 되읽기 API 가 없어 이전
    /// 실행의 health 가 부활하지 않는다.
    @Test func stateFileRoundTripsOnlyDurable() throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = EngineEnv(vaultRoot: dir, runStateRoot: dir, laneConfigRoots: [:])
        let store = StateStore<AppDurableState, AppDerivedState>(path: env.vault.stateFile)
        #expect(try store.loadDurable() == nil)

        let s = state()
        s.applyConfigProblem("설정을 읽지 못했습니다")
        let durable = AppDurableState.initial.launched(at: Self.now)
        try store.write(durable: durable, derived: s.derived(at: Self.now))

        #expect(try store.loadDurable() == durable)
        let raw = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: env.vault.stateFile))
            as? [String: Any])
        #expect(Set(raw.keys) == ["schema", "durable", "derived"])
        #expect((raw["derived"] as? [String: Any])?["health"] as? String == "degraded")

        let relaunched = try #require(try store.loadDurable()).launched(at: Self.now.addingTimeInterval(60))
        #expect(relaunched.launchCount == 2)
    }
}
