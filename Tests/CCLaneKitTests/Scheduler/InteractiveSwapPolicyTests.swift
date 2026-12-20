import Testing
import Foundation
@testable import CCLaneKit

/// 스왑 정책. 순수 함수 둘이라 사실 묶음을 값으로 짜서 넣는다 — 디스크도 시계도 없다.
@Suite struct InteractiveSwapPolicyTests {
    private static let now: Double = 1_700_000_000
    private static let nowEpoch = Int64(now)
    private static let laneRoot = "/lanes/cc"

    /// 레인 `cc` 는 `a` 에 generation 3 으로 묶여 있고, 후보는 `b` 하나다.
    private struct Scenario {
        var wakeEpoch: Double = InteractiveSwapPolicyTests.now - 1000
        var inventory: [ReservedAccountFacts] = [
            ReservedAccountFacts(id: "a", configDir: "/acct/a", interactiveReserved: true, unattended: .disabled),
            ReservedAccountFacts(id: "b", configDir: "/acct/b", interactiveReserved: true, unattended: .disabled),
        ]
        var inventoryUsable = true
        var laneRow = Scenario.row(id: "a", configDir: InteractiveSwapPolicyTests.laneRoot, org: "g1", peak: 0.98)
        var rows: [String: AccountUsageFacts] = ["b": Scenario.row(id: "b", configDir: "/acct/b", org: "g2", peak: 0.3)]
        var writtenAt: Double = InteractiveSwapPolicyTests.now - 10
        var pool: PoolFacts = .present(slugs: ["a", "b"])
        var cc: LaneBindingFacts = .bound(LaneBound(slug: "a", laneGeneration: 3, documentAccountUuid: "u-a",
                                                    snapshotAccountUuid: "u-a"))
        var cci: LaneBindingFacts = .unbound
        var envelope = TimingEnvelope(bindingSeen: BindingSeen(slug: "a", generation: 3,
                                                               sinceEpoch: InteractiveSwapPolicyTests.nowEpoch - 4000))

        static func window(_ utilization: Double, resetsIn: Double = 3600, observedAgo: Double = 30,
                           source: String? = "oauth-usage") -> WindowFacts {
            .observed(WindowObservation(utilization: utilization, resetsAtEpoch: InteractiveSwapPolicyTests.now + resetsIn,
                                        observedAtEpoch: InteractiveSwapPolicyTests.now - observedAgo, source: source))
        }

        static func row(id: String, configDir: String?, org: String?, peak: Double, login: String = "ok",
                        exhaustedUntil: Double? = nil, fiveHour: WindowFacts? = nil) -> AccountUsageFacts {
            AccountUsageFacts(id: id, configDir: configDir, orgHash: org, login: login, status: nil,
                              exhaustedUntilEpoch: exhaustedUntil, fiveHour: fiveHour ?? window(peak),
                              sevenDay: window(peak / 2))
        }

        var facts: PolicyFacts {
            PolicyFacts(now: InteractiveSwapPolicyTests.now, wakeEpoch: wakeEpoch, laneRoot: InteractiveSwapPolicyTests.laneRoot,
                        inventory: inventoryUsable ? .valid(inventory) : .unusable("fixture"),
                        usage: .present(writtenAtEpoch: writtenAt, publishIntervalSeconds: 60,
                                        accounts: [laneRow] + rows.keys.sorted().map { rows[$0]! }),
                        pool: pool, cc: cc, cci: cci)
        }

        func evaluate(_ confirmation: inout TriggerConfirmation) -> PolicyDecision {
            InteractiveSwapPolicy.evaluate(facts, envelope: envelope, confirmation: &confirmation)
        }

        func evaluate() -> PolicyDecision {
            var confirmation = TriggerConfirmation()
            return evaluate(&confirmation)
        }
    }

    private func candidateIDs(_ decision: PolicyDecision) -> [String]? {
        guard case .proceed(let candidates, _, _, _) = decision else { return nil }
        return candidates.map(\.id)
    }

    private func holdReason(_ decision: PolicyDecision) -> HoldReason? {
        guard case .hold(let reason, _, _) = decision else { return nil }
        return reason
    }

    // MARK: - 트리거

    @Test func hardTriggerFiresOnFirstObservation() {
        let decision = Scenario().evaluate()
        guard case .proceed(let candidates, let from, .hard, let window) = decision else {
            Issue.record("하드 트리거는 한 번으로 서야 한다: \(decision)")
            return
        }
        #expect(candidates.map(\.id) == ["b"])
        #expect(from.slug == "a")
        #expect(window == TriggerWindow(account: "a", kind: .fiveHour, resetsAt: Self.now + 3600))
    }

    @Test func exhaustedLaneRowIsHardTrigger() {
        var scenario = Scenario()
        scenario.laneRow = Scenario.row(id: "a", configDir: Self.laneRoot, org: "g1", peak: 0.5,
                                        exhaustedUntil: Self.now + 600)
        guard case .proceed(_, _, .hard, _) = scenario.evaluate() else {
            Issue.record("소진 표시는 하드 트리거다")
            return
        }
    }

    @Test func softTriggerNeedsTwoDistinctObservations() {
        var scenario = Scenario()
        scenario.laneRow = Scenario.row(id: "a", configDir: Self.laneRoot, org: "g1", peak: 0.92)
        var confirmation = TriggerConfirmation()

        #expect(holdReason(scenario.evaluate(&confirmation)) == .awaitingConfirmation)
        // 발행자가 같은 관측을 다시 발행했다 — 확인이 아니다.
        #expect(holdReason(scenario.evaluate(&confirmation)) == .awaitingConfirmation)

        scenario.laneRow = Scenario.row(id: "a", configDir: Self.laneRoot, org: "g1", peak: 0.92,
                                        fiveHour: Scenario.window(0.92, observedAgo: 20))
        guard case .proceed(_, _, .soft, _) = scenario.evaluate(&confirmation) else {
            Issue.record("서로 다른 관측 두 번이면 소프트 트리거가 선다")
            return
        }
    }

    @Test func observationBeforeWakeDoesNotConfirm() {
        var scenario = Scenario()
        scenario.laneRow = Scenario.row(id: "a", configDir: Self.laneRoot, org: "g1", peak: 0.92,
                                        fiveHour: Scenario.window(0.92, observedAgo: 30))
        var confirmation = TriggerConfirmation()
        #expect(holdReason(scenario.evaluate(&confirmation)) == .awaitingConfirmation)

        // 깨어남이 첫 관측 뒤에 있었다. 파일은 그 뒤에 쓰였지만 깨어남 전 관측은 세지 않는다.
        scenario.wakeEpoch = Self.now - 25
        scenario.laneRow = Scenario.row(id: "a", configDir: Self.laneRoot, org: "g1", peak: 0.92,
                                        fiveHour: Scenario.window(0.92, observedAgo: 28))
        #expect(holdReason(scenario.evaluate(&confirmation)) == .awaitingConfirmation)
        #expect(confirmation.count == 1)
    }

    @Test func belowSoftTriggerHolds() {
        var scenario = Scenario()
        scenario.laneRow = Scenario.row(id: "a", configDir: Self.laneRoot, org: "g1", peak: 0.5)
        var confirmation = TriggerConfirmation()
        confirmation.record(observedAt: Self.now - 100, wakeEpoch: 0)
        #expect(holdReason(scenario.evaluate(&confirmation)) == .belowTrigger)
        #expect(confirmation.count == 0)
    }

    @Test func fileWrittenBeforeWakeIsUnknown() {
        var scenario = Scenario()
        scenario.wakeEpoch = scenario.writtenAt
        #expect(holdReason(scenario.evaluate()) == .usageUnknown)
    }

    @Test func missingLaneRowIsUnknown() {
        var scenario = Scenario()
        scenario.laneRow = Scenario.row(id: "cc", configDir: "/elsewhere", org: "g1", peak: 0.98)
        #expect(holdReason(scenario.evaluate()) == .usageUnknown)
    }

    /// 트리거는 레인 루트 행이 아니라 레인에 묶인 계정의 행을 본다. 레인 루트 계정이 파킹되면 그 행은 자기
    /// 사용률을 싣는다.
    @Test func triggerReadsTheBoundAccountRow() {
        var scenario = Scenario()
        scenario.laneRow = Scenario.row(id: "cc", configDir: Self.laneRoot, org: "g0", peak: 0.98)
        scenario.rows["a"] = Scenario.row(id: "a", configDir: "/acct/a", org: "g1", peak: 0.3)
        #expect(holdReason(scenario.evaluate()) == .belowTrigger)

        // 묶인 계정의 행이 없으면 레인 루트 행으로 대신하지 않는다.
        scenario.rows["a"] = nil
        #expect(holdReason(scenario.evaluate()) == .usageUnknown)

        scenario.laneRow = Scenario.row(id: "cc", configDir: Self.laneRoot, org: "g0", peak: 0.3)
        scenario.rows["a"] = Scenario.row(id: "a", configDir: "/acct/a", org: "g1", peak: 0.98)
        #expect(candidateIDs(scenario.evaluate()) == ["b"])
    }

    /// 묶임이 없으면 레인 루트 행이 트리거를 정하고, 풀을 읽지 못하면 그 행으로도 발동하지 않는다.
    @Test func unboundLaneTriggersOnTheLaneRootRow() {
        var scenario = Scenario()
        scenario.cc = .unbound
        #expect(holdReason(scenario.evaluate()) == .laneUnbound)
        scenario.laneRow = Scenario.row(id: "cc", configDir: Self.laneRoot, org: "g0", peak: 0.3)
        #expect(holdReason(scenario.evaluate()) == .belowTrigger)
        scenario.laneRow = Scenario.row(id: "cc", configDir: Self.laneRoot, org: "g0", peak: 0.98)
        scenario.pool = .unreadable
        #expect(holdReason(scenario.evaluate()) == .usageUnknown)
    }

    // MARK: - 출발 쪽과 봉투

    @Test func laneSideRowsHold() {
        let cases: [(String, HoldReason, PolicyNotice?, (inout Scenario) -> Void)] = [
            ("인벤토리 무효", .inventoryUnusable, nil, { $0.inventoryUsable = false }),
            ("제출 백오프", .submitBackoff, nil, { $0.envelope.bumpSubmitBackoff(now: InteractiveSwapPolicyTests.nowEpoch) }),
            ("하드 쿨다운", .cooldown, nil, { $0.envelope.startCooldown(at: InteractiveSwapPolicyTests.nowEpoch - 60) }),
            ("풀 읽기 불가", .usageUnknown, nil, { $0.pool = .unreadable }),
            ("레인 읽기 불가", .usageUnknown, nil,{ $0.cc = .unreadable("fixture") }),
            ("레인 바인딩 없음", .laneUnbound, nil, { $0.cc = .unbound }),
            ("예약 아닌 계정에 묶임", .laneBoundToUnreserved, .laneBoundToUnreserved(slug: "a"), {
                $0.inventory[0] = ReservedAccountFacts(id: "a", configDir: "/acct/a", interactiveReserved: true,
                                                       unattended: .enabled)
            }),
            ("신원 불일치", .identityMismatch, .identityMismatch(slug: "a"), {
                $0.cc = .bound(LaneBound(slug: "a", laneGeneration: 3, documentAccountUuid: "u-a",
                                         snapshotAccountUuid: "u-z"))
            }),
            ("스냅숏 신원 모름", .identityMismatch, .identityMismatch(slug: "a"), {
                $0.cc = .bound(LaneBound(slug: "a", laneGeneration: 3, documentAccountUuid: "u-a",
                                         snapshotAccountUuid: nil))
            }),
        ]
        for (name, reason, notice, mutate) in cases {
            var scenario = Scenario()
            mutate(&scenario)
            let decision = scenario.evaluate()
            guard case .hold(let got, let gotNotice, _) = decision else {
                Issue.record("\(name): 보류여야 한다: \(decision)")
                continue
            }
            #expect(got == reason, "\(name)")
            #expect(gotNotice == notice, "\(name)")
        }
    }

    @Test func softTriggerWaitsForCooldownAndDwellButHardDoesNot() {
        var soft = TriggerConfirmation()
        soft.record(observedAt: Self.now - 500, wakeEpoch: 0)

        var cooled = Scenario()
        cooled.laneRow = Scenario.row(id: "a", configDir: Self.laneRoot, org: "g1", peak: 0.92)
        cooled.envelope.startCooldown(at: Self.nowEpoch - 300)
        var confirmation = soft
        #expect(holdReason(cooled.evaluate(&confirmation)) == .cooldown)
        cooled.laneRow = Scenario.row(id: "a", configDir: Self.laneRoot, org: "g1", peak: 0.98)
        #expect(candidateIDs(cooled.evaluate()) == ["b"])

        var dwelling = Scenario()
        dwelling.laneRow = Scenario.row(id: "a", configDir: Self.laneRoot, org: "g1", peak: 0.92)
        dwelling.envelope.bindingSeen = BindingSeen(slug: "a", generation: 3, sinceEpoch: Self.nowEpoch - 60)
        confirmation = soft
        #expect(holdReason(dwelling.evaluate(&confirmation)) == .dwell)
        dwelling.laneRow = Scenario.row(id: "a", configDir: Self.laneRoot, org: "g1", peak: 0.98)
        #expect(candidateIDs(dwelling.evaluate()) == ["b"])
    }

    // MARK: - 도착 쪽 승인표

    /// 행마다 후보 `b` 하나를 거부하는 사례 하나. 남는 후보가 없으므로 「후보 없음」 알림이다.
    @Test func eachAdmissionRowRejectsTheCandidate() {
        let b = "b"
        let cases: [(String, (inout Scenario) -> Void)] = [
            ("무인 사용 켜짐", {
                $0.inventory[1] = ReservedAccountFacts(id: b, configDir: "/acct/b", interactiveReserved: true,
                                                       unattended: .draining)
            }),
            ("예약 아님", {
                $0.inventory[1] = ReservedAccountFacts(id: b, configDir: "/acct/b", interactiveReserved: false,
                                                       unattended: .disabled)
            }),
            ("레인 루트 계정", {
                $0.inventory[1] = ReservedAccountFacts(id: b, configDir: InteractiveSwapPolicyTests.laneRoot,
                                                       interactiveReserved: true, unattended: .disabled)
            }),
            ("검증되지 않는 id", {
                $0.inventory[1] = ReservedAccountFacts(id: "../b", configDir: "/acct/b", interactiveReserved: true,
                                                       unattended: .disabled)
                $0.rows = ["../b": Scenario.row(id: "../b", configDir: "/acct/b", org: "g2", peak: 0.3)]
                $0.pool = .present(slugs: ["a", "../b"])
            }),
            ("대상 백오프", { $0.envelope.bumpTargetBackoff(b, now: InteractiveSwapPolicyTests.nowEpoch) }),
            ("사용량 행 없음", { $0.rows = [:] }),
            ("로그인 아님", { $0.rows[b] = Scenario.row(id: b, configDir: "/acct/b", org: "g2", peak: 0.3, login: "logged_out") }),
            ("같은 조직", { $0.rows[b] = Scenario.row(id: b, configDir: "/acct/b", org: "g1", peak: 0.3) }),
            ("조직 모름", { $0.rows[b] = Scenario.row(id: b, configDir: "/acct/b", org: nil, peak: 0.3) }),
            ("소진 중", {
                $0.rows[b] = Scenario.row(id: b, configDir: "/acct/b", org: "g2", peak: 0.3,
                                          exhaustedUntil: InteractiveSwapPolicyTests.now + 60)
            }),
            ("히스테리시스 이상", { $0.rows[b] = Scenario.row(id: b, configDir: "/acct/b", org: "g2", peak: 0.7) }),
            ("TTL 없는 출처", {
                $0.rows[b] = Scenario.row(id: b, configDir: "/acct/b", org: "g2", peak: 0.3,
                                          fiveHour: Scenario.window(0.3, source: nil))
            }),
            ("낡은 창", {
                $0.rows[b] = Scenario.row(id: b, configDir: "/acct/b", org: "g2", peak: 0.3,
                                          fiveHour: Scenario.window(0.3, observedAgo: 4000))
            }),
            ("미래 관측", {
                $0.rows[b] = Scenario.row(id: b, configDir: "/acct/b", org: "g2", peak: 0.3,
                                          fiveHour: Scenario.window(0.3, observedAgo: -120))
            }),
            ("창 없음", {
                $0.rows[b] = Scenario.row(id: b, configDir: "/acct/b", org: "g2", peak: 0.3, fiveHour: .absent)
            }),
            ("풀에 없음", { $0.pool = .present(slugs: ["a"]) }),
            ("다른 레인에 묶임", {
                $0.cci = .bound(LaneBound(slug: b, laneGeneration: 1, documentAccountUuid: "u-b", snapshotAccountUuid: "u-b"))
            }),
            ("풀이 다른 레인에 묶었고 그 문서는 읽지 못함", {
                $0.cci = .unreadable("document_unreadable: fixture")
                $0.pool = .present(slugs: ["a", b], laneBindings: ["a", b])
            }),
        ]
        for (name, mutate) in cases {
            var scenario = Scenario()
            #expect(candidateIDs(scenario.evaluate()) == ["b"], "\(name): 기준 사례")
            mutate(&scenario)
            let decision = scenario.evaluate()
            guard case .hold(let reason, let notice, _) = decision else {
                Issue.record("\(name): 거부되어야 한다: \(decision)")
                continue
            }
            #expect(reason == .noCandidate, "\(name)")
            #expect(notice == .noCandidate, "\(name)")
        }
    }

    /// `cci` 문서를 읽지 못해도 풀의 바인딩 행이 배제를 만든다. 다른 후보가 있으면 그 후보로 간다.
    @Test func poolBindingExcludesTheOtherLaneWhenItsDocumentIsUnreadable() {
        var scenario = Scenario()
        scenario.inventory.append(ReservedAccountFacts(id: "c", configDir: "/acct/c", interactiveReserved: true,
                                                       unattended: .disabled))
        scenario.rows["c"] = Scenario.row(id: "c", configDir: "/acct/c", org: "g3", peak: 0.4)
        scenario.cci = .unreadable("document_unreadable: fixture")

        // 풀의 바인딩 행을 모르면 배제가 비어 `b` 가 후보에 남는다 — 바인딩 행이 막는 바로 그 구성이다.
        scenario.pool = .present(slugs: ["a", "b", "c"])
        #expect(candidateIDs(scenario.evaluate())?.contains("b") == true)

        scenario.pool = .present(slugs: ["a", "b", "c"], laneBindings: ["a", "b"])
        #expect(candidateIDs(scenario.evaluate()) == ["c"])
    }

    /// 리셋이 지난 창은 모름이 아니라 0 으로 센다.
    @Test func elapsedResetIsKnownNotUnknown() {
        var scenario = Scenario()
        scenario.rows["b"] = Scenario.row(id: "b", configDir: "/acct/b", org: "g2", peak: 0.95,
                                          fiveHour: Scenario.window(0.95, resetsIn: -10))
        scenario.rows["b"] = AccountUsageFacts(id: "b", configDir: "/acct/b", orgHash: "g2", login: "ok", status: nil,
                                               exhaustedUntilEpoch: nil,
                                               fiveHour: Scenario.window(0.95, resetsIn: -10),
                                               sevenDay: Scenario.window(0.2))
        guard case .proceed(let candidates, _, _, _) = scenario.evaluate() else {
            Issue.record("리셋이 지난 창은 후보를 막지 않는다")
            return
        }
        #expect(candidates.first?.peak == 0.2)
        #expect(candidates.first?.fiveHourResetsAt == nil)
    }

    // MARK: - 순위

    @Test func rankingOrdersByPeakThenResetThenID() {
        var scenario = Scenario()
        for id in ["c", "d", "e"] {
            scenario.inventory.append(ReservedAccountFacts(id: id, configDir: "/acct/\(id)", interactiveReserved: true,
                                                           unattended: .disabled))
        }
        scenario.pool = .present(slugs: ["a", "b", "c", "d", "e"])
        // b: 가장 높은 사용률. c·d·e: 같은 사용률. c 는 리셋이 늦고, d·e 는 리셋이 같아 id 로 갈린다.
        scenario.rows["b"] = Scenario.row(id: "b", configDir: "/acct/b", org: "g2", peak: 0.5)
        scenario.rows["c"] = Scenario.row(id: "c", configDir: "/acct/c", org: "g2", peak: 0.3,
                                          fiveHour: Scenario.window(0.3, resetsIn: 7200))
        scenario.rows["e"] = Scenario.row(id: "e", configDir: "/acct/e", org: "g3", peak: 0.3,
                                          fiveHour: Scenario.window(0.3, resetsIn: 1800))
        scenario.rows["d"] = Scenario.row(id: "d", configDir: "/acct/d", org: "g3", peak: 0.3,
                                          fiveHour: Scenario.window(0.3, resetsIn: 1800))
        #expect(candidateIDs(scenario.evaluate()) == ["d", "e", "c", "b"])
    }

    @Test func unknownResetSortsAfterKnownReset() {
        let known = RankedCandidate(id: "z", configDir: "/z", peak: 0.3, fiveHourResetsAt: Self.now)
        let unknown = RankedCandidate(id: "a", configDir: "/a", peak: 0.3, fiveHourResetsAt: nil)
        #expect(InteractiveSwapPolicy.precedes(known, unknown))
        #expect(!InteractiveSwapPolicy.precedes(unknown, known))
    }

    // MARK: - 5시간 한도 없음

    private static func row(_ id: String, configDir: String, org: String, five: WindowFacts, seven: Double,
                            unlimited: Bool) -> AccountUsageFacts {
        AccountUsageFacts(id: id, configDir: configDir, orgHash: org, login: "ok", status: nil, exhaustedUntilEpoch: nil,
                          fiveHour: five, sevenDay: Scenario.window(seven), fiveHourUnlimited: unlimited)
    }

    /// 한도 없는 레인 행의 5시간 0.98 은 발동시키지 않는다. 주간이 문턱을 넘으면 주간 창으로 선다. 한도 있는
    /// 행은 같은 5시간으로 지금처럼 선다.
    @Test func unlimitedLaneRowTriggersOnTheWeeklyWindowOnly() {
        var scenario = Scenario()
        scenario.laneRow = Self.row("a", configDir: Self.laneRoot, org: "g1", five: Scenario.window(0.98), seven: 0.4,
                                    unlimited: true)
        #expect(holdReason(scenario.evaluate()) == .belowTrigger)

        scenario.laneRow = Self.row("a", configDir: Self.laneRoot, org: "g1", five: .malformed, seven: 0.4,
                                    unlimited: true)
        #expect(holdReason(scenario.evaluate()) == .belowTrigger)

        scenario.laneRow = Self.row("a", configDir: Self.laneRoot, org: "g1", five: Scenario.window(0.98), seven: 0.98,
                                    unlimited: true)
        guard case .proceed(_, _, .hard, let window) = scenario.evaluate() else {
            Issue.record("주간 0.98 이면 한도 없는 행도 하드 트리거다")
            return
        }
        #expect(window.kind == .sevenDay)

        scenario.laneRow = Self.row("a", configDir: Self.laneRoot, org: "g1", five: Scenario.window(0.98), seven: 0.4,
                                    unlimited: false)
        guard case .proceed(_, _, .hard, let limited) = scenario.evaluate() else {
            Issue.record("한도 있는 행은 5시간 0.98 로 하드 트리거다")
            return
        }
        #expect(limited.kind == .fiveHour)
    }

    /// 한도 없는 후보는 5시간이 이력 문턱 이상이거나 모름이어도 승인되고, 한도 있는 후보는 지금처럼 빠진다.
    @Test func unlimitedCandidateIsAdmittedOnTheWeeklyWindow() {
        var scenario = Scenario()
        scenario.rows["b"] = Self.row("b", configDir: "/acct/b", org: "g2", five: Scenario.window(0.99), seven: 0.2,
                                      unlimited: true)
        #expect(candidateIDs(scenario.evaluate()) == ["b"])

        scenario.rows["b"] = Self.row("b", configDir: "/acct/b", org: "g2", five: .malformed, seven: 0.2,
                                      unlimited: true)
        #expect(candidateIDs(scenario.evaluate()) == ["b"])

        scenario.rows["b"] = Self.row("b", configDir: "/acct/b", org: "g2", five: Scenario.window(0.2), seven: 0.75,
                                      unlimited: true)
        #expect(holdReason(scenario.evaluate()) == .noCandidate)

        scenario.rows["b"] = Self.row("b", configDir: "/acct/b", org: "g2", five: Scenario.window(0.99), seven: 0.2,
                                      unlimited: false)
        #expect(holdReason(scenario.evaluate()) == .noCandidate)
    }

    /// 한도 없는 후보의 피크는 주간이고 5시간 리셋은 없음이라, 같은 피크면 리셋을 아는 한도 있는 후보 뒤에 선다.
    @Test func unlimitedCandidateRanksByWeeklyPeakWithNoFiveHourReset() {
        var scenario = Scenario()
        for id in ["c", "d"] {
            scenario.inventory.append(ReservedAccountFacts(id: id, configDir: "/acct/\(id)", interactiveReserved: true,
                                                           unattended: .disabled))
        }
        scenario.pool = .present(slugs: ["a", "b", "c", "d"])
        // b: 한도 없음, 5시간 0.6 은 피크에 들지 않아 피크 0.2. c: 한도 있음, 피크 0.3, 리셋 1800초 뒤.
        // d: 한도 없음, 피크 0.3, 5시간 리셋 600초 뒤지만 없음으로 정렬된다.
        scenario.rows["b"] = Self.row("b", configDir: "/acct/b", org: "g2", five: Scenario.window(0.6), seven: 0.2,
                                      unlimited: true)
        scenario.rows["c"] = Self.row("c", configDir: "/acct/c", org: "g3", five: Scenario.window(0.3, resetsIn: 1800),
                                      seven: 0.1, unlimited: false)
        scenario.rows["d"] = Self.row("d", configDir: "/acct/d", org: "g3", five: Scenario.window(0.1, resetsIn: 600),
                                      seven: 0.3, unlimited: true)
        guard case .proceed(let candidates, _, _, _) = scenario.evaluate() else {
            Issue.record("세 후보가 모두 승인된다")
            return
        }
        #expect(candidates.map(\.id) == ["b", "c", "d"])
        #expect(candidates.map(\.peak) == [0.2, 0.3, 0.3])
        #expect(candidates.map(\.fiveHourResetsAt) == [nil, Self.now + 1800, nil])
    }

    // MARK: - B단계

    private func proceeding(_ ids: [String]) -> PolicyDecision {
        .proceed(candidates: ids.map { RankedCandidate(id: $0, configDir: "/acct/\($0)", peak: 0.1, fiveHourResetsAt: nil) },
                 from: LaneBound(slug: "a", laneGeneration: 3, documentAccountUuid: "u-a", snapshotAccountUuid: "u-a"),
                 trigger: .hard, window: TriggerWindow(account: "a", kind: .fiveHour, resetsAt: nil))
    }

    @Test func busyLaneRootIsSessionOpen() {
        for safety in [DirSafety.live, .leased] {
            #expect(InteractiveSwapPolicy.choose(proceeding(["b"]), laneRoot: safety, candidates: ["b": .idle])
                == .hold(.sessionOpen, notice: .sessionOpen))
        }
        #expect(InteractiveSwapPolicy.choose(proceeding(["b"]), laneRoot: .undecidable, candidates: ["b": .idle])
            == .hold(.safetyUndecidable, notice: nil))
    }

    @Test func firstIdleCandidateInRankOrderWins() {
        let decision = InteractiveSwapPolicy.choose(proceeding(["b", "c", "d"]), laneRoot: .idle,
                                                    candidates: ["b": .live, "c": .idle, "d": .idle])
        #expect(decision == .swap(SwapPlan(target: "c", targetConfigDir: "/acct/c", fromSlug: "a", laneGeneration: 3,
                                           trigger: .hard)))
        #expect(InteractiveSwapPolicy.choose(proceeding(["b"]), laneRoot: .idle, candidates: ["b": .undecidable])
            == .hold(.noIdleCandidate, notice: nil))
        #expect(InteractiveSwapPolicy.choose(proceeding(["b"]), laneRoot: .idle, candidates: [:])
            == .hold(.noIdleCandidate, notice: nil))
    }

    @Test func holdPassesThroughWithItsNotice() {
        let hold = PolicyDecision.hold(.noCandidate, notice: .noCandidate, window: nil)
        #expect(InteractiveSwapPolicy.choose(hold, laneRoot: .live, candidates: [:]) == .hold(.noCandidate, notice: .noCandidate))
    }
}
