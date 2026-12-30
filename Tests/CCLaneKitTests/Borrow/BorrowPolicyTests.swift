import Foundation
import Testing
@testable import CCLaneKit

/// 차용 정책의 순수 표. 트리거 이력, 후보, 반환 조건, 강제와 체인, 차용 판단, 인터록, 증인 술어.
@Suite struct BorrowPolicyTests {
    typealias F = BorrowPolicyFixture

    private static let now = F.now
    private static let reset = F.reset

    /// cc 행 하나짜리 판독. 다섯 시간 창만 채운다.
    private static func cc(writtenAt: Int64, utilization: Double?, observed: Double, org: String? = "home",
                           resets: Double? = reset, interval: Int64? = 60) -> BorrowUsageSnapshot {
        F.snapshot(writtenAt: writtenAt, interval: interval, [
            F.row("cc", org: org, five: F.window(utilization, observed: observed, resets: resets), seven: nil),
        ])
    }

    /// 판독 하나를 그 발행 5초 뒤에 이력에 먹인다. 문턱은 홈 트리거의 것이다.
    @discardableResult
    private static func feed(_ history: inout BorrowTriggerHistory, _ snapshot: BorrowUsageSnapshot,
                             at now: Int64? = nil) -> BorrowTriggerOutcome {
        let at = now ?? (snapshot.writtenAtEpoch ?? Self.now) + 5
        return history.observe(snapshot, row: snapshot.ccRow(laneConfigDir: nil), now: at,
                               confirm: BorrowPolicyConfig.homeConfirm)
    }

    // MARK: - T1 발행 정체성

    @Test func samePublicationIsNotReevaluated() {
        var history = BorrowTriggerHistory()
        let first = Self.cc(writtenAt: Self.now, utilization: 1.0, observed: Double(Self.now - 10))
        let outcome = Self.feed(&history, first)
        #expect(!outcome.saturated.isEmpty)
        // 같은 W 에 다른 내용이 와도 처음 결과 그대로다 — 다시 평가하지 않는다.
        let sameW = Self.cc(writtenAt: Self.now, utilization: 0.1, observed: Double(Self.now - 5))
        #expect(Self.feed(&history, sameW, at: Self.now + 20) == outcome)
        #expect(history.held?.windows[.fiveHour]?.utilization == 1.0)
    }

    @Test func regressingPublicationDropsHeldSample() {
        var history = BorrowTriggerHistory()
        Self.feed(&history, Self.cc(writtenAt: Self.now, utilization: 0.95, observed: Double(Self.now - 10)))
        #expect(history.held != nil)
        // W 가 뒤로 간 발행. 아는 창이 없으므로 새 A 도 되지 않는다.
        Self.feed(&history, Self.cc(writtenAt: Self.now - 10, utilization: nil, observed: Double(Self.now - 20)),
                  at: Self.now + 30)
        #expect(history.held == nil)
    }

    // MARK: - T2 파일 신선도

    @Test(arguments: [(Int64(179), true), (180, true), (181, false)])
    func fileAgeBoundary(age: Int64, triggers: Bool) {
        var history = BorrowTriggerHistory()
        let snapshot = Self.cc(writtenAt: Self.now - age, utilization: 1.0, observed: Double(Self.now - age))
        let outcome = Self.feed(&history, snapshot, at: Self.now)
        #expect(outcome.isTriggered == triggers)
        if !triggers { #expect(history.held == nil) }
    }

    @Test(arguments: [Int64?.none, 0, -60])
    func unknownIntervalIsUnknown(interval: Int64?) {
        var history = BorrowTriggerHistory()
        let snapshot = Self.cc(writtenAt: Self.now, utilization: 1.0, observed: Double(Self.now - 1), interval: interval)
        #expect(!Self.feed(&history, snapshot).isTriggered)
        #expect(history.held == nil)
    }

    @Test func staleFileClearsHistory() {
        var history = BorrowTriggerHistory()
        Self.feed(&history, Self.cc(writtenAt: Self.now, utilization: 0.95, observed: Double(Self.now - 10)))
        #expect(history.held != nil)
        Self.feed(&history, Self.cc(writtenAt: Self.now, utilization: 0.95, observed: Double(Self.now - 10)),
                  at: Self.now + 181)
        #expect(history.held == nil)
    }

    // MARK: - T3 창의 앎

    @Test func windowKnowledgeBoundaries() {
        let now = Self.now
        #expect(BorrowPolicy.known(F.window(0.5, observed: Double(now - 180)), now: now, horizon: 180) != nil)
        #expect(BorrowPolicy.known(F.window(0.5, observed: Double(now - 181)), now: now, horizon: 180) == nil)
        #expect(BorrowPolicy.known(F.window(0.5, observed: Double(now), resets: Double(now)), now: now, horizon: 180) == nil)
        #expect(BorrowPolicy.known(F.window(0.5, observed: Double(now), resets: Double(now + 1)), now: now, horizon: 180) != nil)
        #expect(BorrowPolicy.known(F.window(0.5, observed: Double(now), resets: nil), now: now, horizon: 180) == nil)
        #expect(BorrowPolicy.known(F.window(nil, observed: Double(now)), now: now, horizon: 180) == nil)
    }

    /// 차용이 쓰는 창 앎은 관측 나이를 `oauth-usage` 출처 TTL(1800초)로 잰다. 수집기가 계정마다 600–1200초
    /// 간격으로 관측하므로, 발행 지평(180초)보다 오래된 관측 사이의 창도 안다.
    @Test(arguments: [(Int64(240), true), (360, true), (1800, true), (1801, false)])
    func windowKnowledgeUsesTheSourceTTL(age: Int64, known: Bool) {
        let now = Self.now
        #expect(BorrowPolicyConfig.windowAgeSeconds == 1800)
        #expect((BorrowPolicy.known(F.window(0.5, observed: Double(now - age)), now: now) != nil) == known)
    }

    // MARK: - T4 단발

    @Test func knownSaturatedWindowTriggersOnce() {
        var history = BorrowTriggerHistory()
        let outcome = Self.feed(&history, Self.cc(writtenAt: Self.now, utilization: 1.0, observed: Double(Self.now - 30)))
        #expect(outcome.saturated == [.fiveHour: Self.reset])
        #expect(outcome.triggerWindow == .fiveHour)
    }

    @Test func staleSaturatedObservationDoesNotTrigger() {
        var history = BorrowTriggerHistory()
        let outcome = Self.feed(&history, Self.cc(writtenAt: Self.now, utilization: 1.0, observed: Double(Self.now - 1796)),
                                at: Self.now + 5)
        #expect(!outcome.isTriggered)
    }

    // MARK: - T5 두 발행 확인

    private static func sample(writtenAt: Int64, utilization: Double, observed: Double, org: String?,
                               resets: Double = reset) -> BorrowSample {
        BorrowSample(writtenAtEpoch: writtenAt, orgHash: org,
                     windows: [.fiveHour: BorrowKnownWindow(utilization: utilization, observedAtEpoch: observed,
                                                            resetsAtEpoch: resets)])
    }

    private static func confirms(_ a: BorrowSample, _ b: BorrowSample) -> Bool {
        BorrowPolicy.confirms(a: a.windows[.fiveHour]!, b: b.windows[.fiveHour]!, previous: a, current: b, horizon: 180,
                              threshold: BorrowPolicyConfig.homeConfirm.fiveHour)
    }

    @Test func twoPublicationConfirmationNeedsAllSixConditions() {
        let t = Self.now
        let a = Self.sample(writtenAt: t - 60, utilization: 0.92, observed: Double(t - 90), org: "o")
        let b = Self.sample(writtenAt: t, utilization: 0.93, observed: Double(t - 30), org: "o")
        #expect(Self.confirms(a, b))
        // 하나씩 깬다.
        #expect(!Self.confirms(Self.sample(writtenAt: t - 60, utilization: 0.89, observed: Double(t - 90), org: "o"), b))
        #expect(!Self.confirms(a, Self.sample(writtenAt: t, utilization: 0.89, observed: Double(t - 30), org: "o")))
        #expect(!Self.confirms(a, Self.sample(writtenAt: t - 60, utilization: 0.93, observed: Double(t - 30), org: "o")))
        #expect(!Self.confirms(a, Self.sample(writtenAt: t, utilization: 0.93, observed: Double(t - 90), org: "o")))
        #expect(!Self.confirms(a, Self.sample(writtenAt: t, utilization: 0.93, observed: Double(t - 30), org: "p")))
        #expect(!Self.confirms(a, Self.sample(writtenAt: t, utilization: 0.93, observed: Double(t - 30), org: nil)))
        #expect(!Self.confirms(Self.sample(writtenAt: t - 60, utilization: 0.92, observed: Double(t - 90), org: nil),
                               Self.sample(writtenAt: t, utilization: 0.93, observed: Double(t - 30), org: nil)))
        #expect(!Self.confirms(a, Self.sample(writtenAt: t, utilization: 0.93, observed: Double(t - 30), org: "o",
                                              resets: Self.reset + 121)))
        #expect(!Self.confirms(a, Self.sample(writtenAt: t, utilization: 0.93, observed: Double(t - 30), org: "o",
                                              resets: Self.reset + 18000)))
        #expect(!Self.confirms(Self.sample(writtenAt: t - 181, utilization: 0.92, observed: Double(t - 200), org: "o"), b))
    }

    /// 같은 창 인스턴스의 리셋은 발행마다 1초 미만으로 흔들린다. 허용 안의 차는 확인하고, 허용 밖이나 다음
    /// 인스턴스(5시간 뒤)는 확인하지 않는다.
    @Test(arguments: [(1.0, true), (0.255, true), (-0.206, true), (0.826, true), (120.0, true), (-120.0, true),
                      (121.0, false), (-121.0, false), (18000.0, false)])
    func resetJitterTolerance(delta: Double, confirms: Bool) {
        let t = Self.now
        let a = Self.sample(writtenAt: t - 60, utilization: 0.92, observed: Double(t - 90), org: "o")
        let b = Self.sample(writtenAt: t, utilization: 0.93, observed: Double(t - 30), org: "o",
                            resets: Self.reset + delta)
        #expect(Self.confirms(a, b) == confirms)
    }

    @Test func confirmationThroughHistory() {
        var history = BorrowTriggerHistory()
        let t = Self.now
        #expect(!Self.feed(&history, Self.cc(writtenAt: t - 60, utilization: 0.92, observed: Double(t - 90))).isTriggered)
        let outcome = Self.feed(&history, Self.cc(writtenAt: t, utilization: 0.93, observed: Double(t - 30)))
        #expect(outcome.confirmed == [.fiveHour: Self.reset])
        #expect(outcome.saturated.isEmpty)
    }

    @Test func echoPairDoesNotConfirm() {
        var history = BorrowTriggerHistory()
        let t = Self.now
        Self.feed(&history, Self.cc(writtenAt: t - 60, utilization: 0.95, observed: Double(t - 70)))
        // 같은 관측이 다음 발행에 다시 실렸다.
        #expect(!Self.feed(&history, Self.cc(writtenAt: t, utilization: 0.95, observed: Double(t - 70))).isTriggered)
    }

    /// 발행 주기의 여러 배 간격으로 새 관측이 오는 발행열. 관측 사이 발행마다 같은 관측이 다시 실리고(나이
    /// 181초 이상 포함), 새 관측이 실린 첫 발행이 직전 발행의 표본과 두 발행 확인을 이룬다.
    @Test(arguments: [Int64(300), 360])
    func confirmationAcrossCollectionInterval(interval: Int64) {
        var history = BorrowTriggerHistory()
        let t = Self.now
        let first = Double(t - interval - 10)
        var publish = t - interval
        while publish < t {
            #expect(!Self.feed(&history, Self.cc(writtenAt: publish, utilization: 0.95, observed: first)).isTriggered)
            publish += 60
        }
        #expect(history.held?.windows[.fiveHour]?.observedAtEpoch == first)
        let outcome = Self.feed(&history, Self.cc(writtenAt: t, utilization: 0.95, observed: Double(t - 10)))
        #expect(outcome.confirmed == [.fiveHour: Self.reset])
    }

    @Test(arguments: [(Int64(180), true), (181, false)])
    func confirmationGapBoundary(gap: Int64, triggers: Bool) {
        var history = BorrowTriggerHistory()
        let t = Self.now
        Self.feed(&history, Self.cc(writtenAt: t - gap, utilization: 0.95, observed: Double(t - gap - 5)))
        let outcome = Self.feed(&history, Self.cc(writtenAt: t, utilization: 0.95, observed: Double(t - 5)))
        #expect(outcome.isTriggered == triggers)
    }

    // MARK: - T6·T7 건너뜀과 리셋

    @Test func unknownSampleIsSkipped() {
        var history = BorrowTriggerHistory()
        let t = Self.now
        Self.feed(&history, Self.cc(writtenAt: t - 120, utilization: 0.95, observed: Double(t - 125)))
        // 트래커가 빠진 발행 — 확인도 리셋도 하지 않는다.
        #expect(!Self.feed(&history, Self.cc(writtenAt: t - 60, utilization: nil, observed: Double(t - 65))).isTriggered)
        #expect(history.held?.writtenAtEpoch == t - 120)
        #expect(Self.feed(&history, Self.cc(writtenAt: t, utilization: 0.96, observed: Double(t - 5))).isTriggered)
    }

    @Test func untriggeredKnownSampleReplacesHeld() {
        var history = BorrowTriggerHistory()
        let t = Self.now
        Self.feed(&history, Self.cc(writtenAt: t - 120, utilization: 0.95, observed: Double(t - 125)))
        Self.feed(&history, Self.cc(writtenAt: t - 60, utilization: 0.5, observed: Double(t - 65)))
        #expect(history.held?.writtenAtEpoch == t - 60)
        #expect(!Self.feed(&history, Self.cc(writtenAt: t, utilization: 0.96, observed: Double(t - 5))).isTriggered)
    }

    @Test func organisationChangeResets() {
        var history = BorrowTriggerHistory()
        let t = Self.now
        Self.feed(&history, Self.cc(writtenAt: t - 120, utilization: 0.95, observed: Double(t - 125), org: "o1"))
        #expect(!Self.feed(&history, Self.cc(writtenAt: t - 60, utilization: 0.95, observed: Double(t - 65), org: "o2")).isTriggered)
        // 바뀐 조직의 표본이 새 A 다.
        #expect(Self.feed(&history, Self.cc(writtenAt: t, utilization: 0.95, observed: Double(t - 5), org: "o2")).isTriggered)
    }

    @Test func wakeResets() {
        var history = BorrowTriggerHistory()
        let t = Self.now
        Self.feed(&history, Self.cc(writtenAt: t - 60, utilization: 0.95, observed: Double(t - 65)))
        history.reset()
        #expect(history.held == nil)
        #expect(!Self.feed(&history, Self.cc(writtenAt: t, utilization: 0.95, observed: Double(t - 5))).isTriggered)
    }

    // MARK: - T8 지켜보는 행

    private static func record(_ phase: BorrowPhase, donor: String? = "u1", trigger: BorrowTriggerWindow? = .fiveHour,
                               home: BorrowHomeWindows = .unknown, since: Int64 = F.now - 3600,
                               writtenAt: Int64 = F.now - 3600) -> BorrowRecord {
        BorrowRecord(phase: phase, laneConfigDir: "/acct/cc",
                     donor: donor.map { BorrowRecordDonor(id: $0, configDir: "/acct/\($0)",
                                                          group: [BorrowGroupMember(id: $0, configDir: "/acct/\($0)")]) },
                     triggerWindow: trigger, homeWindows: home, home: "home-slug", sinceEpoch: since, nonce: "n1",
                     writtenAtEpoch: writtenAt, notBeforeEpoch: nil, attempt: 0)
    }

    @Test func watchedRowFollowsRecordPhase() {
        let t = Self.now
        let snapshot = F.snapshot(writtenAt: t, [
            F.row("cc", org: "home", five: F.window(1.0, observed: Double(t - 5)), seven: nil),
            F.row("u1", org: "d1", five: F.window(0.3, observed: Double(t - 5)), seven: nil),
        ])
        let laneRow = snapshot.row(id: "cc")
        #expect(BorrowPolicy.watchedRow(snapshot, record: nil, laneRow: laneRow)?.id == "cc")
        #expect(BorrowPolicy.watchedRow(snapshot, record: Self.record(.none, donor: nil), laneRow: laneRow)?.id == "cc")
        #expect(BorrowPolicy.watchedRow(snapshot, record: Self.record(.borrowed(.steady)), laneRow: laneRow)?.id == "u1")
        #expect(BorrowPolicy.watchedRow(snapshot, record: Self.record(.returning(.publish)), laneRow: laneRow) == nil)
        // 레인에 든 계정을 모르면 cc 행으로 대신하지 않는다.
        #expect(BorrowPolicy.watchedRow(snapshot, record: nil, laneRow: nil) == nil)

        // 차용 중 cc 행의 1.0 은 경보가 아니다.
        var alarm = BorrowTriggerHistory()
        let donorRow = BorrowPolicy.watchedRow(snapshot, record: Self.record(.borrowed(.steady)), laneRow: laneRow)
        #expect(!alarm.observe(snapshot, row: donorRow, now: t + 5,
                               confirm: BorrowPolicyConfig.donorAlarmConfirm).isTriggered)
    }

    /// 비공유 차용 동안 수집기가 레인 슬롯으로 받은 기증자 관측은 기증자 id 의 수집 상태에 실린다. 그 상태로 만든
    /// 발행본에서 `borrowed` 단계의 지켜보는 행은 기증자 행이고, 수집 간격만큼 지난 관측도 창을 안다.
    @Test func donorRowFromThePublishedCollectionIsWatchedAndKnown() throws {
        let t = Self.now
        let observed = t - 300
        let accounts = [F.ccAccount, F.account("u1")]
        var collection = UsageCollectionState()
        collection.accounts["u1"] = UsageCollectionEntry(
            configDir: "/acct/u1",
            lastSuccess: UsageCollectionSuccess(
                fiveHour: UsageCollectionWindow(utilization: 0.3, resetsAtEpoch: t + 3600),
                sevenDay: UsageCollectionWindow(utilization: 0.4, resetsAtEpoch: t + 86_400),
                observedAtEpoch: observed),
            lastAttemptAtEpoch: observed, nextAttemptAtEpoch: observed + 300)
        let document = UsagePublisher.document(accounts: accounts, collection: collection, resetPasses: nil,
                                               nowSeconds: t, publishIntervalSeconds: 60, login: .claudeJSON,
                                               positions: UsageFixture.ownPositions)
        let snapshot = try #require(BorrowUsageSnapshot.decode(document.bytes))
        #expect(BorrowPolicy.freshHorizon(snapshot, now: t + 5) != nil)

        let row = try #require(BorrowPolicy.watchedRow(snapshot, record: Self.record(.borrowed(.steady)),
                                                       laneRow: snapshot.row(id: "cc")))
        #expect(row.id == "u1")
        #expect(BorrowPolicy.known(row.fiveHour, now: t + 5)?.utilization == 0.3)
        #expect(BorrowPolicy.known(row.sevenDay, now: t + 5)?.utilization == 0.4)
    }

    // MARK: - 역할별 확인 문턱

    /// 기증자 행의 주간 창만 채운 두 발행을 기증자 경보 문턱으로 먹인다.
    private static func donorAlarm(sevenDay utilization: Double) -> BorrowTriggerOutcome {
        let t = Self.now
        func snapshot(_ writtenAt: Int64) -> BorrowUsageSnapshot {
            F.snapshot(writtenAt: writtenAt, [
                F.row("u1", org: "d1", five: nil, seven: F.window(utilization, observed: Double(writtenAt - 5))),
            ])
        }
        var alarm = BorrowTriggerHistory()
        let first = snapshot(t - 60)
        _ = alarm.observe(first, row: first.row(id: "u1"), now: t - 55, confirm: BorrowPolicyConfig.donorAlarmConfirm)
        let second = snapshot(t)
        return alarm.observe(second, row: second.row(id: "u1"), now: t + 5, confirm: BorrowPolicyConfig.donorAlarmConfirm)
    }

    @Test func donorAlarmWeeklyThreshold() {
        #expect(!Self.donorAlarm(sevenDay: 0.94).isTriggered)
        #expect(Self.donorAlarm(sevenDay: 0.95).confirmed[.sevenDay] != nil)
    }

    /// 홈 트리거의 주간 문턱은 0.9 그대로다.
    @Test func homeTriggerWeeklyThresholdUnchanged() {
        let t = Self.now
        func outcome(_ utilization: Double) -> BorrowTriggerOutcome {
            func snapshot(_ writtenAt: Int64) -> BorrowUsageSnapshot {
                F.snapshot(writtenAt: writtenAt, [
                    F.row("cc", org: "home", five: nil, seven: F.window(utilization, observed: Double(writtenAt - 5))),
                ])
            }
            var history = BorrowTriggerHistory()
            Self.feed(&history, snapshot(t - 60))
            return Self.feed(&history, snapshot(t))
        }
        #expect(!outcome(0.89).isTriggered)
        #expect(outcome(0.9).confirmed[.sevenDay] != nil)
    }

    /// 반환 하한은 창마다 홈 트리거 이하이고, 기증자 경보는 후보 하한 이상이다.
    @Test func thresholdInvariants() {
        for kind in BorrowWindowKind.allCases {
            #expect(BorrowPolicyConfig.returnFloor.value(kind) <= BorrowPolicyConfig.homeConfirm.value(kind))
            #expect(BorrowPolicyConfig.donorAlarmConfirm.value(kind) >= BorrowPolicyConfig.candidateFloor.value(kind))
        }
    }

    // MARK: - 후보

    private static func usageRow(_ id: String, org: String?, five: Double?, seven: Double?,
                                 fiveObserved: Int64 = F.now - 10, sevenResets: Double = reset) -> BorrowUsageRow {
        F.row(id, org: org,
              five: F.window(five, observed: Double(fiveObserved)),
              seven: F.window(seven, observed: Double(F.now - 10), resets: sevenResets))
    }

    private static func screen(_ rows: [BorrowUsageRow], inventory: [InventoryAccount],
                               excludedGroups: BorrowExcludedGroups = BorrowExcludedGroups(),
                               excludedIDs: Set<String> = [], writtenAt: Int64 = F.now) -> BorrowCandidateScreen {
        BorrowPolicy.screenCandidates(inventory: inventory, snapshot: F.snapshot(writtenAt: writtenAt, rows), now: F.now,
                                      excludedGroups: excludedGroups, excludedIDs: excludedIDs)
    }

    private static func ranked(_ rows: [BorrowUsageRow], inventory: [InventoryAccount],
                               excludedIDs: Set<String> = []) -> [String] {
        screen(rows, inventory: inventory, excludedIDs: excludedIDs).ranked.map(\.id)
    }

    @Test func candidateFloorBoundaries() {
        let inventory = ["a", "b", "c", "d"].map { F.account($0) }
        let rows = [
            Self.usageRow("a", org: "oa", five: 0.69, seven: 0.1),
            Self.usageRow("b", org: "ob", five: 0.70, seven: 0.1),
            Self.usageRow("c", org: "oc", five: 0.1, seven: 0.94),
            Self.usageRow("d", org: "od", five: 0.1, seven: 0.95),
        ]
        let screen = Self.screen(rows, inventory: inventory)
        #expect(Set(screen.ranked.map(\.id)) == ["a", "c"])
        #expect(screen.tokens == ["b": .fiveHourFloor, "d": .sevenDayFloor])
    }

    @Test func unattendedOffAndReservedAreExcluded() {
        let inventory = [F.account("a", unattended: .disabled), F.account("b", unattended: .draining),
                         F.account("c", reserved: true), F.account("d"), F.account("e")]
        let rows = ["a", "b", "c", "d", "e"].map { Self.usageRow($0, org: "o\($0)", five: 0.1, seven: 0.1) }
        let screen = Self.screen(rows, inventory: inventory, excludedIDs: ["e"])
        #expect(screen.ranked.map(\.id) == ["d"])
        #expect(screen.tokens == ["a": .notUnattended, "b": .notUnattended, "c": .reserved, "e": .refusedDwell])
    }

    @Test func unknownWindowExcludes() {
        let inventory = ["a", "b", "c", "d"].map { F.account($0) }
        let rows = [
            Self.usageRow("a", org: "oa", five: 0.1, seven: 0.1, fiveObserved: F.now - 1801),
            Self.usageRow("b", org: "ob", five: 0.1, seven: 0.1, sevenResets: Double(F.now)),
            Self.usageRow("c", org: "oc", five: 0.1, seven: nil),
        ]
        let screen = Self.screen(rows, inventory: inventory)
        #expect(screen.ranked.isEmpty)
        #expect(screen.tokens == ["a": .windowUnknown, "b": .windowUnknown, "c": .windowUnknown, "d": .windowUnknown])
    }

    /// 신선한 파일에서 관측 나이가 발행 지평(180초)을 넘고 수집 간격(600–1200초) 안인 창은 후보 선별이 안다.
    @Test(arguments: [Int64(200), 240, 300])
    func collectionIntervalAgeKeepsTheCandidate(age: Int64) {
        let rows = [Self.usageRow("a", org: "oa", five: 0.1, seven: 0.1, fiveObserved: F.now - age)]
        #expect(Self.ranked(rows, inventory: [F.account("a")]) == ["a"])
    }

    /// 신선하지 않은 파일에서는 모든 계정이 창을 모른다 — 다른 검사보다 먼저다.
    @Test func staleSnapshotMakesEveryAccountWindowUnknown() {
        let inventory = [F.ccAccount, F.account("a"), F.account("b", reserved: true)]
        let rows = ["a", "b"].map { Self.usageRow($0, org: "o\($0)", five: 0.1, seven: 0.1) }
        let screen = Self.screen(rows, inventory: inventory, writtenAt: F.now - 181)
        #expect(screen.ranked.isEmpty)
        #expect(screen.tokens == ["cc": .windowUnknown, "a": .windowUnknown, "b": .windowUnknown])
    }

    @Test func groupExclusions() {
        let t = F.now
        let inventory = [F.ccAccount, F.account("a"), F.account("b"), F.account("c"), F.account("d"), F.account("e")]
        let snapshot = F.snapshot(writtenAt: t, [
            F.row("cc", org: "seat", five: nil, seven: nil),
            Self.usageRow("a", org: "seat", five: 0.1, seven: 0.1),
            Self.usageRow("b", org: "home", five: 0.1, seven: 0.1),
            Self.usageRow("c", org: "waited", five: 0.1, seven: 0.1),
            Self.usageRow("d", org: "waited", five: 0.1, seven: 0.1),
            Self.usageRow("e", org: "free", five: 0.1, seven: 0.1),
        ])
        // 대기는 d 의 디렉터리를 겨냥하고, 같은 조직의 c 도 함께 빠진다.
        let groups = BorrowPolicy.excludedGroups(snapshot: snapshot, laneRow: snapshot.row(id: "cc"), homeOrg: "home",
                                                 waits: [BorrowLiveWait(account: nil, configDir: "/acct/d")],
                                                 inventory: inventory)
        #expect(groups.own == ["org:seat", "org:home"])
        #expect(groups.waited == ["org:waited"])
        let screen = BorrowPolicy.screenCandidates(inventory: inventory, snapshot: snapshot, now: t,
                                                   excludedGroups: groups, excludedIDs: [])
        #expect(screen.ranked.map(\.id) == ["e"])
        #expect(screen.tokens == ["cc": .notUnattended, "a": .excludedGroup, "b": .excludedGroup,
                                  "c": .leaseWait, "d": .leaseWait])
        // 현재 기증자 배제.
        let current = BorrowPolicy.screenCandidates(inventory: inventory, snapshot: snapshot, now: t,
                                                    excludedGroups: groups, excludedIDs: ["e"])
        #expect(current.ranked.isEmpty)
        #expect(current.tokens["e"] == .refusedDwell)
    }

    /// 한 그룹이 cc·홈 그룹이면서 대기가 지명한 그룹이기도 하면 앞의 사유다.
    @Test func ownGroupWinsOverWaitedGroup() {
        let groups = BorrowExcludedGroups(own: ["org:seat"], waited: ["org:seat", "org:waited"])
        #expect(groups.token(for: "org:seat") == .excludedGroup)
        #expect(groups.token(for: "org:waited") == .leaseWait)
        #expect(groups.token(for: "org:free") == nil)
    }

    @Test func rankingAndTieBreak() {
        let inventory = ["z", "m", "a", "q"].map { F.account($0) }
        let rows = [
            Self.usageRow("z", org: "oz", five: 0.2, seven: 0.3),   // 0.7
            Self.usageRow("m", org: "om", five: 0.1, seven: 0.1),   // 0.9
            Self.usageRow("a", org: "oa", five: 0.3, seven: 0.2),   // 0.7
            Self.usageRow("q", org: "oq", five: 0.6, seven: 0.05),  // 0.4
        ]
        #expect(Self.ranked(rows, inventory: inventory) == ["m", "a", "z", "q"])
    }

    @Test func admitAndCensusFilterFallsToNextCandidate() {
        let screen = BorrowCandidateScreen(ranked: ["a", "b", "c", "d", "e"].map { F.account($0) },
                                           tokens: ["x": .reserved])
        let live = DirLiveness.live(resolvedPath: "/acct/b", counted: DirUsage(bySpelling: [.defaulted: [7]]))
        let undeterminable = DirLiveness.undeterminable(resolvedPath: nil, counted: .empty,
                                                        causes: [.queryNonexistent])
        let pick = BorrowPolicy.firstPassing(screen, inventory: screen.ranked,
                                             lease: { $0.id == "a" ? .liveWait : .free }, census: { dir in
            if dir == "/acct/b" { return live }
            if dir == "/acct/c" { return undeterminable }
            return .idle(resolvedPath: dir)
        })
        #expect(pick.chosen?.id == "d")
        #expect(pick.toleratedHolders == nil)
        // 고른 계정 뒤 순위는 토큰을 얻지 않는다.
        #expect(pick.tokens == ["x": .reserved, "a": .leaseWait, "b": .censusLive, "c": .censusUndeterminable])
        #expect(pick.censusCauses == ["query_nonexistent"])
        let first = BorrowPolicy.firstPassing(screen, inventory: screen.ranked, lease: { _ in .free },
                                              census: { .idle(resolvedPath: $0) })
        #expect(first.chosen?.id == "a")
        #expect(first.tokens == ["x": .reserved])
        let none = BorrowPolicy.firstPassing(screen, inventory: screen.ranked, lease: { _ in .undecidable },
                                             census: { .idle(resolvedPath: $0) })
        #expect(none.chosen == nil)
        #expect(none.tokens.count == 6)
        #expect(none.tokens.filter { $0.key != "x" }.values.allSatisfy { $0 == .leaseTableUndecidable })
        #expect(none.censusCauses.isEmpty)
    }

    /// 임대 분류마다의 토큰. 갓 쓰인 `grant` 와 대기, 판정 불가는 어느 단에서도 받지 않는다.
    @Test func leaseClassificationTokens() {
        let screen = BorrowCandidateScreen(ranked: ["a", "b", "c"].map { F.account($0) }, tokens: [:])
        let classes: [String: RouterLeaseClassification] = ["a": .youngGrant, "b": .liveWait, "c": .undecidable]
        let selection = BorrowPolicy.firstPassing(screen, inventory: screen.ranked, lease: { classes[$0.id] ?? .free },
                                                  census: { .idle(resolvedPath: $0) })
        #expect(selection.chosen == nil)
        #expect(selection.tokens == ["a": .leaseGrantYoung, "b": .leaseWait, "c": .leaseTableUndecidable])
    }

    /// 실행 임대가 쥔 계정은 1·2단 어디서도 받지 않고 `lease_runner` 로 빠지며, 다음 후보를 고른다.
    @Test func runnerHeldIsLeaseRunnerAndYieldsToTheNextCandidate() {
        let screen = BorrowCandidateScreen(ranked: ["a", "b"].map { F.account($0) }, tokens: [:])
        let pick = BorrowPolicy.firstPassing(screen, inventory: screen.ranked,
                                             lease: { $0.id == "a" ? .runnerHeld : .free },
                                             census: { .idle(resolvedPath: $0) })
        #expect(pick.chosen?.id == "b")
        #expect(pick.tokens == ["a": .leaseRunner])
        let none = BorrowPolicy.firstPassing(screen, inventory: screen.ranked, lease: { _ in .runnerHeld },
                                             census: { .idle(resolvedPath: $0) })
        #expect(none.chosen == nil)
        #expect(none.tokens == ["a": .leaseRunner, "b": .leaseRunner])
        #expect(BorrowCandidateToken.leaseRunner.rawValue == "lease_runner")
    }

    /// 같은 순위에서 1단이 2단보다 먼저 고르고, 2단은 1단이 하나도 고르지 못했을 때만 본다.
    @Test func leaseFreeTierIsTriedBeforeAgedGrants() {
        let inventory = ["a", "b"].map { F.account($0) }
        let screen = BorrowCandidateScreen(ranked: inventory, tokens: [:])
        let aged = RouterLeaseClassification.agedGrants(members: [BorrowGroupMember(id: "a", configDir: "/acct/a")])
        // a 가 순위는 앞서지만 2단이라, 1단인 b 가 먼저 뽑힌다.
        let lease: (InventoryAccount) -> RouterLeaseClassification = { $0.id == "a" ? aged : .free }
        let tierOne = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: lease,
                                                census: { .idle(resolvedPath: $0) })
        #expect(tierOne.chosen?.id == "b")
        #expect(tierOne.toleratedHolders == nil)
        // b 의 센서스가 살아 있으면 1단이 비고, 2단에서 a 를 구성원 집합과 함께 고른다.
        let live = DirLiveness.live(resolvedPath: "/acct/b", counted: DirUsage(bySpelling: [.defaulted: [7]]))
        let tierTwo = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: lease, census: { dir in
            dir == "/acct/b" ? live : .idle(resolvedPath: dir)
        })
        #expect(tierTwo.chosen?.id == "a")
        #expect(tierTwo.toleratedHolders == [BorrowGroupMember(id: "a", configDir: "/acct/a")])
        #expect(tierTwo.tokens == ["b": .censusLive])
    }

    /// 2단은 `grant` 를 쥔 구성원마다 기록의 디렉터리가 인벤토리 디렉터리와 같고 그 디렉터리가 idle 이어야
    /// 고른다. 아니면 `lease_member_busy` 이고, 구성원이 통과해도 기증자 센서스가 걸리면 센서스 토큰이다.
    @Test func agedGrantsNeedEveryHolderIdleInItsInventoryDirectory() {
        let inventory = ["a", "b"].map { F.account($0) }
        let screen = BorrowCandidateScreen(ranked: [inventory[0]], tokens: [:])
        func pick(_ members: [BorrowGroupMember], census: @escaping (String) -> DirLiveness) -> BorrowCandidateSelection {
            BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { _ in .agedGrants(members: members) },
                                      census: census)
        }
        let idle: (String) -> DirLiveness = { .idle(resolvedPath: $0) }
        let live = DirLiveness.live(resolvedPath: "/acct/b", counted: DirUsage(bySpelling: [.defaulted: [7]]))
        let both = [BorrowGroupMember(id: "a", configDir: "/acct/a"), BorrowGroupMember(id: "b", configDir: "/acct/b/")]
        #expect(pick(both, census: idle).toleratedHolders
                == [BorrowGroupMember(id: "a", configDir: "/acct/a"), BorrowGroupMember(id: "b", configDir: "/acct/b")])
        #expect(pick(both, census: { $0 == "/acct/b" ? live : .idle(resolvedPath: $0) }).tokens == ["a": .leaseMemberBusy])
        let elsewhere = [BorrowGroupMember(id: "b", configDir: "/elsewhere/.claude-b")]
        #expect(pick(elsewhere, census: idle).tokens == ["a": .leaseMemberBusy])
        let stranger = [BorrowGroupMember(id: "zz", configDir: "/acct/zz")]
        #expect(pick(stranger, census: idle).tokens == ["a": .leaseMemberBusy])
        let donorLive = DirLiveness.live(resolvedPath: "/acct/a", counted: DirUsage(bySpelling: [.defaulted: [9]]))
        let onlyB = [BorrowGroupMember(id: "b", configDir: "/acct/b")]
        #expect(pick(onlyB, census: { $0 == "/acct/a" ? donorLive : .idle(resolvedPath: $0) }).tokens
                == ["a": .censusLive])
    }

    /// 센서스 원인은 이름만 싣고, 정렬하고 중복을 뺀다. 원인이 없으면 센서스를 쓸 수 없었다는 이름이다.
    @Test func censusCausesAreNamedSortedAndUnique() {
        let screen = BorrowCandidateScreen(ranked: ["a", "b", "c"].map { F.account($0) }, tokens: [:])
        let causes: [String: [UndeterminedReason]] = [
            "a": [F.process(.environmentDenied(uid: 501)), .processTableUnreadable(errno: 1)],
            "b": [F.process(.environmentDenied(uid: 502)), .queryUnresolvable(errno: 13)],
            "c": [],
        ]
        let selection = BorrowPolicy.firstPassing(screen, inventory: screen.ranked, lease: { _ in .free },
                                                  census: { dir in
            F.undeterminable(dir, causes[String(dir.dropFirst("/acct/".count))] ?? [])
        })
        #expect(selection.chosen == nil)
        #expect(selection.censusCauses == ["census_unavailable", "environment_denied", "process_table_unreadable",
                                           "query_unresolvable"])
        #expect(BorrowPolicy.censusCauses([F.process(.exitedDuringRead), F.process(.resolutionFailed(errno: 2)),
                                           .queryNotAbsolute])
                == ["exited_during_read", "resolution_failed", "query_not_absolute"])
    }

    // MARK: - 멈춘 세션의 보호

    /// 관측 사례: 여유가 가장 큰 u6 에 멈춘 세션이 묶여 있고, 다음 순위 u5 가 1단을 통과하면 u5 를 고른다.
    @Test func heldTopCandidateYieldsToNextTierOneCandidate() {
        let inventory = ["u5", "u6"].map { F.account($0) }
        let rows = [Self.usageRow("u5", org: "o5", five: 0.3, seven: 0.3),
                    Self.usageRow("u6", org: "o6", five: 0.1, seven: 0.1)]
        let screen = Self.screen(rows, inventory: inventory)
        #expect(screen.ranked.map(\.id) == ["u6", "u5"])
        let pick = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { _ in .free },
                                             census: { .idle(resolvedPath: $0) }, held: { $0.id == "u6" })
        #expect(pick.chosen?.id == "u5")
        // 보호는 토큰 어휘를 바꾸지 않는다 — 밀린 u6 은 평가되지 않았으므로 토큰도 없다.
        #expect(pick.tokens.isEmpty)
    }

    /// 맨 뒤는 두 단 모두의 뒤다 — 보호받는 1단 후보보다 보호받지 않는 2단 후보가 먼저다.
    @Test func unheldTierTwoCandidateBeatsHeldTierOneCandidate() {
        let inventory = ["a", "b"].map { F.account($0) }
        let screen = BorrowCandidateScreen(ranked: inventory, tokens: [:])
        let aged = RouterLeaseClassification.agedGrants(members: [BorrowGroupMember(id: "b", configDir: "/acct/b")])
        let pick = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { $0.id == "b" ? aged : .free },
                                             census: { .idle(resolvedPath: $0) }, held: { $0.id == "a" })
        #expect(pick.chosen?.id == "b")
        #expect(pick.toleratedHolders == [BorrowGroupMember(id: "b", configDir: "/acct/b")])
    }

    /// 보호받는 후보만 남으면 그 후보를 고른다 — 대화형 레인은 막히지 않는다. 보호받는 쪽에도 1단이 먼저다.
    @Test func heldCandidatesAreStillChosenWhenNothingElsePasses() {
        let inventory = ["a", "b", "c"].map { F.account($0) }
        let screen = BorrowCandidateScreen(ranked: inventory, tokens: [:])
        let aged = RouterLeaseClassification.agedGrants(members: [BorrowGroupMember(id: "b", configDir: "/acct/b")])
        let classes: [String: RouterLeaseClassification] = ["a": .youngGrant, "b": aged]
        let pick = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { classes[$0.id] ?? .free },
                                             census: { .idle(resolvedPath: $0) }, held: { $0.id != "a" })
        #expect(pick.chosen?.id == "c")
        #expect(pick.tokens == ["a": .leaseGrantYoung])
        let onlyHeld = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { classes[$0.id] ?? .free },
                                                 census: { .idle(resolvedPath: $0) }, held: { _ in true })
        #expect(onlyHeld.chosen?.id == "c")
    }

    /// 보호 그룹은 보호가 겨냥한 계정의 조직 그룹이다 — 같은 조직의 다른 계정도 함께 밀린다.
    @Test func heldGroupCoversOrganisationPeers() {
        let inventory = ["a", "b", "c"].map { F.account($0) }
        let rows = [Self.usageRow("a", org: "shared", five: 0.1, seven: 0.1),
                    Self.usageRow("b", org: "shared", five: 0.2, seven: 0.2),
                    Self.usageRow("c", org: "other", five: 0.3, seven: 0.3)]
        let snapshot = F.snapshot(writtenAt: F.now, rows)
        let groups = BorrowPolicy.heldGroups(holds: [BorrowHaltHold(account: "zz", configDir: "/acct/a")],
                                             inventory: inventory, snapshot: snapshot)
        #expect(groups == ["org:shared"])
        #expect(BorrowPolicy.heldGroups(holds: [BorrowHaltHold(account: "c", configDir: "/elsewhere")],
                                        inventory: inventory, snapshot: snapshot) == ["org:other"])
        let screen = Self.screen(rows, inventory: inventory)
        #expect(screen.ranked.map(\.id) == ["a", "b", "c"])
        let pick = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { _ in .free },
                                             census: { .idle(resolvedPath: $0) }, held: { account in
            groups.contains(BorrowPolicy.groupKey(orgHash: snapshot.row(id: account.id)?.orgHash, id: account.id))
        })
        #expect(pick.chosen?.id == "c")
    }

    /// 고정 후보는 보호 후보, 보통 후보의 공유 단, 보호 후보의 공유 단보다 모두 뒤에 선다.
    @Test func pinnedCandidatesStandBehindEveryOtherTier() {
        let inventory = ["p", "h", "s", "g"].map { F.account($0) }
        let screen = BorrowCandidateScreen(ranked: inventory, tokens: [:])
        let live = DirLiveness.live(resolvedPath: "/x", counted: DirUsage(bySpelling: [.defaulted: [7]]))
        let pinned: (InventoryAccount) -> Bool = { $0.id == "p" }
        let held: (InventoryAccount) -> Bool = { $0.id == "h" || $0.id == "g" }
        // 모두 1단을 통과하면 보통 후보 s 를 고른다 — 순위가 앞선 고정 p 와 보호 h 는 밀린다.
        let tiers = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { _ in .free },
                                              census: { .idle(resolvedPath: $0) }, held: held, pinned: pinned)
        #expect(tiers.chosen?.id == "s")
        // s(보통)는 공유 단만, h·g(보호)도 공유 단만, p 는 1단을 통과한다 — 보통 공유 단의 s 가 먼저다.
        let census: (String) -> DirLiveness = { $0 == "/acct/p" ? .idle(resolvedPath: $0) : live }
        let shareOpen = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { _ in .free },
                                                  census: census, held: held, pinned: pinned)
        #expect(shareOpen.chosen?.id == "s")
        #expect(shareOpen.share)
        // 보통 후보가 없으면 보호 후보의 공유 단(h)이 고정 후보의 1단보다 먼저다.
        let noOpen = BorrowPolicy.firstPassing(screen, inventory: inventory,
                                               lease: { $0.id == "s" ? .liveWait : .free },
                                               census: census, held: held, pinned: pinned)
        #expect(noOpen.chosen?.id == "h")
        #expect(noOpen.share)
        // 고정 후보만 남으면 그 후보를 고른다.
        let onlyPinned = BorrowPolicy.firstPassing(screen, inventory: inventory,
                                                   lease: { $0.id == "p" ? .free : .liveWait },
                                                   census: census, held: held, pinned: pinned)
        #expect(onlyPinned.chosen?.id == "p")
        #expect(!onlyPinned.share)
    }

    /// 고정 쪽 안에서도 1단·2단이 공유 단보다 먼저고, 보호를 겸한 고정 후보도 고정 쪽에 선다.
    @Test func pinnedSideKeepsTiersBeforeShare() {
        let inventory = ["a", "b"].map { F.account($0) }
        let screen = BorrowCandidateScreen(ranked: inventory, tokens: [:])
        let live = DirLiveness.live(resolvedPath: "/x", counted: DirUsage(bySpelling: [.defaulted: [7]]))
        let pick = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { _ in .free },
                                             census: { $0 == "/acct/a" ? live : .idle(resolvedPath: $0) },
                                             held: { $0.id == "b" }, pinned: { _ in true })
        #expect(pick.chosen?.id == "b")
        #expect(!pick.share)
        // 보호를 겸한 고정 b 가 보호 쪽으로 가면 고정만인 a 보다 앞서겠지만, 고정 쪽 안에서 원래 순위대로 a 가 먼저다.
        let ranked = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { _ in .free },
                                               census: { .idle(resolvedPath: $0) },
                                               held: { $0.id == "b" }, pinned: { _ in true })
        #expect(ranked.chosen?.id == "a")
    }

    /// 고정 그룹은 고정이 겨냥한 계정의 조직 그룹이고, 그 그룹의 런 id 는 사전순으로 중복 없이 난다.
    @Test func pinnedGroupsAndRunsCoverOrganisationPeers() {
        let inventory = ["a", "b", "c"].map { F.account($0) }
        let rows = [Self.usageRow("a", org: "shared", five: 0.1, seven: 0.1),
                    Self.usageRow("b", org: "shared", five: 0.2, seven: 0.2),
                    Self.usageRow("c", org: "other", five: 0.3, seven: 0.3)]
        let snapshot = F.snapshot(writtenAt: F.now, rows)
        let pins = [BorrowVisualPin(account: "b", runID: "20261119-00000002"),
                    BorrowVisualPin(account: "a", runID: "20261118-00000001"),
                    BorrowVisualPin(account: "a", runID: "20261118-00000001"),
                    BorrowVisualPin(account: "zz", runID: "20261117-00000000")]
        #expect(BorrowPolicy.pinnedGroups(pins: pins, inventory: inventory, snapshot: snapshot) == ["org:shared"])
        #expect(BorrowPolicy.pinRuns(pins: pins, inventory: inventory, snapshot: snapshot, group: "org:shared")
                == ["20261118-00000001", "20261119-00000002"])
        #expect(BorrowPolicy.pinRuns(pins: pins, inventory: inventory, snapshot: snapshot, group: "org:other").isEmpty)
        // 행이 없는 계정은 계정 단위다.
        #expect(BorrowPolicy.pinnedGroups(pins: [BorrowVisualPin(account: "c", runID: "r")], inventory: inventory,
                                          snapshot: F.snapshot(writtenAt: F.now, [])) == ["acct:c"])
    }

    /// `held` 를 넘기지 않으면 결과가 지금과 같다 — 넘기되 아무것도 보호하지 않는 경우와 바이트까지 같다.
    @Test func omittedHeldMatchesNothingHeld() {
        let inventory = ["a", "b", "c", "d"].map { F.account($0) }
        let screen = BorrowCandidateScreen(ranked: inventory, tokens: ["x": .reserved])
        let live = DirLiveness.live(resolvedPath: "/acct/b", counted: DirUsage(bySpelling: [.defaulted: [7]]))
        let aged = RouterLeaseClassification.agedGrants(members: [BorrowGroupMember(id: "c", configDir: "/acct/c")])
        let lease: (InventoryAccount) -> RouterLeaseClassification = { account in
            switch account.id {
            case "a": return .liveWait
            case "c": return aged
            default: return .free
            }
        }
        let census: (String) -> DirLiveness = { $0 == "/acct/b" || $0 == "/acct/d" ? live : .idle(resolvedPath: $0) }
        let omitted = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: lease, census: census)
        let nothing = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: lease, census: census,
                                                held: { _ in false })
        #expect(omitted == nothing)
        #expect(omitted.chosen?.id == "c")
        #expect(omitted.tokens == ["x": .reserved, "a": .leaseWait, "b": .censusLive, "d": .censusLive])
    }

    // MARK: - I7

    private static func homeWindows(five: Int64?, fiveResets: Int64?, seven: Int64?, sevenResets: Int64?) -> BorrowHomeWindows {
        BorrowHomeWindows(fiveHour: BorrowWindowReading(utilizationBP: five, resetsAtEpoch: fiveResets),
                          sevenDay: BorrowWindowReading(utilizationBP: seven, resetsAtEpoch: sevenResets))
    }

    @Test func i7CombinesThreeConditions() {
        let t = F.now
        let past = t - 1, future = t + 600
        let below = BorrowHomeLive(fiveHour: 0.2, sevenDay: 0.5)
        let above = BorrowHomeLive(fiveHour: 0.75, sevenDay: 0.5)
        for (resetAt, live, since, expected) in [
            (past, below, t - 1800, true),
            (future, below, t - 1800, true),
            (future, BorrowHomeLive.unknown, t - 1800, false),
            (future, above, t - 1800, false),
            (future, below, t - 1799, false),
            (past, above, t - 1800, false),
            (past, below, t - 1799, false),
        ] {
            let record = Self.record(.borrowed(.steady), home: Self.homeWindows(five: 9500, fiveResets: resetAt,
                                                                                  seven: 3000, sevenResets: future),
                                     since: since)
            #expect(BorrowPolicy.returnConditions(record: record, live: live, now: t).isMet == expected)
        }
    }

    /// 주간 창이 일으킨 차용도 리셋 전에 최신 주간 사용률이 비면 반환 조건이 선다.
    @Test func weeklyTriggerRecoversBeforeItsReset() {
        let t = F.now
        let record = Self.record(.borrowed(.steady), trigger: .sevenDay,
                                 home: Self.homeWindows(five: 3000, fiveResets: t + 600, seven: 9800, sevenResets: t + 86_400),
                                 since: t - 1800)
        let conditions = BorrowPolicy.returnConditions(record: record, live: BorrowHomeLive(fiveHour: 0, sevenDay: 0), now: t)
        #expect(!conditions.resetPassed)
        #expect(conditions.homeRecovered && conditions.clearedByUsageOnly && conditions.isMet)
    }

    /// 리셋 전의 회복은 트리거 창의 반환 하한(5시간 0.7, 주간 0.9) 미만에서만 선다.
    @Test(arguments: [
        (BorrowTriggerWindow.fiveHour, 0.69, 0.1, true), (.fiveHour, 0.70, 0.1, false),
        (.sevenDay, 0.1, 0.89, true), (.sevenDay, 0.1, 0.90, false),
    ])
    func recoveryFloorBoundaries(trigger: BorrowTriggerWindow, five: Double, seven: Double, recovered: Bool) {
        let t = F.now
        let record = Self.record(.borrowed(.steady), trigger: trigger,
                                 home: Self.homeWindows(five: 9500, fiveResets: t + 600, seven: 9500, sevenResets: t + 600),
                                 since: t - 1800)
        let conditions = BorrowPolicy.returnConditions(record: record, live: BorrowHomeLive(fiveHour: five, sevenDay: seven),
                                                       now: t)
        #expect(!conditions.resetPassed)
        #expect(conditions.homeRecovered == recovered)
        #expect(conditions.isMet == recovered)
    }

    /// 트리거 창이 회복했어도 다른 창이 하한 이상이면 반환 조건은 서지 않는다.
    @Test func recoveredTriggerWindowStillNeedsTheOtherWindowBelowFloor() {
        let t = F.now
        let record = Self.record(.borrowed(.steady), home: Self.homeWindows(five: 9500, fiveResets: t + 600,
                                                                              seven: 3000, sevenResets: t + 600),
                                 since: t - 1800)
        let conditions = BorrowPolicy.returnConditions(record: record, live: BorrowHomeLive(fiveHour: 0.1, sevenDay: 0.9),
                                                       now: t)
        #expect(conditions.homeRecovered)
        #expect(!conditions.metExceptDwell && !conditions.isMet)
    }

    /// 리셋 전의 회복은 생존 한계 안의 관측으로만 선다.
    @Test(arguments: [(Int64(1800), true), (1801, false)])
    func recoveryObservationAgeBoundary(age: Int64, returns: Bool) {
        let t = F.now
        let live = BorrowPolicy.homeLive(
            observations: [Self.observation(org: "home-uuid", ageSeconds: age, session: 20, weekly: 40)],
            homeOrg: OrgHash(organizationUUID: "home-uuid").value, now: t)
        let record = Self.record(.borrowed(.steady), home: Self.homeWindows(five: 9500, fiveResets: t + 600,
                                                                              seven: 3000, sevenResets: t + 600),
                                 since: t - 1800)
        #expect(BorrowPolicy.returnConditions(record: record, live: live, now: t).isMet == returns)
    }

    /// 기록된 트리거 창의 리셋을 모르면 따질 리셋이 없어 리셋 조건은 서고, 홈 하한은 창마다 실시간 창 또는 기록한
    /// 홈 창으로 본다 — 체류는 그대로 요구한다.
    @Test func unknownTriggerResetChecksTheHomeFloorPerWindow() {
        let t = F.now
        let unknownReset = Self.record(.borrowed(.steady), home: Self.homeWindows(five: 9500, fiveResets: nil,
                                                                                    seven: 3000, sevenResets: nil),
                                       since: t - 1800)
        let met = BorrowPolicy.returnConditions(record: unknownReset, live: BorrowHomeLive(fiveHour: 0.2, sevenDay: 0.5),
                                                now: t)
        #expect(met.resetPassed && met.isMet)
        // 주간 실시간 창을 모르면 기록한 주간 0.3 이 하한 미만이라 선다.
        #expect(BorrowPolicy.returnConditions(record: unknownReset, live: BorrowHomeLive(fiveHour: 0.2, sevenDay: nil),
                                              now: t).isMet)
        // 5시간 실시간 창을 모르면 기록한 5시간 0.95 는 하한 이상이고 리셋도 모른다.
        #expect(!BorrowPolicy.returnConditions(record: unknownReset, live: .unknown, now: t).isMet)
        #expect(!BorrowPolicy.returnConditions(record: unknownReset, live: BorrowHomeLive(fiveHour: 0.75, sevenDay: 0.5),
                                               now: t).isMet)
        let early = Self.record(.borrowed(.steady), home: Self.homeWindows(five: 9500, fiveResets: nil,
                                                                             seven: 3000, sevenResets: nil),
                                since: t - 1799)
        #expect(!BorrowPolicy.returnConditions(record: early, live: BorrowHomeLive(fiveHour: 0.2, sevenDay: 0.5),
                                               now: t).isMet)
    }

    @Test(arguments: [BorrowTriggerWindow.manual, .rejected])
    func manualAndRejectedCheckTheHomeFloorPerWindow(trigger: BorrowTriggerWindow) {
        let t = F.now
        let record = Self.record(.borrowed(.steady), trigger: trigger,
                                 home: Self.homeWindows(five: 100, fiveResets: t - 10, seven: 100, sevenResets: t - 10))
        #expect(BorrowPolicy.returnConditions(record: record, live: BorrowHomeLive(fiveHour: 0.1, sevenDay: 0.1), now: t).isMet)
        #expect(BorrowPolicy.returnConditions(record: record, live: BorrowHomeLive(fiveHour: 0.1, sevenDay: nil), now: t).isMet)
        #expect(BorrowPolicy.returnConditions(record: record, live: .unknown, now: t).isMet)
        #expect(!BorrowPolicy.returnConditions(record: record, live: BorrowHomeLive(fiveHour: 0.1, sevenDay: 0.9), now: t).isMet)
    }

    /// 차용 홈 생존 — 홈 실시간 창을 모를 때, 따질 리셋이 없는 차용(트리거 창 `manual`·`rejected`·없음·리셋
    /// 미상)도 기록한 홈 창이 하한 미만이거나 그 리셋이 지났으면 홈 하한이 서고, 둘 다 아니면 서지 않는다.
    @Test(arguments: [BorrowTriggerWindow.manual, .rejected, nil, .fiveHour])
    func homeFloorFromTheRecordedWindowsWhenLiveIsUnknown(trigger: BorrowTriggerWindow?) {
        let t = F.now
        func homeBelow(five: Int64, fiveResets: Int64?, seven: Int64, sevenResets: Int64?) -> Bool {
            // 트리거가 `fiveHour` 인 경우는 기록된 트리거 창의 리셋을 모르는 차용이다.
            let home = Self.homeWindows(five: five, fiveResets: trigger == .fiveHour ? nil : fiveResets,
                                        seven: seven, sevenResets: sevenResets)
            let conditions = BorrowPolicy.returnConditions(
                record: Self.record(.borrowed(.steady), trigger: trigger, home: home), live: .unknown, now: t)
            #expect(conditions.resetPassed)
            return conditions.homeBelow
        }
        #expect(homeBelow(five: 6900, fiveResets: t + 600, seven: 8900, sevenResets: t + 600))
        #expect(!homeBelow(five: 7000, fiveResets: t + 600, seven: 8900, sevenResets: t + 600))
        #expect(!homeBelow(five: 6900, fiveResets: t + 600, seven: 9000, sevenResets: t + 600))
        #expect(homeBelow(five: 6900, fiveResets: t + 600, seven: 9500, sevenResets: t - 1))
        #expect(!homeBelow(five: 6900, fiveResets: t + 600, seven: 9500, sevenResets: nil))
        if trigger != .fiveHour {
            #expect(homeBelow(five: 9500, fiveResets: t - 1, seven: 8900, sevenResets: t + 600))
        }
    }

    /// 반환 하한은 5시간 0.7, 주간 0.9 그대로다.
    @Test func returnFloorBoundaries() {
        let t = F.now
        let record = Self.record(.borrowed(.steady), trigger: .manual,
                                 home: Self.homeWindows(five: 100, fiveResets: t - 10, seven: 100, sevenResets: t - 10))
        func met(_ five: Double, _ seven: Double) -> Bool {
            BorrowPolicy.returnConditions(record: record, live: BorrowHomeLive(fiveHour: five, sevenDay: seven), now: t).isMet
        }
        #expect(met(0.69, 0.1))
        #expect(!met(0.70, 0.1))
        #expect(met(0.1, 0.89))
        #expect(!met(0.1, 0.90))
    }

    private static func observation(org: String, ageSeconds: Int64, session: Double?, weekly: Double?,
                                    sessionReset: Int64? = F.now + 3600,
                                    weeklyReset: Int64? = F.now + 3600) -> BorrowHomeObservation {
        F.homeObservation(org: org, session: session, weekly: weekly, observed: F.now - ageSeconds,
                          sessionReset: sessionReset, weeklyReset: weeklyReset)
    }

    @Test(arguments: [(Int64(1800), true), (1801, false)])
    func homeLiveObservationAgeBoundary(age: Int64, alive: Bool) {
        let homeOrg = OrgHash(organizationUUID: "home-uuid").value
        let live = BorrowPolicy.homeLive(
            observations: [Self.observation(org: "home-uuid", ageSeconds: age, session: 20, weekly: 40)],
            homeOrg: homeOrg, now: F.now)
        #expect((live == BorrowHomeLive(fiveHour: 0.2, sevenDay: 0.4)) == alive)
        #expect((live == .unknown) == !alive)
    }

    @Test func homeLiveIgnoresOtherOrganisationsAndUnknownHome() {
        let observations = [Self.observation(org: "other", ageSeconds: 10, session: 1, weekly: 1)]
        #expect(BorrowPolicy.homeLive(observations: observations,
                                      homeOrg: OrgHash(organizationUUID: "home-uuid").value, now: F.now) == .unknown)
        #expect(BorrowPolicy.homeLive(observations: observations, homeOrg: nil, now: F.now) == .unknown)
    }

    @Test func homeLiveTakesTheLatestObservationOfTheHomeOrganisation() {
        let homeOrg = OrgHash(organizationUUID: "home-uuid").value
        let observations = [Self.observation(org: "home-uuid", ageSeconds: 600, session: 10, weekly: 10),
                            Self.observation(org: "home-uuid", ageSeconds: 60, session: 30, weekly: 50),
                            Self.observation(org: "home-uuid", ageSeconds: 300, session: 20, weekly: 20)]
        #expect(BorrowPolicy.homeLive(observations: observations, homeOrg: homeOrg, now: F.now)
                == BorrowHomeLive(fiveHour: 0.3, sevenDay: 0.5))
    }

    @Test func homeLiveDropsAPassedResetAndAnUnreportedWindow() {
        let homeOrg = OrgHash(organizationUUID: "home-uuid").value
        let passed = Self.observation(org: "home-uuid", ageSeconds: 60, session: 30, weekly: 50, sessionReset: F.now)
        #expect(BorrowPolicy.homeLive(observations: [passed], homeOrg: homeOrg, now: F.now)
                == BorrowHomeLive(fiveHour: nil, sevenDay: 0.5))
        let unreported = Self.observation(org: "home-uuid", ageSeconds: 60, session: nil, weekly: 50)
        #expect(BorrowPolicy.homeLive(observations: [unreported], homeOrg: homeOrg, now: F.now)
                == BorrowHomeLive(fiveHour: nil, sevenDay: 0.5))
    }

    @Test func recordBranchWhenLiveUnknown() {
        let t = F.now
        func conditions(seven: Int64, sevenResets: Int64) -> BorrowReturnConditions {
            let record = Self.record(.borrowed(.steady), home: Self.homeWindows(five: 9800, fiveResets: t - 5,
                                                                                  seven: seven, sevenResets: sevenResets))
            return BorrowPolicy.returnConditions(record: record, live: .unknown, now: t)
        }
        // 트리거 창(5시간)은 리셋이 지나 선다. 다른 창은 기록상 하한 미만이거나 리셋이 지났을 때 선다.
        #expect(conditions(seven: 5000, sevenResets: t + 600).homeBelow)
        #expect(!conditions(seven: 9500, sevenResets: t + 600).homeBelow)
        #expect(conditions(seven: 9500, sevenResets: t - 1).homeBelow)
        #expect(conditions(seven: 5000, sevenResets: t + 600).isMet)
    }

    // MARK: - 강제와 체인

    @Test func forcingConditions() {
        let confirmed = BorrowTriggerOutcome(saturated: [:], confirmed: [.fiveHour: F.reset])
        let saturated = BorrowTriggerOutcome(saturated: [.sevenDay: F.reset], confirmed: [:])
        #expect(BorrowPolicy.forcing(alarm: confirmed, waitNamesDonorGroup: false, pinNamesDonorGroup: false,
                                     dwellMet: false).isEmpty)
        #expect(BorrowPolicy.forcing(alarm: confirmed, waitNamesDonorGroup: false, pinNamesDonorGroup: false,
                                     dwellMet: true).causes == [.confirmed])
        #expect(BorrowPolicy.forcing(alarm: saturated, waitNamesDonorGroup: false, pinNamesDonorGroup: false,
                                     dwellMet: false).causes == [.saturated])
        #expect(BorrowPolicy.forcing(alarm: .none, waitNamesDonorGroup: true, pinNamesDonorGroup: false,
                                     dwellMet: false).isEmpty)
        #expect(BorrowPolicy.forcing(alarm: .none, waitNamesDonorGroup: true, pinNamesDonorGroup: false,
                                     dwellMet: true).causes == [.wait])
        #expect(BorrowPolicy.forcing(alarm: .none, waitNamesDonorGroup: false, pinNamesDonorGroup: false,
                                     dwellMet: true).isEmpty)
        // 경보·대기 원인은 고정 없이도 이른 반환을 연다.
        for alarm in [confirmed, saturated] {
            #expect(BorrowPolicy.forcing(alarm: alarm, waitNamesDonorGroup: true, pinNamesDonorGroup: true,
                                         dwellMet: true).permitsEarlyReturn)
        }
    }

    /// 원인은 선언 순서(`saturated`·`confirmed`·`wait`·`pin`)로 늘어선다.
    @Test func forcingCausesAreOrdered() {
        let both = BorrowTriggerOutcome(saturated: [.sevenDay: F.reset], confirmed: [.fiveHour: F.reset])
        let all = BorrowPolicy.forcing(alarm: both, waitNamesDonorGroup: true, pinNamesDonorGroup: true, dwellMet: true)
        #expect(all.orderedCauses == [.saturated, .confirmed, .wait, .pin])
        #expect(all.orderedCauses.map(\.rawValue) == ["saturated", "confirmed", "wait", "pin"])
        #expect(BorrowForcing([.pin, .wait]).orderedCauses == [.wait, .pin])
        #expect(BorrowForcing().orderedCauses.isEmpty)
    }

    /// 경보만으로 체인이 강제되는가 — 포화는 체류와 무관하게, 확인 경보는 체류를 채웠을 때만 참이다.
    @Test(arguments: [
        (false, false, false, false), (false, false, true, false),
        (false, true, false, false), (false, true, true, true),
        (true, false, false, true), (true, false, true, true),
        (true, true, false, true), (true, true, true, true),
    ])
    func alarmForcingTruthTable(_ saturated: Bool, _ confirmed: Bool, _ dwellMet: Bool, _ expected: Bool) {
        let alarm = BorrowTriggerOutcome(saturated: saturated ? [.sevenDay: F.reset] : [:],
                                         confirmed: confirmed ? [.fiveHour: F.reset] : [:])
        #expect(BorrowPolicy.alarmForcing(alarm: alarm, dwellMet: dwellMet) == expected)
    }

    /// 강제 판정은 경보 술어를 쓰되 진리표가 그대로다 — 고정과 대기 지명은 경보 술어 밖에서 더해진다.
    @Test(arguments: [true, false])
    func forcingMatchesAlarmForcingWithoutPinOrWait(_ dwellMet: Bool) {
        let alarms = [
            BorrowTriggerOutcome.none,
            BorrowTriggerOutcome(saturated: [:], confirmed: [.sevenDay: F.reset]),
            BorrowTriggerOutcome(saturated: [.fiveHour: F.reset], confirmed: [:]),
        ]
        for alarm in alarms {
            let alarmOnly = BorrowPolicy.forcing(alarm: alarm, waitNamesDonorGroup: false, pinNamesDonorGroup: false,
                                                 dwellMet: dwellMet)
            #expect(!alarmOnly.isEmpty == BorrowPolicy.alarmForcing(alarm: alarm, dwellMet: dwellMet))
            #expect(alarmOnly.permitsEarlyReturn == !alarmOnly.isEmpty)
            let pinned = BorrowPolicy.forcing(alarm: alarm, waitNamesDonorGroup: false, pinNamesDonorGroup: true,
                                              dwellMet: dwellMet)
            #expect(pinned.causes.contains(.pin))
            #expect(pinned.causes.subtracting([.pin]) == alarmOnly.causes)
            let waiting = BorrowPolicy.forcing(alarm: alarm, waitNamesDonorGroup: true, pinNamesDonorGroup: false,
                                               dwellMet: dwellMet)
            #expect(waiting.causes.contains(.wait) == dwellMet)
            #expect(!waiting.isEmpty == (dwellMet || BorrowPolicy.alarmForcing(alarm: alarm, dwellMet: dwellMet)))
        }
    }

    /// 기증자 그룹을 겨냥한 시각 고정은 체류 없이 강제를 세우지만, 고정만 선 강제는 이른 반환을 열지 않는다.
    @Test func pinNamingDonorGroupForcesBeforeDwell() {
        for dwellMet in [false, true] {
            let forcing = BorrowPolicy.forcing(alarm: .none, waitNamesDonorGroup: false, pinNamesDonorGroup: true,
                                               dwellMet: dwellMet)
            #expect(forcing.causes == [.pin])
            #expect(!forcing.isEmpty)
            #expect(!forcing.permitsEarlyReturn)
        }
    }

    @Test func waitNamingDonorGroup() {
        let group = [BorrowGroupMember(id: "u1", configDir: "/acct/u1"), BorrowGroupMember(id: "u2", configDir: "/acct/u2")]
        #expect(BorrowPolicy.waitNamesGroup([BorrowLiveWait(account: "u2", configDir: nil)], group: group))
        #expect(BorrowPolicy.waitNamesGroup([BorrowLiveWait(account: nil, configDir: "/acct/u1")], group: group))
        #expect(!BorrowPolicy.waitNamesGroup([BorrowLiveWait(account: "u3", configDir: "/acct/u3")], group: group))
    }

    @Test func steadyDecisionOrder() {
        let met = BorrowReturnConditions(resetPassed: true, homeRecovered: false, homeBelow: true, dwellMet: true)
        let resetAndHome = BorrowReturnConditions(resetPassed: true, homeRecovered: false, homeBelow: true, dwellMet: false)
        let neither = BorrowReturnConditions(resetPassed: false, homeRecovered: false, homeBelow: true, dwellMet: true)
        let recovered = BorrowReturnConditions(resetPassed: false, homeRecovered: true, homeBelow: true, dwellMet: false)
        let none = BorrowForcing()
        let forced = BorrowForcing([.saturated])
        let pinOnly = BorrowForcing([.pin])
        let pinAndSaturated = BorrowForcing([.saturated, .pin])
        var asked = 0
        func chain(_ answer: Bool) -> () -> Bool { { asked += 1; return answer } }

        #expect(BorrowPolicy.steadyDecision(conditions: met, forcing: none, chainAvailable: chain(true)) == .unborrow)
        #expect(BorrowPolicy.steadyDecision(conditions: neither, forcing: none, chainAvailable: chain(true)) == .hold)
        #expect(asked == 0)
        #expect(BorrowPolicy.steadyDecision(conditions: resetAndHome, forcing: forced, chainAvailable: chain(true)) == .unborrow)
        #expect(asked == 0)
        // 체인이 막혔으면(플래그 꺼짐·인터록 닫힘·후보 없음) (1)·(2) 가 서지 않는 한 유지한다.
        #expect(BorrowPolicy.steadyDecision(conditions: neither, forcing: forced, chainAvailable: chain(true)) == .chainUnborrow)
        #expect(BorrowPolicy.steadyDecision(conditions: neither, forcing: forced, chainAvailable: chain(false)) == .hold)
        #expect(asked == 2)
        // 고정만 선 강제는 리셋·홈이 서 있어도 반환하지 않고 체인을 묻는다.
        #expect(BorrowPolicy.steadyDecision(conditions: resetAndHome, forcing: pinOnly,
                                            chainAvailable: chain(true)) == .chainUnborrow)
        #expect(BorrowPolicy.steadyDecision(conditions: resetAndHome, forcing: pinOnly,
                                            chainAvailable: chain(false)) == .hold)
        #expect(asked == 4)
        // 고정과 포화 경보가 함께 서면 포화가 이른 반환을 열어 체인을 묻지 않는다.
        #expect(BorrowPolicy.steadyDecision(conditions: resetAndHome, forcing: pinAndSaturated,
                                            chainAvailable: chain(true)) == .unborrow)
        #expect(asked == 4)
        // 세 조건이 서면 고정만 선 강제에서도 평소처럼 반환한다.
        #expect(BorrowPolicy.steadyDecision(conditions: met, forcing: pinOnly, chainAvailable: chain(true)) == .unborrow)
        #expect(asked == 4)
        // 리셋 전이라도 홈 사용률이 회복됐으면 리셋이 지난 때와 같다 — 체류 전에는 포화만 반환을 연다.
        #expect(BorrowPolicy.steadyDecision(conditions: recovered, forcing: none, chainAvailable: chain(true)) == .hold)
        #expect(BorrowPolicy.steadyDecision(conditions: recovered, forcing: forced, chainAvailable: chain(true)) == .unborrow)
        #expect(asked == 4)
        #expect(BorrowPolicy.steadyDecision(conditions: recovered, forcing: pinOnly,
                                            chainAvailable: chain(true)) == .chainUnborrow)
        #expect(BorrowPolicy.steadyDecision(conditions: recovered, forcing: pinOnly,
                                            chainAvailable: chain(false)) == .hold)
        #expect(asked == 6)
    }

    @Test func returnReasonFollowsDecisionAndConditions() {
        let met = BorrowReturnConditions(resetPassed: true, homeRecovered: false, homeBelow: true, dwellMet: true)
        let resetAndHome = BorrowReturnConditions(resetPassed: true, homeRecovered: false, homeBelow: true, dwellMet: false)
        #expect(BorrowPolicy.returnReason(decision: .unborrow, conditions: met) == .conditions)
        #expect(BorrowPolicy.returnReason(decision: .unborrow, conditions: resetAndHome) == .forced)
        #expect(BorrowPolicy.returnReason(decision: .chainUnborrow, conditions: resetAndHome) == .chain)
        #expect(BorrowPolicy.returnReason(decision: .hold, conditions: met) == nil)
        #expect([BorrowReturnReason.conditions, .forced, .chain].map(\.rawValue) == ["conditions", "forced", "chain"])
    }

    // MARK: - 트리거 창과 홈 창

    @Test func triggerWindowChoice() {
        #expect(BorrowTriggerOutcome(saturated: [:], confirmed: [.sevenDay: 10]).triggerWindow == .sevenDay)
        #expect(BorrowTriggerOutcome(saturated: [.fiveHour: 20], confirmed: [.sevenDay: 10]).triggerWindow == .fiveHour)
        #expect(BorrowTriggerOutcome(saturated: [.fiveHour: 20], confirmed: [.sevenDay: 30]).triggerWindow == .sevenDay)
        #expect(BorrowTriggerOutcome.none.triggerWindow == nil)
    }

    @Test func bothWindowsTriggeringPickLaterReset() {
        var history = BorrowTriggerHistory()
        let t = F.now
        let snapshot = F.snapshot(writtenAt: t, [
            F.row("cc", org: "home", five: F.window(1.0, observed: Double(t - 5), resets: Double(t + 100)),
                  seven: F.window(1.2, observed: Double(t - 5), resets: Double(t + 9000))),
        ])
        #expect(history.observe(snapshot, row: snapshot.ccRow(laneConfigDir: nil), now: t + 5,
                                confirm: BorrowPolicyConfig.homeConfirm).triggerWindow == .sevenDay)
    }

    @Test func donorCarriesGivenTriggerWindowAndHomeWindows() {
        let t = F.now
        let snapshot = F.snapshot(writtenAt: t, [
            F.row("cc", org: "home", five: F.window(0.9512, observed: Double(t - 5), resets: Double(t + 100) + 0.7),
                  seven: F.window(0.5, observed: Double(t - 1801))),
        ])
        // 체인이면 표지의 앞 기록 값을 그대로 싣는다 — 정책은 받은 값을 바꾸지 않는다.
        let donor = BorrowPolicy.donor(F.account("u3"), triggerWindow: .manual, snapshot: snapshot,
                                       laneRow: snapshot.row(id: "cc"), now: t)
        #expect(donor.id == "u3")
        #expect(donor.configDir == "/acct/u3")
        #expect(donor.triggerWindow == .manual)
        #expect(donor.homeWindows.fiveHour == BorrowWindowReading(utilizationBP: 9512, resetsAtEpoch: t + 100))
        #expect(donor.homeWindows.sevenDay == .unknown)
    }

    // MARK: - 재차용 체류

    @Test func reborrowDwell() {
        let t = F.now
        let confirmed = BorrowTriggerOutcome(saturated: [:], confirmed: [.fiveHour: F.reset])
        let saturated = BorrowTriggerOutcome(saturated: [.fiveHour: F.reset], confirmed: [:])
        #expect(!BorrowPolicy.wantsBorrow(gateOpen: true, chainMarker: false, trigger: confirmed,
                                          basis: .none(writtenAtEpoch: t - 1799), now: t))
        #expect(BorrowPolicy.wantsBorrow(gateOpen: true, chainMarker: false, trigger: confirmed,
                                         basis: .none(writtenAtEpoch: t - 1800), now: t))
        #expect(BorrowPolicy.wantsBorrow(gateOpen: true, chainMarker: false, trigger: saturated,
                                         basis: .none(writtenAtEpoch: t - 1), now: t))
        #expect(BorrowPolicy.wantsBorrow(gateOpen: true, chainMarker: true, trigger: .none,
                                         basis: .none(writtenAtEpoch: t - 1), now: t))
        #expect(BorrowPolicy.wantsBorrow(gateOpen: true, chainMarker: false, trigger: confirmed, basis: .noRecord, now: t))
        #expect(!BorrowPolicy.wantsBorrow(gateOpen: true, chainMarker: false, trigger: .none, basis: .noRecord, now: t))
        #expect(!BorrowPolicy.wantsBorrow(gateOpen: false, chainMarker: true, trigger: saturated, basis: .noRecord, now: t))
    }

    // MARK: - 인터록

    @Test func interlockCases() {
        let u1 = F.account("u1")
        #expect(BorrowInterlock.evaluate(enabled: true, inventory: [F.ccAccount, u1]))
        #expect(!BorrowInterlock.evaluate(enabled: true, inventory: [u1]))
        #expect(!BorrowInterlock.evaluate(enabled: true, inventory: [F.ccAccount, F.ccAccount, u1]))
        #expect(!BorrowInterlock.evaluate(enabled: true, inventory: [F.account("cc", reserved: false, unattended: .disabled)]))
        #expect(!BorrowInterlock.evaluate(enabled: true, inventory: [F.account("cc", reserved: true, unattended: .enabled)]))
        #expect(!BorrowInterlock.evaluate(enabled: false, inventory: [F.ccAccount, u1]))
        #expect(!BorrowInterlock.evaluate(enabled: true, inventory: nil))
    }

    // MARK: - 증인 술어

    private static func witnessUsage(writtenAt: Int64, org: String?) -> BorrowUsageSnapshot {
        F.snapshot(writtenAt: writtenAt, [F.row("cc", org: org, five: nil, seven: nil, configDir: "/acct/cc")])
    }

    /// 증인은 도장과 신선도만 본다. cc 행의 조직이 무엇이든, 비어 있든, 행이 없든 답이 같다.
    @Test func witnessPredicate() {
        let stamp = F.now
        func witnessed(_ usage: BorrowUsageSnapshot?, now: Int64 = F.now + 30) -> Bool {
            BorrowPolicy.publishWitnessed(usage: usage, recordWrittenAt: stamp, now: now)
        }
        for org in ["home", "donor", nil] {
            #expect(!witnessed(Self.witnessUsage(writtenAt: stamp - 1, org: org)))
            #expect(!witnessed(Self.witnessUsage(writtenAt: stamp, org: org)))
            #expect(witnessed(Self.witnessUsage(writtenAt: stamp + 1, org: org)))
        }
        #expect(!witnessed(F.snapshot(writtenAt: stamp, [])))
        #expect(witnessed(F.snapshot(writtenAt: stamp + 1, [])))
        #expect(!witnessed(nil))
        // 신선도 경계.
        #expect(witnessed(Self.witnessUsage(writtenAt: stamp + 1, org: "home"), now: stamp + 181))
        #expect(!witnessed(Self.witnessUsage(writtenAt: stamp + 1, org: "home"), now: stamp + 182))
    }
}

/// 5시간 한도 없는 행 — 표본·후보·반환이 5시간 축을 빼고 주간 축만 본다. 한도 여부를 모르는 행과 한도 있는
/// 행은 두 축 그대로다.
@Suite(.offPool) struct BorrowPolicyFiveHourUnlimitedTests {
    private typealias F = BorrowPolicyFixture

    /// 관측은 기준 시각 10초 전. `five` 가 `nil` 이면 5시간 창이 없다. `fiveResets` 의 기본은 관측+5h 다.
    private static func row(_ id: String, five: Double?, seven: Double?, unlimited: Bool,
                            fiveResets: Double? = nil) -> BorrowUsageRow {
        let observed = Double(F.now - 10)
        return F.row(id, org: "o\(id)",
                     five: five.map { F.window($0, observed: observed, resets: fiveResets ?? observed + 18_000) },
                     seven: seven.map { F.window($0, observed: observed) },
                     fiveHourUnlimited: unlimited)
    }

    private static func screen(_ rows: [BorrowUsageRow]) -> BorrowCandidateScreen {
        BorrowPolicy.screenCandidates(inventory: rows.compactMap(\.id).map { F.account($0) },
                                      snapshot: F.snapshot(writtenAt: F.now, rows), now: F.now,
                                      excludedGroups: BorrowExcludedGroups(), excludedIDs: [])
    }

    /// 한도 없는 계정만 남아도 — 5시간 0·관측+5h 인 행과 5시간 창이 없는 행 모두 — 주간 순위로 후보가 선다.
    /// 한도 없는 행의 5시간 0.95 는 후보 바닥에 걸리지 않고 순위에도 들지 않는다.
    @Test func unlimitedOnlyCandidatesRankByWeekly() {
        let screen = Self.screen([
            Self.row("a", five: 0, seven: 0.3, unlimited: true),
            Self.row("b", five: nil, seven: 0.1, unlimited: true),
            Self.row("c", five: 0.95, seven: 0.5, unlimited: true),
        ])
        #expect(screen.ranked.map(\.id) == ["b", "a", "c"])
        #expect(screen.tokens.isEmpty)
    }

    /// 한도 없는 행의 주간 바닥과 주간 창 요구는 그대로이고, 모르는 행은 5시간 창이 없으면 모름, 한도 있는 행은
    /// 5시간 바닥에 걸린다.
    @Test func otherRowsKeepBothAxes() {
        let screen = Self.screen([
            Self.row("limited", five: 0.75, seven: 0.1, unlimited: false),
            Self.row("unknown", five: nil, seven: 0.1, unlimited: false),
            Self.row("full", five: 0, seven: 0.95, unlimited: true),
            Self.row("noweek", five: 0, seven: nil, unlimited: true),
            Self.row("ok", five: 0.1, seven: 0.2, unlimited: false),
        ])
        #expect(screen.ranked.map(\.id) == ["ok"])
        #expect(screen.tokens == ["limited": .fiveHourFloor, "unknown": .windowUnknown, "full": .sevenDayFloor,
                                  "noweek": .windowUnknown])
    }

    /// 한도 없는 행과 한도 있는 행이 섞이면 한도 없는 행은 `1 − u7`, 한도 있는 행은 `min(1 − u5, 1 − u7)` 로 견준다.
    @Test func mixedRankingUsesEachRowsAxes() {
        let screen = Self.screen([
            Self.row("limited", five: 0.5, seven: 0.1, unlimited: false),   // 0.5
            Self.row("free", five: 0.9, seven: 0.4, unlimited: true),       // 0.6
        ])
        #expect(screen.ranked.map(\.id) == ["free", "limited"])
    }

    /// 표본은 한도 없는 행의 5시간 창을 담지 않는다 — 5시간 1.0 은 홈 트리거도 기증자 경보도 세우지 않는다.
    @Test func sampleDropsTheFiveHourWindowOfUnlimitedRows() {
        let t = F.now
        let unlimited = Self.row("cc", five: 1.0, seven: 0.2, unlimited: true)
        let limited = Self.row("cc", five: 1.0, seven: 0.2, unlimited: false)
        let sample = BorrowPolicy.sample(unlimited, writtenAt: t, now: t)
        #expect(sample?.windows[.fiveHour] == nil)
        #expect(sample?.windows[.sevenDay] != nil)
        #expect(BorrowPolicy.sample(Self.row("cc", five: 1.0, seven: nil, unlimited: true),
                                    writtenAt: t, now: t) == nil)

        for (row, triggered) in [(unlimited, false), (limited, true)] {
            var history = BorrowTriggerHistory()
            let snapshot = F.snapshot(writtenAt: t, [row])
            #expect(history.observe(snapshot, row: snapshot.ccRow(laneConfigDir: nil), now: t + 5,
                                    confirm: BorrowPolicyConfig.homeConfirm).isTriggered == triggered)
            var alarm = BorrowTriggerHistory()
            #expect(alarm.observe(snapshot, row: snapshot.ccRow(laneConfigDir: nil), now: t + 5,
                                  confirm: BorrowPolicyConfig.donorAlarmConfirm).isTriggered == triggered)
        }
    }

    /// `donor()` 가 같은 판독 cc 행의 한도 상태를 넘긴다.
    @Test func donorCarriesTheCcRowLimitState() {
        let t = F.now
        for unlimited in [true, false] {
            let snapshot = F.snapshot(writtenAt: t, [
                F.row("cc", org: "home", five: F.window(0, observed: Double(t - 5)),
                      seven: F.window(0.5, observed: Double(t - 5)), configDir: "/acct/cc", fiveHourUnlimited: unlimited),
            ])
            let donor = BorrowPolicy.donor(F.account("u3"), triggerWindow: .sevenDay, snapshot: snapshot,
                                           laneRow: snapshot.row(id: "cc"), now: t)
            #expect(donor.homeFiveHourUnlimited == unlimited)
        }
        let empty = F.snapshot(writtenAt: t, [])
        #expect(!BorrowPolicy.donor(F.account("u3"), triggerWindow: .manual, snapshot: empty,
                                    laneRow: nil, now: t).homeFiveHourUnlimited)
    }

    /// 다른 계정이 레인에 묶였으면 홈 창과 제외 그룹이 cc 행이 아니라 묶인 계정의 행에서 온다. 레인에 든 계정을
    /// 모르면 홈 창도 모른다.
    @Test func laneRowSuppliesHomeWindowsAndTheExcludedGroup() {
        let t = F.now
        let snapshot = F.snapshot(writtenAt: t, [
            F.row("cc", org: "cc-org", five: F.window(1.0, observed: Double(t - 5)),
                  seven: F.window(1.0, observed: Double(t - 5))),
            F.row("r1", org: "r1-org", five: F.window(0.2, observed: Double(t - 5)),
                  seven: F.window(0.3, observed: Double(t - 5))),
        ])
        let bound = snapshot.laneRow(.bound("r1"), laneConfigDir: "/acct/cc")
        let donor = BorrowPolicy.donor(F.account("u3"), triggerWindow: .manual, snapshot: snapshot, laneRow: bound, now: t)
        #expect(donor.homeWindows.fiveHour.utilizationBP == 2000)
        #expect(donor.homeWindows.sevenDay.utilizationBP == 3000)
        #expect(BorrowPolicy.excludedGroups(snapshot: snapshot, laneRow: bound, homeOrg: nil, waits: [],
                                            inventory: []).own == ["org:r1-org"])

        let unreadable = snapshot.laneRow(.unreadable, laneConfigDir: "/acct/cc")
        let blind = BorrowPolicy.donor(F.account("u3"), triggerWindow: .manual, snapshot: snapshot, laneRow: unreadable,
                                       now: t)
        #expect(blind.homeWindows == .unknown)
    }

    /// 차용 중에도 홈 조직의 최신 관측이 보이면 반환 조건이 기록된 홈 창 대신 그 값을 쓴다.
    @Test func returnConditionsUseTheLatestHomeObservation() {
        let t = F.now
        func met(five: Double) -> Bool {
            let observation = BorrowHomeObservation(orgHash: "home", success: UsageCollectionSuccess(
                fiveHour: UsageCollectionWindow(utilization: five, resetsAtEpoch: t + 3600),
                sevenDay: UsageCollectionWindow(utilization: 0.1, resetsAtEpoch: t + 86_400),
                observedAtEpoch: t - 60))
            let live = BorrowPolicy.homeLive(observations: [observation], homeOrg: "home", now: t)
            // 기록된 5시간 창은 하한 이상이고 리셋은 지났다.
            let record = Self.record(trigger: .fiveHour, home: Self.home(fiveResets: t - 60, sevenResets: t - 60),
                                     unlimited: false)
            return BorrowPolicy.returnConditions(record: record, live: live, now: t).homeBelow
        }
        #expect(met(five: 0.1))
        #expect(!met(five: 0.99))
    }

    private static func record(trigger: BorrowTriggerWindow?, home: BorrowHomeWindows,
                               unlimited: Bool) -> BorrowRecord {
        BorrowRecord(phase: .borrowed(.steady), laneConfigDir: "/acct/cc",
                     donor: BorrowRecordDonor(id: "u1", configDir: "/acct/u1",
                                              group: [BorrowGroupMember(id: "u1", configDir: "/acct/u1")]),
                     triggerWindow: trigger, homeWindows: home, home: "home-slug", sinceEpoch: F.now - 3600,
                     nonce: "n1", writtenAtEpoch: F.now - 3600, notBeforeEpoch: nil, attempt: 0,
                     homeFiveHourUnlimited: unlimited)
    }

    private static func home(fiveResets: Int64?, sevenResets: Int64?) -> BorrowHomeWindows {
        BorrowHomeWindows(fiveHour: BorrowWindowReading(utilizationBP: 9500, resetsAtEpoch: fiveResets),
                          sevenDay: BorrowWindowReading(utilizationBP: 3000, resetsAtEpoch: sevenResets))
    }

    /// 홈 한도 없음 기록은 반환 하한을 주간만 보고, 트리거 창이 5시간이어도 리셋과 회복을 주간 창으로 본다.
    /// 기록이 거짓이면 지금 동작 그대로다.
    @Test func returnConditionsLookOnlyAtTheWeeklyAxis() {
        let t = F.now
        let live = BorrowHomeLive(fiveHour: 0.95, sevenDay: 0.5)
        let weeklyPassed = Self.home(fiveResets: t + 600, sevenResets: t - 1)
        #expect(BorrowPolicy.returnConditions(record: Self.record(trigger: .fiveHour, home: weeklyPassed, unlimited: true),
                                              live: live, now: t).isMet)
        #expect(!BorrowPolicy.returnConditions(record: Self.record(trigger: .fiveHour, home: weeklyPassed, unlimited: false),
                                               live: live, now: t).isMet)

        let weeklyAhead = Self.home(fiveResets: t - 1, sevenResets: t + 600)
        let ahead = BorrowPolicy.returnConditions(record: Self.record(trigger: .fiveHour, home: weeklyAhead, unlimited: true),
                                                  live: live, now: t)
        #expect(!ahead.resetPassed && ahead.homeRecovered)
        #expect(ahead.homeBelow && ahead.isMet)
        #expect(!BorrowPolicy.returnConditions(record: Self.record(trigger: .sevenDay, home: weeklyPassed, unlimited: true),
                                               live: BorrowHomeLive(fiveHour: 0.1, sevenDay: 0.9), now: t).isMet)
    }

    /// 따질 리셋이 없으면(수동·거부·리셋 모름) 한도 없음 기록은 주간 축만 본다 — 주간 실시간 창을 모르면 기록한
    /// 주간 창으로 본다.
    @Test(arguments: [BorrowTriggerWindow.manual, .rejected])
    func withoutAResetOnlyTheWeeklyAxisIsChecked(trigger: BorrowTriggerWindow) {
        let t = F.now
        let home = Self.home(fiveResets: nil, sevenResets: nil)
        let unlimited = Self.record(trigger: trigger, home: home, unlimited: true)
        #expect(BorrowPolicy.returnConditions(record: unlimited, live: BorrowHomeLive(fiveHour: nil, sevenDay: 0.5),
                                              now: t).isMet)
        #expect(BorrowPolicy.returnConditions(record: unlimited, live: BorrowHomeLive(fiveHour: 0.99, sevenDay: 0.5),
                                              now: t).isMet)
        #expect(BorrowPolicy.returnConditions(record: unlimited, live: BorrowHomeLive(fiveHour: 0.1, sevenDay: nil),
                                              now: t).isMet)
        #expect(!BorrowPolicy.returnConditions(record: unlimited, live: BorrowHomeLive(fiveHour: 0.1, sevenDay: 0.95),
                                               now: t).isMet)
        let limited = Self.record(trigger: trigger, home: home, unlimited: false)
        #expect(!BorrowPolicy.returnConditions(record: limited, live: BorrowHomeLive(fiveHour: nil, sevenDay: 0.5),
                                               now: t).isMet)
        let fiveUnknown = Self.record(trigger: .fiveHour, home: Self.home(fiveResets: t - 1, sevenResets: nil),
                                      unlimited: true)
        #expect(BorrowPolicy.returnConditions(record: fiveUnknown, live: BorrowHomeLive(fiveHour: nil, sevenDay: 0.5),
                                              now: t).isMet)
    }
}

/// 공유 단 — 1단·2단이 고르지 못했을 때 기증자 디렉터리가 쓰이는 중인 계정을 고른다.
@Suite(.offPool) struct BorrowPolicyShareTests {
    private typealias F = BorrowPolicyFixture

    private static func live(_ id: String) -> DirLiveness {
        .live(resolvedPath: "/acct/\(id)", counted: DirUsage(bySpelling: [.defaulted: [7]]))
    }

    private static func census(live ids: Set<String>) -> (String) -> DirLiveness {
        { dir in
            let id = String(dir.dropFirst("/acct/".count))
            return ids.contains(id) ? live(id) : .idle(resolvedPath: dir)
        }
    }

    /// 1단 후보가 하나라도 있으면 공유하지 않는다. 모두 쓰이는 중일 때만 순위 첫 계정을 공유로 고르고,
    /// `free` 의 보유자는 비어 있다.
    @Test func shareTierWaitsForTiersOneAndTwo() {
        let inventory = ["a", "b"].map { F.account($0) }
        let screen = BorrowCandidateScreen(ranked: inventory, tokens: [:])
        let tierOne = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { _ in .free },
                                                census: Self.census(live: ["a"]))
        #expect(tierOne.chosen?.id == "b" && !tierOne.share)
        #expect(tierOne.toleratedHolders == nil)

        let shared = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { _ in .free },
                                               census: Self.census(live: ["a", "b"]))
        #expect(shared.chosen?.id == "a" && shared.share)
        #expect(shared.toleratedHolders == [])
        #expect(shared.tokens == ["a": .censusLive, "b": .censusLive])
    }

    /// 2단에 걸린 계정이 있어도 2단이 고르면 공유하지 않는다. 쓰이는 중인 `agedGrants` 계정은 공유 단이
    /// 분류 때의 구성원을 보유자로 싣고 고른다.
    @Test func agedGrantsAccountIsSharedWithItsMembers() {
        let inventory = ["a", "b"].map { F.account($0) }
        let screen = BorrowCandidateScreen(ranked: inventory, tokens: [:])
        let members = [BorrowGroupMember(id: "a", configDir: "/acct/a/")]
        let aged = RouterLeaseClassification.agedGrants(members: members)
        let agedB = RouterLeaseClassification.agedGrants(members: [BorrowGroupMember(id: "b", configDir: "/acct/b")])
        let tierTwo = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { $0.id == "b" ? agedB : .free },
                                                census: Self.census(live: ["a"]))
        #expect(tierTwo.chosen?.id == "b" && !tierTwo.share)

        let shared = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { $0.id == "a" ? aged : .liveWait },
                                               census: Self.census(live: ["a"]))
        #expect(shared.chosen?.id == "a" && shared.share)
        #expect(shared.toleratedHolders == members)
        #expect(shared.tokens == ["a": .leaseMemberBusy, "b": .leaseWait])
    }

    /// 갓 쓰인 `grant`·대기·판정불가 임대와 판정불가 센서스는 공유 단에서도 받지 않는다.
    @Test func excludedClassesStayExcluded() {
        let inventory = ["a", "b", "c", "d"].map { F.account($0) }
        let screen = BorrowCandidateScreen(ranked: inventory, tokens: [:])
        let classes: [String: RouterLeaseClassification] = ["a": .youngGrant, "b": .liveWait, "c": .undecidable]
        let census: (String) -> DirLiveness = { dir in
            dir == "/acct/d" ? F.undeterminable(dir, [.queryNonexistent]) : Self.live(String(dir.dropFirst(6)))
        }
        let none = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { classes[$0.id] ?? .free },
                                             census: census)
        #expect(none.chosen == nil && !none.share)
        #expect(none.tokens == ["a": .leaseGrantYoung, "b": .leaseWait, "c": .leaseTableUndecidable,
                                "d": .censusUndeterminable])
        #expect(none.censusCauses == ["query_nonexistent"])
    }

    /// 실행 임대가 쥔 계정은 센서스가 `live` 여도 공유 단에서 건너뛰고 `lease_runner` 를 남긴다.
    @Test func runnerHeldIsSkippedByTheShareTier() {
        let inventory = ["a", "b"].map { F.account($0) }
        let screen = BorrowCandidateScreen(ranked: inventory, tokens: [:])
        let shared = BorrowPolicy.firstPassing(screen, inventory: inventory,
                                               lease: { $0.id == "a" ? .runnerHeld : .free },
                                               census: Self.census(live: ["a", "b"]))
        #expect(shared.chosen?.id == "b" && shared.share)
        #expect(shared.tokens == ["a": .leaseRunner, "b": .censusLive])
        let none = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { _ in .runnerHeld },
                                             census: Self.census(live: ["a", "b"]))
        #expect(none.chosen == nil && !none.share)
        #expect(none.tokens == ["a": .leaseRunner, "b": .leaseRunner])
    }

    /// 보호받는 쪽도 두 단을 공유 단보다 먼저 본다. 공유 단에서는 보호받지 않는 쪽이 먼저다.
    @Test func heldOrderingAcrossTheShareTier() {
        let inventory = ["a", "b"].map { F.account($0) }
        let screen = BorrowCandidateScreen(ranked: inventory, tokens: [:])
        let heldTierOne = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { _ in .free },
                                                    census: Self.census(live: ["b"]), held: { $0.id == "a" })
        #expect(heldTierOne.chosen?.id == "a" && !heldTierOne.share)

        let unheldFirst = BorrowPolicy.firstPassing(screen, inventory: inventory, lease: { _ in .free },
                                                    census: Self.census(live: ["a", "b"]), held: { $0.id == "a" })
        #expect(unheldFirst.chosen?.id == "b" && unheldFirst.share)
        let onlyHeld = BorrowPolicy.firstPassing(screen, inventory: inventory,
                                                 lease: { $0.id == "a" ? .free : .liveWait },
                                                 census: Self.census(live: ["a", "b"]), held: { $0.id == "a" })
        #expect(onlyHeld.chosen?.id == "a" && onlyHeld.share)
    }

    /// 공유 기증자는 공유 표지를 싣는다.
    @Test func donorCarriesTheShareMark() {
        let snapshot = F.snapshot(writtenAt: F.now - 5, [
            F.row("cc", org: "cc-org", five: F.window(1.0, observed: Double(F.now - 15)),
                  seven: F.window(0.3, observed: Double(F.now - 15))),
        ])
        let donor = BorrowPolicy.donor(F.account("a"), triggerWindow: .fiveHour, snapshot: snapshot,
                                       laneRow: snapshot.row(id: "cc"), now: F.now, share: true)
        #expect(donor.share)
        #expect(!BorrowPolicy.donor(F.account("a"), triggerWindow: .fiveHour, snapshot: snapshot,
                                    laneRow: snapshot.row(id: "cc"), now: F.now).share)
    }

    /// 점검 주기에 레인 CLI 의 갱신 창·시계 허용·틱 주기를 더해도 공유 종료 여유 안이다 — 공유가 레인 CLI 의
    /// 갱신 창에 닿기 전에 점검이 반환을 시작한다. 시작 여유는 종료 여유보다 넉넉하다.
    @Test func shareMarginsLeaveRoomForACheck() {
        let refresh = LoginJudgePolicy.cliRefreshWindow.components.seconds
        let clock = LoginJudgePolicy.clockAllowance.components.seconds
        #expect(BorrowPolicyConfig.shareCheckSeconds + refresh + clock + BorrowPolicyConfig.tickPeriodSeconds
                <= BorrowPolicyConfig.shareEndMarginSeconds)
        #expect(BorrowPolicyConfig.shareEndMarginSeconds < BorrowPolicyConfig.shareStartMarginSeconds)
    }
}
