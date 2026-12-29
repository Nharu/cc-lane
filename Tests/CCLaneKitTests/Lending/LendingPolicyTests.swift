import Foundation
import Testing
@testable import CCLaneKit

/// 대여 결정. 해석된 값만 넣는 순수 계산이라 파일·시계에 닿지 않는다.
@Suite(.offPool) struct LendingPolicyTests {
    private typealias F = BorrowPolicyFixture
    private static let now: Int64 = 1_800_000_000

    // MARK: 고정물

    private static func window(_ utilization: Double, resetsIn: Double?, observedAgo: Double = 30) -> LendingWindow {
        LendingWindow(utilization: utilization, resetsAtEpoch: resetsIn.map { Double(Self.now) + $0 },
                      observedAtEpoch: Double(Self.now) - observedAgo)
    }

    private static func bp(_ value: Int64) -> Double { Double(value) / Double(LendingPolicyConfig.fullBp) }

    /// `now` 에서 끝나는 360초 간격 표본 열. u7 은 `rate` bp/h 로 올라 `now` 에 `u7` 이 된다.
    private static func history(u7: Int64, resetsAt: Int64, rate: Int64 = 100, hours: Int64 = 24) -> [LendingSample] {
        (0...(hours * 10)).reversed().map { k in
            LendingSample(at: Self.now - k * 360, u5: 1000, u7: u7 - k * rate / 10, resetsAt: resetsAt, lent: false)
        }
    }

    private static func state(_ samples: [LendingSample] = [], headroomOpen: Bool = false) -> LendingState {
        var state = LendingState.empty
        state.samples = samples
        state.headroomOpen = headroomOpen
        return state
    }

    private static let fiveHour = window(0.1, resetsIn: 3600)

    private static func input(fiveHour: LendingWindow? = Self.fiveHour, sevenDay: LendingWindow?,
                              ccHoldsOwn: Bool = true,
                              override: LendingOverride = .auto, autoLendingEffective: Bool = true,
                              state: LendingState, lentLive: Int64 = 0,
                              netArmed: Bool = true, donorReady: Bool = true,
                              unattendedHeadroomBp: Int64 = 0) -> LendingInput {
        LendingInput(now: Self.now, fiveHour: fiveHour, sevenDay: sevenDay, ccHoldsOwn: ccHoldsOwn,
                     override: override, autoLendingEffective: autoLendingEffective, state: state,
                     lentLive: lentLive, netArmed: netArmed, donorReady: donorReady,
                     unattendedHeadroomBp: unattendedHeadroomBp)
    }

    /// u7 = 4800, 리셋 18.5시간 뒤, 표본 기울기 100 bp/h 의 기준 입력. 리셋까지는 초로 준다.
    private static func v35(unattendedHeadroomBp: Int64 = 0, headroomOpen: Bool = false,
                            secondsToReset: Int64 = 66_600) -> LendingInput {
        input(sevenDay: window(bp(4800), resetsIn: Double(secondsToReset)),
              state: state(history(u7: 4800, resetsAt: Self.now + secondsToReset), headroomOpen: headroomOpen),
              unattendedHeadroomBp: unattendedHeadroomBp)
    }

    // MARK: keep 와 lendable

    @Test func v35WorkedExampleLends1850() {
        let decision = LendingPolicy.decide(Self.v35())
        #expect(decision.state == .open)
        #expect(decision.reason == nil)
        #expect(decision.rateBpPerHour == 100)
        #expect(decision.rateSource == "r_12h")
        #expect(decision.pBp == 1850)
        #expect(decision.mBp == 1500)
        #expect(decision.keepBp == 3350)
        #expect(decision.ceilingBp == 6650)
        #expect(decision.lendableBp == 1850)
        #expect(decision.pWaived == false)
        #expect(decision.mode == "auto")
        #expect(decision.untilEpoch == nil)
        #expect(decision.resetsAtEpoch == Self.now + 66_600)
    }

    @Test func decisionKeysAreInContractOrder() {
        guard case .object(let object) = LendingPolicy.decide(Self.v35()).value else {
            Issue.record("결정이 객체가 아니다"); return
        }
        #expect(object.keys == ["state", "reason", "mode", "until_epoch", "p_waived", "evaluated_at_epoch",
                                "resets_at_epoch", "keep_bp", "ceiling_bp", "lendable_bp", "rate_bp_per_h",
                                "rate_source", "p_bp", "m_bp", "net_armed", "donor_ready", "lent_live",
                                "trip_until_epoch"])
    }

    @Test func flatHistoryFallsToTheRateFloor() {
        let resets = Self.now + 66_600
        let decision = LendingPolicy.decide(Self.input(sevenDay: Self.window(Self.bp(3000), resetsIn: 66_600),
                                                       state: Self.state(Self.history(u7: 3000, resetsAt: resets,
                                                                                      rate: 0))))
        #expect(decision.rateSource == "floor")
        #expect(decision.rateBpPerHour == 50)
        #expect(decision.pBp == 925)
    }

    @Test func marginIsHalfOfPWhenThatExceedsTheFloor() {
        // 36시간 · 100 bp/h 이면 P = 3600, M = 1800.
        let decision = LendingPolicy.decide(Self.v35(secondsToReset: 129_600))
        #expect(decision.pBp == 3600)
        #expect(decision.mBp == 1800)
    }

    // MARK: 지평과 표본 이력

    @Test func resetBeyondTheHorizonCloses() {
        #expect(LendingPolicy.decide(Self.v35(secondsToReset: 129_600)).reason != .horizon)
        #expect(LendingPolicy.decide(Self.v35(secondsToReset: 129_601)).reason == .horizon)
    }

    @Test func historyShorterThanTwelveHoursCloses() {
        let resets = Self.now + 66_600
        let seven = Self.window(Self.bp(4800), resetsIn: 66_600)
        let short = Self.history(u7: 4800, resetsAt: resets).filter { Self.now - $0.at < 43_200 }
        #expect(LendingPolicy.decide(Self.input(sevenDay: seven, state: Self.state(short))).reason == .historyShort)
        let enough = Self.history(u7: 4800, resetsAt: resets).filter { Self.now - $0.at <= 43_200 }
        #expect(LendingPolicy.decide(Self.input(sevenDay: seven, state: Self.state(enough))).reason == nil)
    }

    @Test func lentAndOtherResetSamplesDoNotCountAsHistory() {
        let resets = Self.now + 66_600
        let seven = Self.window(Self.bp(4800), resetsIn: 66_600)
        let lent = Self.history(u7: 4800, resetsAt: resets).map {
            LendingSample(at: $0.at, u5: $0.u5, u7: $0.u7, resetsAt: $0.resetsAt, lent: true)
        }
        #expect(LendingPolicy.decide(Self.input(sevenDay: seven, state: Self.state(lent))).reason == .historyShort)
        let otherWeek = Self.history(u7: 4800, resetsAt: resets + 121)
        #expect(LendingPolicy.decide(Self.input(sevenDay: seven, state: Self.state(otherWeek))).reason == .historyShort)
        var interval = Self.state(Self.history(u7: 4800, resetsAt: resets))
        interval.lentIntervals = [LendingInterval(from: Self.now - 90_000, to: Self.now - 43_200)]
        #expect(LendingPolicy.decide(Self.input(sevenDay: seven, state: interval)).reason == .historyShort)
    }

    /// 창 안 10분 칸의 절반(72칸 가운데 36칸)이 차야 기울기가 있다.
    @Test func slopeNeedsHalfTheBuckets() {
        func samples(_ buckets: Int64) -> [LendingSample] {
            (0..<buckets).map { b in
                LendingSample(at: Self.now - b * 600, u5: nil, u7: 1000 + (buckets - b) * 10, resetsAt: Self.now,
                              lent: false)
            }
        }
        #expect(LendingPolicy.slope(samples(36), now: Self.now, window: 43_200) != nil)
        #expect(LendingPolicy.slope(samples(72), now: Self.now, window: 43_200) != nil)
        #expect(LendingPolicy.slope(samples(35), now: Self.now, window: 43_200) == nil)
    }

    /// 사람 100 bp/h 의 24시간 열에서 15시간 전부터 9시간 전까지 300 bp/h 대여가 있었고 지금은 끝났다.
    /// 대여 구간의 소모가 r_12h·r_24h 에 남지 않는다 — 첫·끝 표본의 차이로 재면 r_24h 가 150 이다.
    @Test func lentSpanDoesNotRaiseTheSlopeAfterTheLoanEnds() {
        let resets = Self.now + 66_600
        let start = Self.now - 86_400
        let (lendFrom, lendTo) = (Self.now - 54_000, Self.now - 32_400)
        var u7: Int64 = 2400
        var samples: [LendingSample] = []
        for at in stride(from: start, through: Self.now, by: 360) {
            if at > start { u7 += at - 360 >= lendFrom && at <= lendTo ? 30 : 10 }
            samples.append(LendingSample(at: at, u5: 1000, u7: u7, resetsAt: resets,
                                         lent: at >= lendFrom && at <= lendTo))
        }
        #expect(u7 == 6000)
        var state = Self.state(samples)
        state.lentIntervals = [LendingInterval(from: lendFrom, to: lendTo)]
        let decision = LendingPolicy.decide(Self.input(sevenDay: Self.window(Self.bp(6000), resetsIn: 66_600),
                                                       state: state))
        #expect(decision.rateBpPerHour == 100)
        #expect(decision.rateSource == "r_12h")
        #expect(decision.pBp == 1850)
        #expect(LendingPolicy.slope(samples, lentIntervals: state.lentIntervals, now: Self.now, window: 86_400)
                    == 100)

        // 표본에 대여 표시가 없어도 구간만으로 그 사이의 쌍이 빠진다.
        let unmarked = samples.map {
            LendingSample(at: $0.at, u5: $0.u5, u7: $0.u7, resetsAt: $0.resetsAt, lent: false)
        }
        #expect(LendingPolicy.slope(unmarked, lentIntervals: state.lentIntervals, now: Self.now, window: 86_400)
                    == 100)
        #expect(LendingPolicy.slope(unmarked, now: Self.now, window: 86_400) == 150)
    }

    /// 임대 표를 판정할 수 없던 발행은 대여 표본과 대여 구간으로 남아 예측에서 빠지지만, 트립와이어는 세우지
    /// 않는다.
    @Test func undecidableLeaseTableRoundIsExcludedLikeALoan() {
        let state = LendingState.empty.advanced(LendingObservation(
            now: Self.now, publishIntervalSeconds: 60, fiveHour: Self.window(1.0, resetsIn: 3600),
            sevenDay: Self.window(0.48, resetsIn: 66_600), lentLive: nil))
        #expect(state.samples.map(\.lent) == [true])
        #expect(state.lentIntervals == [LendingInterval(from: Self.now, to: Self.now)])
        #expect(state.trip == nil)
    }

    // MARK: 무인 여유 이력

    @Test func unattendedHeadroomHasHysteresis() {
        let opensBelow = LendingPolicy.decide(Self.v35(unattendedHeadroomBp: 2999))
        #expect(opensBelow.reason == nil)
        #expect(opensBelow.headroomOpen)
        let staysClosed = LendingPolicy.decide(Self.v35(unattendedHeadroomBp: 3000))
        #expect(staysClosed.reason == .headroom)
        #expect(!staysClosed.headroomOpen)

        let staysOpen = LendingPolicy.decide(Self.v35(unattendedHeadroomBp: 4999, headroomOpen: true))
        #expect(staysOpen.reason == nil)
        #expect(staysOpen.headroomOpen)
        let closesAt = LendingPolicy.decide(Self.v35(unattendedHeadroomBp: 5000, headroomOpen: true))
        #expect(closesAt.reason == .headroom)
        #expect(!closesAt.headroomOpen)
    }

    @Test func unattendedHeadroomSumsEnabledUnreservedKnownWeeks() {
        let inventory = [F.ccAccount, F.account("u1"), F.account("u2"), F.account("off", unattended: .disabled),
                         F.account("blind")]
        let observed = Double(F.now - 10)
        func seven(_ utilization: Double) -> BorrowUsageWindow { F.window(utilization, observed: observed) }
        let snapshot = F.snapshot(writtenAt: F.now, [
            F.row("cc", org: "o-cc", five: seven(0.1), seven: seven(0.1)),
            F.row("u1", org: "o-u1", five: seven(0.1), seven: seven(0.6)),
            F.row("u2", org: "o-u2", five: nil, seven: seven(0.75)),
            F.row("off", org: "o-off", five: nil, seven: seven(0.2)),
            F.row("blind", org: "o-blind", five: nil, seven: nil),
        ])
        #expect(LendingPolicy.unattendedHeadroomBp(inventory: inventory, snapshot: snapshot, now: F.now)
                    == 4000 + 2500)
        #expect(LendingPolicy.unattendedHeadroomBp(inventory: inventory, snapshot: nil, now: F.now) == 0)
    }

    /// 창 관측 나이는 출처 TTL(1800초)로 잰다. 계정별 수집 간격(300~360초)만큼 지난 창도 알려짐이다.
    @Test func lendingWindowAgeFollowsTheSourceTTL() {
        #expect(LendingPolicyConfig.staleSeconds == 1800)
        let base = Self.v35()
        func reason(age: Double) -> LendingReason? {
            LendingPolicy.decide(Self.input(fiveHour: Self.window(0.1, resetsIn: 3600, observedAgo: age),
                                            sevenDay: Self.window(Self.bp(4800), resetsIn: 66_600, observedAgo: age),
                                            state: base.state)).reason
        }
        for age in [200.0, 240, 300, 301, 360, 1799, 1800] { #expect(reason(age: age) == nil) }
        #expect(reason(age: 1801) == .windowStale)
    }

    @Test func unattendedHeadroomCountsWeeksWithinTheSourceTTL() {
        let inventory = [F.account("u1"), F.account("u2")]
        let snapshot = F.snapshot(writtenAt: F.now, [
            F.row("u1", org: "o-u1", five: nil, seven: F.window(0.6, observed: Double(F.now - 240))),
            F.row("u2", org: "o-u2", five: nil, seven: F.window(0.75, observed: Double(F.now - 1801))),
        ])
        #expect(LendingPolicy.unattendedHeadroomBp(inventory: inventory, snapshot: snapshot, now: F.now) == 4000)
        let staleFile = F.snapshot(writtenAt: F.now - 181, [
            F.row("u1", org: "o-u1", five: nil, seven: F.window(0.6, observed: Double(F.now - 240))),
        ])
        #expect(LendingPolicy.unattendedHeadroomBp(inventory: inventory, snapshot: staleFile, now: F.now) == 0)
    }

    // MARK: 기증 후보와 체류

    private static func observed(_ utilization: Double) -> BorrowUsageWindow {
        F.window(utilization, observed: Double(F.now - 10))
    }

    private static func donorSnapshot(five: Double, seven: Double, donorOrg: String = "o-u1") -> BorrowUsageSnapshot {
        F.snapshot(writtenAt: F.now, [
            F.row("cc", org: "o-cc", five: observed(0.2), seven: observed(0.2)),
            F.row("u1", org: donorOrg, five: observed(five), seven: observed(seven)),
        ])
    }

    private static func donorReady(five: Double = 0.1, seven: Double = 0.1, donorOrg: String = "o-u1",
                                   loggedIn: Set<String> = ["u1"], seen: Int64? = nil) -> Bool {
        LendingPolicy.donorReady(inventory: [F.ccAccount, F.account("u1")],
                                 snapshot: donorSnapshot(five: five, seven: seven, donorOrg: donorOrg),
                                 loggedIn: loggedIn, laneConfigDir: "/acct/cc", occupant: .unbound, homeOrg: "o-cc",
                                 now: F.now, homeTriggerSeenEpoch: seen, publishIntervalSeconds: 60)
    }

    /// 후보에서 빼는 레인 그룹은 풀 판독이 정한다 — 묶인 계정의 그룹, 묶임이 없으면 cc 행의 그룹, 풀을 읽지
    /// 못했으면 레인 그룹이 없다.
    @Test func laneGroupFollowsThePoolReading() {
        func ready(_ occupant: LaneOccupant, donorOrg: String) -> Bool {
            let snapshot = F.snapshot(writtenAt: F.now, [
                F.row("cc", org: "o-cc", five: Self.observed(0.2), seven: Self.observed(0.2)),
                F.row("r1", org: "o-r1", five: Self.observed(0.2), seven: Self.observed(0.2)),
                F.row("u1", org: donorOrg, five: Self.observed(0.1), seven: Self.observed(0.1)),
            ])
            return LendingPolicy.donorReady(inventory: [F.ccAccount, F.account("u1")], snapshot: snapshot,
                                            loggedIn: ["u1"], laneConfigDir: "/acct/cc", occupant: occupant,
                                            homeOrg: nil, now: F.now, homeTriggerSeenEpoch: nil,
                                            publishIntervalSeconds: 60)
        }
        #expect(!ready(.bound("r1"), donorOrg: "o-r1"))
        #expect(ready(.bound("r1"), donorOrg: "o-cc"))
        #expect(!ready(.unbound, donorOrg: "o-cc"))
        #expect(ready(.unbound, donorOrg: "o-r1"))
        #expect(ready(.unreadable, donorOrg: "o-cc"))
    }

    @Test func donorFloorsAreExclusive() {
        #expect(Self.donorReady(five: 0.6999))
        #expect(!Self.donorReady(five: 0.7))
        #expect(Self.donorReady(seven: 0.9499))
        #expect(!Self.donorReady(seven: 0.95))
    }

    @Test func donorMustBeLoggedInAndOutsideHomeGroups() {
        #expect(Self.donorReady())
        #expect(!Self.donorReady(loggedIn: []))
        #expect(!Self.donorReady(donorOrg: "o-cc"))
    }

    /// cc 창이 홈 트리거 확인 문턱(0.9) 이상으로 발행되면 그 시각을 남기고, 체류 근사 `1800 + 3 × I` 동안
    /// 기증 후보가 없다고 본다.
    @Test func dwellFollowsTheLastHomeTriggerPublish() {
        func seen(five: Double, seven: Double) -> Int64? {
            LendingState.empty.advanced(LendingObservation(
                now: Self.now, publishIntervalSeconds: 60, fiveHour: Self.window(five, resetsIn: 3600),
                sevenDay: Self.window(seven, resetsIn: 86_400), lentLive: 0)).homeTriggerSeenEpoch
        }
        #expect(seen(five: 0.8999, seven: 0.8999) == nil)
        #expect(seen(five: 0.9, seven: 0.1) == Self.now)
        #expect(seen(five: 0.1, seven: 0.9) == Self.now)

        #expect(LendingPolicy.dwellWindowSeconds(publishIntervalSeconds: 60) == 1980)
        #expect(!Self.donorReady(seen: F.now - 1979))
        #expect(Self.donorReady(seen: F.now - 1980))
    }

    @Test func noDonorAndDisarmedNetClose() {
        var input = Self.v35()
        input = Self.input(sevenDay: input.sevenDay, state: input.state, donorReady: false)
        #expect(LendingPolicy.decide(input).reason == .noDonor)
        input = Self.input(sevenDay: input.sevenDay, state: input.state, netArmed: false, donorReady: false)
        let decision = LendingPolicy.decide(input)
        #expect(decision.reason == .netDisarmed)
        #expect(decision.netArmed == false)
    }

    // MARK: 트립와이어

    @Test func exhaustionWhileLentTripsUntilTheFiveHourReset() {
        let observation = LendingObservation(now: Self.now, publishIntervalSeconds: 60,
                                             fiveHour: Self.window(1.0, resetsIn: 3600.4),
                                             sevenDay: Self.window(0.48, resetsIn: 66_600), lentLive: 1)
        let tripped = LendingState.empty.advanced(observation)
        #expect(tripped.trip == LendingTrip(eventEpoch: Self.now, untilEpoch: Self.now + 3601))

        let base = Self.v35()
        var state = base.state
        state.trip = tripped.trip
        let decision = LendingPolicy.decide(Self.input(sevenDay: base.sevenDay, state: state))
        #expect(decision.reason == .tripWire)
        #expect(decision.tripUntilEpoch == Self.now + 3601)

        state.trip = LendingTrip(eventEpoch: Self.now - 3600, untilEpoch: Self.now)
        #expect(LendingPolicy.decide(Self.input(sevenDay: base.sevenDay, state: state)).reason == nil)
    }

    @Test func tripWireNeedsALiveLoanAndFallsBackToFiveHours() {
        let notLent = LendingState.empty.advanced(LendingObservation(
            now: Self.now, publishIntervalSeconds: 60, fiveHour: Self.window(1.0, resetsIn: 3600),
            sevenDay: nil, lentLive: 0))
        #expect(notLent.trip == nil)
        let noReset = LendingState.empty.advanced(LendingObservation(
            now: Self.now, publishIntervalSeconds: 60, fiveHour: Self.window(1.0, resetsIn: nil),
            sevenDay: nil, lentLive: 1))
        #expect(noReset.trip?.untilEpoch == Self.now + 18_000)
    }

    @Test func liveLoansExtendOneIntervalWithinTheHorizon() {
        func observe(_ state: LendingState, at now: Int64, lent: Int64) -> LendingState {
            state.advanced(LendingObservation(now: now, publishIntervalSeconds: 60, fiveHour: nil, sevenDay: nil,
                                              lentLive: lent))
        }
        var state = observe(.empty, at: Self.now, lent: 1)
        state = observe(state, at: Self.now + 180, lent: 1)
        #expect(state.lentIntervals == [LendingInterval(from: Self.now, to: Self.now + 180)])
        state = observe(state, at: Self.now + 361, lent: 1)
        #expect(state.lentIntervals.count == 2)
    }

    // MARK: 덮어쓰기

    @Test func forcedOpenWithinFifteenHoursWaivesP() {
        let until = Self.now + 3600
        let forced = Self.input(sevenDay: Self.window(Self.bp(4000), resetsIn: 15 * 3600),
                                override: .open(untilEpoch: until, setAtEpoch: Self.now), state: Self.state(),
                                unattendedHeadroomBp: 9000)
        let decision = LendingPolicy.decide(forced)
        #expect(decision.state == .open)
        #expect(decision.pWaived)
        #expect(decision.pBp == 0)
        #expect(decision.keepBp == 1500)
        #expect(decision.ceilingBp == 8500)
        #expect(decision.mode == "open")
        #expect(decision.untilEpoch == until)

        let later = Self.input(sevenDay: Self.window(Self.bp(4000), resetsIn: 15 * 3600 + 1),
                               override: .open(untilEpoch: until, setAtEpoch: Self.now), state: Self.state(),
                               unattendedHeadroomBp: 9000)
        let notWaived = LendingPolicy.decide(later)
        #expect(!notWaived.pWaived)
        #expect(notWaived.reason == .historyShort)
    }

    /// 강제 열기 시험의 cc 7일 창: u7 4000, 리셋 10시간 뒤라 P 가 면제된다.
    private static let forcedSeven = window(bp(4000), resetsIn: 10 * 3600)

    @Test func forcedOpenStillHonoursTheSafetyConditions() {
        let open = LendingOverride.open(untilEpoch: Self.now + 3600, setAtEpoch: Self.now)
        func reason(fiveHour: LendingWindow? = Self.fiveHour, sevenDay: LendingWindow? = Self.forcedSeven,
                    ccHoldsOwn: Bool = true, state: LendingState = .empty, netArmed: Bool = true,
                    donorReady: Bool = true) -> LendingReason? {
            LendingPolicy.decide(Self.input(fiveHour: fiveHour, sevenDay: sevenDay, ccHoldsOwn: ccHoldsOwn,
                                            override: open, state: state, netArmed: netArmed,
                                            donorReady: donorReady)).reason
        }
        #expect(reason() == nil)
        #expect(reason(fiveHour: Self.window(0.5, resetsIn: 3600)) == .fiveHourCap)
        #expect(reason(fiveHour: Self.window(0.4999, resetsIn: 3600)) == nil)
        #expect(reason(donorReady: false) == .noDonor)
        #expect(reason(netArmed: false) == .netDisarmed)
        var tripped = Self.state()
        tripped.trip = LendingTrip(eventEpoch: Self.now, untilEpoch: Self.now + 60)
        #expect(reason(state: tripped) == .tripWire)
        #expect(reason(sevenDay: nil) == .windowUnknown)
        #expect(reason(fiveHour: nil) == .windowUnknown)
        #expect(reason(sevenDay: Self.window(Self.bp(4000), resetsIn: nil)) == .windowUnknown)
        #expect(reason(fiveHour: Self.window(0.1, resetsIn: 3600, observedAgo: 1801)) == .windowStale)
        #expect(reason(fiveHour: Self.window(0.1, resetsIn: 3600, observedAgo: 1800)) == nil)
        #expect(reason(ccHoldsOwn: false) == .orgMismatch)
    }

    @Test func closeAndUnreadableOverridesClose() {
        let base = Self.v35()
        let closed = LendingPolicy.decide(Self.input(sevenDay: base.sevenDay, override: .close(setAtEpoch: Self.now),
                                                     state: base.state))
        #expect(closed.reason == .overrideClose)
        #expect(closed.mode == "close")
        let unreadable = LendingPolicy.decide(Self.input(sevenDay: base.sevenDay,
                                                         override: .unreadable(reason: "모르는 스키마"),
                                                         state: base.state))
        #expect(unreadable.reason == .overrideUnreadable)
        #expect(unreadable.mode == "close")
    }

    @Test func expiredForcedOpenIsAuto() {
        let open = LendingOverride.open(untilEpoch: Self.now, setAtEpoch: Self.now - 60)
        #expect(open.effective(now: Self.now) == .auto)
        #expect(open.effective(now: Self.now - 1) == open)
    }

    // MARK: 자동 대여 효력

    /// 기준 입력(열리는 v35)에 덮어쓰기와 자동 대여 효력만 바꾼 입력.
    private static func v35(override: LendingOverride, autoLendingEffective: Bool) -> LendingInput {
        let base = Self.v35()
        return Self.input(sevenDay: base.sevenDay, override: override, autoLendingEffective: autoLendingEffective,
                          state: base.state)
    }

    @Test func autoWithoutEffectiveAutoLendingCloses() {
        let decision = LendingPolicy.decide(Self.v35(override: .auto, autoLendingEffective: false))
        #expect(decision.state == .closed)
        #expect(decision.reason == .autoLendingOff)
        #expect(decision.mode == "auto")
        guard case .object(let object) = decision.value,
              case .present(.string(let reason)) = object.get("reason") else {
            Issue.record("결정의 사유가 문자열이 아니다"); return
        }
        #expect(reason.value == "auto-lending-off")
    }

    @Test func autoWithEffectiveAutoLendingKeepsTheExistingDecision() {
        let decision = LendingPolicy.decide(Self.v35(override: .auto, autoLendingEffective: true))
        #expect(decision == LendingPolicy.decide(Self.v35()))
        #expect(decision.state == .open)
        #expect(decision.reason == nil)
    }

    /// 기한 안의 강제 열기는 사람이 명령으로 연 것이라 효력이 없어도 새 사유로 닫지 않고 다음 판정을 탄다.
    @Test func forcedOpenWithinItsDeadlineIgnoresAutoLendingEffect() {
        let open = LendingOverride.open(untilEpoch: Self.now + 3600, setAtEpoch: Self.now)
        let without = LendingPolicy.decide(Self.input(sevenDay: Self.forcedSeven, override: open,
                                                      autoLendingEffective: false, state: .empty))
        let with = LendingPolicy.decide(Self.input(sevenDay: Self.forcedSeven, override: open,
                                                   autoLendingEffective: true, state: .empty))
        #expect(without.reason == nil)
        #expect(without.state == .open)
        #expect(without == with)
        let downstream = LendingPolicy.decide(Self.input(sevenDay: Self.forcedSeven, override: open,
                                                         autoLendingEffective: false, state: .empty,
                                                         donorReady: false))
        #expect(downstream.reason == .noDonor)
    }

    @Test func closeAndUnreadableOverridesPrecedeAutoLendingOff() {
        let closed = LendingPolicy.decide(Self.v35(override: .close(setAtEpoch: Self.now),
                                                   autoLendingEffective: false))
        #expect(closed.reason == .overrideClose)
        let unreadable = LendingPolicy.decide(Self.v35(override: .unreadable(reason: "모르는 스키마"),
                                                       autoLendingEffective: false))
        #expect(unreadable.reason == .overrideUnreadable)
    }

    /// 기한이 지난 강제 열기는 효력 있는 덮어쓰기로 `auto` 가 되어 같은 규칙을 탄다.
    @Test func expiredForcedOpenWithoutEffectiveAutoLendingCloses() {
        let expired = LendingOverride.open(untilEpoch: Self.now, setAtEpoch: Self.now - 3600).effective(now: Self.now)
        #expect(LendingPolicy.decide(Self.v35(override: expired, autoLendingEffective: false)).reason
                    == .autoLendingOff)
        #expect(LendingPolicy.decide(Self.v35(override: expired, autoLendingEffective: true)).reason == nil)
    }

    // MARK: 몰아 쓰기 재생

    /// 평가 시각마다 리셋까지 남은 초와 기대값. 시간은 7.3·18.5·30·36 이다.
    private struct ReplayCase {
        let seconds: Int64
        let keep: Int64
        let ceiling: Int64
        let end: Int64
        var hours: Double { Double(seconds) / 3600 }
    }

    private static let replayReset = now + 200_000
    private static let replaySeconds: [Int64] = [129_600, 108_000, 66_600, 26_280]

    /// 360초 간격 표본 열. 평가 시각 T=36 에서 u7 이 3000 이고 `rate` bp/h 로 오른다(한 칸 `rate / 10`). 열은
    /// 그보다 24시간 앞에서 시작한다.
    private static func replay(rate: Int64, fiveHour: LendingWindow? = Self.fiveHour,
                               fiveHourUnlimited: Bool = false, autoLendingEffective: Bool = true,
                               override: LendingOverride = .auto) -> [LendingReplayPoint] {
        let reset = replayReset
        let start = reset - 129_600 - 86_400
        let series = stride(from: start, through: reset - 3600, by: 360).map { at in
            LendingSample(at: at, u5: 1000, u7: 3000 + (at - (reset - 129_600)) / 360 * rate / 10,
                          resetsAt: reset, lent: false)
        }
        let template = LendingInput(now: now, fiveHour: fiveHour, sevenDay: nil, ccHoldsOwn: true,
                                    override: override, autoLendingEffective: autoLendingEffective,
                                    state: state(headroomOpen: true), lentLive: 0,
                                    netArmed: true, donorReady: true, unattendedHeadroomBp: 0,
                                    fiveHourUnlimited: fiveHourUnlimited)
        return LendingPolicy.replay(series: series, evaluateAt: replaySeconds.map { reset - $0 }, template: template,
                                    burstRateBpPerHour: 100)
    }

    private static func check(_ points: [LendingReplayPoint], _ cases: [ReplayCase]) {
        #expect(points.count == cases.count)
        for expected in cases {
            let at = replayReset - expected.seconds
            guard let point = points.first(where: { $0.at == at }) else {
                Issue.record("T=\(expected.hours) 에서 열리지 않았다"); continue
            }
            #expect(point.decision.keepBp == expected.keep, "T=\(expected.hours)")
            #expect(point.decision.ceilingBp == expected.ceiling, "T=\(expected.hours)")
            #expect(point.endLevelBp == expected.end, "T=\(expected.hours)")
            if point.endLevelBp > LendingPolicyConfig.fullBp {
                #expect(expected.hours > 30, "끝 수준이 10000 을 넘는 것은 꼬리(T > 30)뿐이다: T=\(expected.hours)")
            }
        }
    }

    @Test func burstReplayAtTheRateFloor() {
        let points = Self.replay(rate: 0)
        #expect(points.allSatisfy { $0.decision.rateSource == "floor" })
        Self.check(points, [
            ReplayCase(seconds: 26_280, keep: 1865, ceiling: 8135, end: 8865),
            ReplayCase(seconds: 66_600, keep: 2425, ceiling: 7575, end: 9425),
            ReplayCase(seconds: 108_000, keep: 3000, ceiling: 7000, end: 10_000),
            ReplayCase(seconds: 129_600, keep: 3300, ceiling: 6700, end: 10_300),
        ])
    }

    @Test func burstReplayAtTheObservedRate() {
        let points = Self.replay(rate: 100)
        #expect(points.allSatisfy { $0.decision.rateBpPerHour == 100 })
        Self.check(points, [
            ReplayCase(seconds: 26_280, keep: 2230, ceiling: 7770, end: 8500),
            ReplayCase(seconds: 66_600, keep: 3350, ceiling: 6650, end: 8500),
            ReplayCase(seconds: 108_000, keep: 4500, ceiling: 5500, end: 8500),
            ReplayCase(seconds: 129_600, keep: 5400, ceiling: 4600, end: 8200),
        ])
    }

    /// 재생은 템플릿의 한도 없음 표시를 평가 시각마다 옮긴다 — 5시간 0.6 으로도 한도 없는 cc 는 같은 시각에
    /// 열리고, 한도 있는 cc 는 모든 시각에서 5시간 상한으로 닫힌다.
    @Test func replayCarriesTheFiveHourUnlimitedMark() {
        let high = Self.window(0.6, resetsIn: 3600)
        let unlimited = Self.replay(rate: 100, fiveHour: high, fiveHourUnlimited: true)
        #expect(unlimited.map(\.at) == Self.replay(rate: 100).map(\.at))
        #expect(unlimited.count == 4)
        #expect(Self.replay(rate: 100, fiveHour: high).isEmpty)
        #expect(Self.replay(rate: 100, fiveHour: nil, fiveHourUnlimited: true).count == 4)
    }

    /// 재생은 템플릿의 자동 대여 효력을 평가 시각마다 옮긴다 — 효력이 없으면 재생 구간에 열림 점이 없다. 재생
    /// 구간이 끝나기 전에 기한이 지나는 강제 열기도 지난 시각부터는 `auto` 로 같은 규칙을 탄다.
    @Test func replayCarriesTheAutoLendingEffect() {
        #expect(Self.replay(rate: 100, autoLendingEffective: true).count == 4)
        #expect(Self.replay(rate: 100, autoLendingEffective: false).isEmpty)
        let expired = LendingOverride.open(untilEpoch: Self.replayReset - 129_600, setAtEpoch: Self.now)
        #expect(Self.replay(rate: 100, autoLendingEffective: false, override: expired).isEmpty)
        #expect(Self.replay(rate: 100, autoLendingEffective: true, override: expired).count == 4)
    }

    // MARK: 5시간 한도 없음

    private static func unlimited(_ input: LendingInput) -> LendingInput {
        var input = input
        input.fiveHourUnlimited = true
        return input
    }

    /// 한도 없는 cc 는 5시간 창이 없거나, u5 가 상한 이상이거나, 5시간 관측이 오래돼도 열린다. 7일 창의 요구와
    /// 신선도는 그대로다. 한도 있는 cc 는 같은 입력에서 지금처럼 닫힌다.
    @Test func unlimitedCcSkipsTheFiveHourConditions() {
        let base = Self.v35()
        func input(fiveHour: LendingWindow?, sevenDay: LendingWindow? = base.sevenDay) -> LendingInput {
            Self.input(fiveHour: fiveHour, sevenDay: sevenDay, state: base.state)
        }
        let high = Self.window(0.6, resetsIn: 3600)
        let stale = Self.window(0.1, resetsIn: 3600, observedAgo: 1801)
        #expect(LendingPolicy.decide(Self.unlimited(input(fiveHour: nil))).reason == nil)
        #expect(LendingPolicy.decide(Self.unlimited(input(fiveHour: high))).state == .open)
        #expect(LendingPolicy.decide(Self.unlimited(input(fiveHour: stale))).reason == nil)

        #expect(LendingPolicy.decide(input(fiveHour: nil)).reason == .windowUnknown)
        #expect(LendingPolicy.decide(input(fiveHour: high)).reason == .fiveHourCap)
        #expect(LendingPolicy.decide(input(fiveHour: stale)).reason == .windowStale)

        let staleSeven = Self.window(Self.bp(4800), resetsIn: 66_600, observedAgo: 1801)
        #expect(LendingPolicy.decide(Self.unlimited(input(fiveHour: nil, sevenDay: staleSeven))).reason == .windowStale)
        #expect(LendingPolicy.decide(Self.unlimited(input(fiveHour: nil, sevenDay: nil))).reason == .windowUnknown)
    }

    /// 대여 중 u5 가 포화 문턱을 넘어도 한도 없는 cc 는 트립와이어를 세우지 않는다. 표본의 u5 와 홈 트리거
    /// 확인은 그대로 남는다. 한도 있는 cc 는 같은 관측으로 지금처럼 선다.
    @Test func unlimitedCcDoesNotTripOnFiveHourExhaustion() {
        func observe(unlimited: Bool) -> LendingState {
            LendingState.empty.advanced(LendingObservation(
                now: Self.now, publishIntervalSeconds: 60, fiveHour: Self.window(1.0, resetsIn: 3600),
                sevenDay: Self.window(0.48, resetsIn: 66_600), lentLive: 1, fiveHourUnlimited: unlimited))
        }
        let unlimited = observe(unlimited: true)
        #expect(unlimited.trip == nil)
        #expect(unlimited.samples.last?.u5 == 10_000)
        #expect(unlimited.homeTriggerSeenEpoch == Self.now)
        #expect(observe(unlimited: false).trip == LendingTrip(eventEpoch: Self.now, untilEpoch: Self.now + 3600))
    }

    /// 한도 없는 기증자만 남아도 — 5시간 창이 없어도 — 차용의 후보 선별이 주간으로 세우므로 기증자가 있다.
    @Test func donorReadyStandsWithOnlyFiveHourUnlimitedDonors() {
        func ready(unlimited: Bool, five: BorrowUsageWindow?) -> Bool {
            let snapshot = F.snapshot(writtenAt: F.now, [
                F.row("cc", org: "o-cc", five: Self.observed(0.2), seven: Self.observed(0.2)),
                F.row("u1", org: "o-u1", five: five, seven: Self.observed(0.1), fiveHourUnlimited: unlimited),
            ])
            return LendingPolicy.donorReady(inventory: [F.ccAccount, F.account("u1")], snapshot: snapshot,
                                            loggedIn: ["u1"], laneConfigDir: "/acct/cc", occupant: .unbound,
                                            homeOrg: "o-cc", now: F.now, homeTriggerSeenEpoch: nil,
                                            publishIntervalSeconds: 60)
        }
        #expect(ready(unlimited: true, five: nil))
        #expect(ready(unlimited: true, five: Self.observed(0.95)))
        #expect(!ready(unlimited: false, five: nil))
        #expect(!ready(unlimited: false, five: Self.observed(0.95)))
    }
}
