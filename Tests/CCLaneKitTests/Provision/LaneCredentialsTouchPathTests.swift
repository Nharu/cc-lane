import Darwin
import Foundation
import Testing
@testable import CCLaneKit

/// 레인 라이브 슬롯을 쓰는 경로마다 자격 파일 수정 시각 신호를 잰다. 경로 하나에 세 갈래를 돌린다 — 파일이
/// 있으면 수정 시각이 오르고 내용은 같으며 `touched` 가 남는다. 파일이 없으면 만들지 않고 `absent` 가 남으며
/// 교체는 끝난다. 갱신이 실패하면 라이브 슬롯과 기록 단계가 앞의 두 갈래와 같고 `failed` 와 errno 가 남는다.
///
/// 준비 단계는 신호 없는 기전으로 돌리고, 잴 단계만 신호를 단 기전으로 돌린다. 차용 기전은 기록 저장소와
/// 키체인 밖에 상태를 두지 않으므로 같은 픽스처 위의 다른 인스턴스가 준비 단계를 이어 받는다.
@Suite(.offPool) struct LaneCredentialsTouchPathTests {
    private let trash = FixtureTrash()
    private static let past = Date(timeIntervalSince1970: 1_000_000_000)
    private static let fileContent = Data(#"{"claudeAiOauth":{"accessToken":"plaintext-copy"}}"#.utf8)

    /// 세 갈래.
    private enum Branch: CaseIterable {
        case present, absent, failing
    }

    /// 한 갈래가 끝난 뒤의 관측. 수정 시각 갱신의 결과와 무관해야 하는 것만 담는다.
    private struct Observed: Hashable {
        let live: Data?
        let state: String
    }

    // MARK: - 갈래 실행

    private static func credentialsFile(_ dir: String) -> URL {
        URL(fileURLWithPath: loginCredentialsPath(forConfigDir: dir))
    }

    private static func modified(_ url: URL) throws -> Date {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    }

    /// 자격 파일을 과거 시각으로 둔다.
    private static func plantFile(in dir: String) throws {
        let file = credentialsFile(dir)
        try fileContent.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: file.path)
    }

    /// 갈래의 신호. 실패 갈래는 가짜가 `EACCES` 를 돌려주고, 나머지는 운영 구현이 실제 파일을 본다.
    private static func signal(_ branch: Branch, audit: InMemoryAuditLog) -> LaneCredentialsSignal {
        switch branch {
        case .present, .absent:
            return LaneCredentialsSignal(touching: LaneCredentialsUtimesTouch(), audit: audit, actor: .scheduler)
        case .failing:
            return LaneCredentialsSignal(touching: RecordingCredentialsTouch(.failed(errno: EACCES)), audit: audit,
                                         actor: .scheduler)
        }
    }

    private static func expectedFields(_ branch: Branch, lane: LaneID) -> [String: AuditValue] {
        switch branch {
        case .present:
            return ["lane": .string(lane.rawValue), "outcome": .string("touched"), "live_session_signal": .bool(true)]
        case .absent:
            return ["lane": .string(lane.rawValue), "outcome": .string("absent"), "live_session_signal": .bool(false)]
        case .failing:
            return ["lane": .string(lane.rawValue), "outcome": .string("failed"), "live_session_signal": .bool(false),
                    "errno": .int(Int(EACCES))]
        }
    }

    /// 한 경로의 세 갈래를 돌린다. `make` 는 갈래마다 새 픽스처를 만들어 준비 단계까지 마치고, 신호를 받아 잴
    /// 단계를 돌린 뒤 관측을 돌려주는 닫힘을 낸다. 잴 단계가 남긴 신호 이벤트는 `touches` 개여야 한다.
    private func runBranches(
        lane: LaneID, touches: Int, _ label: String,
        make: () async throws -> (dir: String, step: (LaneCredentialsSignal) async throws -> Observed)
    ) async throws {
        var observed: [Observed] = []
        for branch in Branch.allCases {
            let (dir, step) = try await make()
            let file = Self.credentialsFile(dir)
            if branch == .present { try Self.plantFile(in: dir) }
            let audit = InMemoryAuditLog()

            observed.append(try await step(Self.signal(branch, audit: audit)))

            let events = audit.recorded()
            #expect(events.count == touches, "\(label) \(branch)")
            for event in events {
                #expect(event == AuditEvent(event: LaneCredentialsSignal.event, actor: .scheduler,
                                            fields: Self.expectedFields(branch, lane: lane)), "\(label) \(branch)")
            }
            switch branch {
            case .present:
                #expect(try Self.modified(file) != Self.past, "\(label)")
                #expect(try Data(contentsOf: file) == Self.fileContent, "\(label)")
            case .absent, .failing:
                #expect(!FileManager.default.fileExists(atPath: file.path), "\(label) \(branch)")
            }
        }
        #expect(Set(observed).count == 1, "\(label) 갈래마다 교체 결과가 같아야 한다")
    }

    // MARK: - 차용 기전

    private static func observe(_ fx: BorrowFixture) async -> Observed {
        Observed(live: await fx.keychain.peek(fx.liveSlot),
                 state: "\(String(describing: fx.phase)) \(fx.records.writes.map(\.phase))")
    }

    private func borrowPath(
        touches: Int = 1, _ label: String, secondDonor: Bool = false,
        prepare: @escaping (BorrowFixture) async throws -> Void = { _ in },
        step: @escaping (BorrowFixture, LaneCredentialsSignal) async throws -> Void
    ) async throws {
        try await runBranches(lane: .cc, touches: touches, label) {
            let fx = try BorrowFixture(trash: trash, secondDonor: secondDonor)
            try await prepare(fx)
            return (fx.laneDirectory, { signal in
                try await step(fx, signal)
                return await Self.observe(fx)
            })
        }
    }

    @Test func borrowStartTouches() async throws {
        try await borrowPath("차용 시작") { (fx, signal) async throws in
            #expect(try await fx.borrow(credentialsSignal: signal).after == .borrowed(.settle))
            #expect(try await fx.access(fx.liveSlot) == "donor-acc")
        }
    }

    @Test func returnTouches() async throws {
        try await borrowPath("반납", prepare: { try await $0.borrow() }) { (fx, signal) async throws in
            #expect(try await fx.run(.unborrow(lane: .cc), credentialsSignal: signal).after == .returning(.settle))
            #expect(try await fx.access(fx.liveSlot) == "home-acc")
        }
    }

    /// 반환 중 레인 슬롯 쓰기가 실패해 `returning/reinject` 에 남은 기록을 정숙 뒤 진행이 이어 간다.
    @Test func resumedReinjectTouches() async throws {
        try await borrowPath("재개 복구", prepare: { fx in
            try await fx.borrow()
            await fx.keychain.failWrite(attempt: await fx.keychain.totalWriteAttempts + 2)
            await #expect(throws: BorrowMechanismError.self) { _ = try await fx.run(.unborrow(lane: .cc)) }
            #expect(fx.phase == .returning(.reinject))
            fx.clock.advance(BorrowRecovery.quietSeconds)
        }) { (fx, signal) async throws in
            #expect(try await fx.run(.reconcileBorrow(lane: .cc), credentialsSignal: signal).after == .returning(.settle))
            #expect(try await fx.access(fx.liveSlot) == "home-acc")
        }
    }

    /// 기증자 슬롯 비우기가 실패하면 자동 롤백이 홈을 다시 넣는다.
    @Test func abortReinjectHomeTouches() async throws {
        try await borrowPath("중단 복구 재주입", prepare: { fx in
            await fx.keychain.failWrite(attempt: 3)
            await #expect(throws: (any Error).self) {
                _ = try await fx.mechanism().apply(.borrow(lane: .cc, donor: fx.donor), spawn: fx.spawn)
            }
        }) { fx, signal in
            _ = try await fx.mechanism(credentialsSignal: signal).rollback(.cc, spawn: fx.spawn)
            #expect(fx.phase == .returning(.settle))
            #expect(try await fx.access(fx.liveSlot) == "home-acc")
        }
    }

    /// 기증자 슬롯을 비운 뒤 기록 쓰기가 실패하면 자동 롤백이 기증자에게 되쓰고 홈을 다시 넣는다.
    @Test func abortWriteBackThenReinjectTouches() async throws {
        try await borrowPath("중단 복구 되쓰기", prepare: { fx in
            fx.records.failWrite(attempt: 5)
            await #expect(throws: BorrowMechanismError.recordWriteFailed) {
                _ = try await fx.mechanism().apply(.borrow(lane: .cc, donor: fx.donor), spawn: fx.spawn)
            }
        }) { fx, signal in
            _ = try await fx.mechanism(credentialsSignal: signal).rollback(.cc, spawn: fx.spawn)
            #expect(try await fx.access(fx.donorSlot) == "donor-acc")
            #expect(try await fx.access(fx.liveSlot) == "home-acc")
        }
    }

    private static func shareDonor(_ fx: BorrowFixture) -> BorrowDonor {
        BorrowDonor(id: "u1", configDir: fx.donorDirectory, triggerWindow: .fiveHour, homeWindows: .unknown,
                    share: true)
    }

    private static func grant(_ access: String, in seconds: Int64, extra: String) -> Data {
        Data(BorrowFixture.credential(access: access, refresh: access + "-ref",
                                      expiresAt: (BorrowFixture.epoch + seconds) * 1000, extra: extra).utf8)
    }

    private static let laneKeys = #","mcpOAuth":{"srv":{"token":"lane-mcp"}}"#
    private static let donorKeys = #","mcpOAuth":{"donor":"stays"}"#

    /// 공유 중 기증자 사본이 더 새것이면 점검이 그 사본을 레인에 쓴다.
    @Test func shareSyncDonorToLaneTouches() async throws {
        try await borrowPath("공유 맞춤", prepare: { fx in
            _ = try await fx.run(.borrow(lane: .cc, donor: Self.shareDonor(fx)))
            await fx.keychain.plant(Self.grant("donor-acc-3", in: 10_800, extra: Self.donorKeys), in: fx.donorSlot)
        }) { fx, signal in
            let synced = try await fx.run(.reconcileBorrow(lane: .cc), credentialsSignal: signal)
            #expect(synced.shareSync == .donorToLane)
            #expect(try await fx.access(fx.liveSlot) == "donor-acc-3")
        }
    }

    /// 공유를 옮김으로 바꿀 때 기증자 사본이 더 새것이면 먼저 레인에 넣는다.
    @Test func shareConversionTouches() async throws {
        try await borrowPath("공유 전환", prepare: { fx in
            _ = try await fx.run(.borrow(lane: .cc, donor: Self.shareDonor(fx)))
            await fx.keychain.plant(Self.grant("donor-acc-6", in: 7_200, extra: Self.donorKeys), in: fx.donorSlot)
            fx.census.set(.idle(resolvedPath: fx.donorDirectory))
        }) { fx, signal in
            let converted = try await fx.run(.reconcileBorrow(lane: .cc), credentialsSignal: signal)
            #expect(converted.after == .borrowed(.settle) && converted.shareSync == .donorToLane)
            #expect(try await fx.access(fx.liveSlot) == "donor-acc-6")
        }
    }

    /// 기증자 교체는 반납과 다른 기증자로의 차용 두 변형이고, 두 번 모두 갱신한다. 그 사이의 정착과 발행은
    /// 레인 슬롯을 쓰지 않는다.
    @Test func donorSwitchTouchesOnBothSwaps() async throws {
        try await borrowPath(touches: 2, "기증자 교체", secondDonor: true, prepare: { try await $0.borrow() }) { fx, signal in
            _ = try await fx.run(.unborrow(lane: .cc), credentialsSignal: signal)
            var rounds = 0
            while fx.phase != BorrowPhase.none, rounds < 4 {
                fx.clock.advance(BorrowRecovery.settleSeconds)
                _ = try await fx.run(.reconcileBorrow(lane: .cc), credentialsSignal: signal)
                rounds += 1
            }
            #expect(fx.phase == BorrowPhase.none)
            let switched = try await fx.run(.borrow(lane: .cc, donor: fx.secondDonor), credentialsSignal: signal)
            #expect(switched.after == .borrowed(.settle) && switched.donorID == "u2")
            #expect(try await fx.access(fx.liveSlot) == "donor2-acc")
        }
    }

    // MARK: - 재결속 기전

    private static func observe(_ fx: RebindFixture, lane: LaneID) async throws -> Observed {
        let binding = try fx.store.loadPool().bindings.first { $0.lane == lane.rawValue }
        return Observed(live: try await fx.keychain.read(fx.liveSlot(of: lane)), state: "\(String(describing: binding))")
    }

    @Test(arguments: [LaneID.cc, .cci])
    func rebindApplyTouches(lane: LaneID) async throws {
        try await runBranches(lane: lane, touches: 1, "재결속 적용 \(lane.rawValue)") {
            let fx = try RebindFixture(trash: trash, cci: true)
            return (fx.laneDirectory(lane).path, { signal in
                _ = try await fx.mechanism(credentialsSignal: signal)
                    .apply(.rebind(lane: lane, targetSlug: "b"), spawn: Self.spawn)
                #expect(RebindFixture.string(try await fx.credential(fx.liveSlot(of: lane)),
                                             "claudeAiOauth", "accessToken") == "tok-b")
                return try await Self.observe(fx, lane: lane)
            })
        }
    }

    @Test(arguments: [LaneID.cc, .cci])
    func rebindRollbackTouches(lane: LaneID) async throws {
        try await runBranches(lane: lane, touches: 1, "재결속 되돌리기 \(lane.rawValue)") {
            let fx = try RebindFixture(trash: trash, cci: true)
            _ = try await fx.mechanism().apply(.rebind(lane: lane, targetSlug: "b"), spawn: Self.spawn)
            return (fx.laneDirectory(lane).path, { signal in
                _ = try await fx.mechanism(credentialsSignal: signal).rollback(lane, spawn: Self.spawn)
                #expect(RebindFixture.string(try await fx.credential(fx.liveSlot(of: lane)),
                                             "claudeAiOauth", "accessToken") == "live-a")
                return try await Self.observe(fx, lane: lane)
            })
        }
    }

    private static var spawn: BoundChildSpawner { BoundChildSpawner(spawner: NoopChildSpawner(), timeout: .seconds(2)) }

    // MARK: - 비대상 쓰기

    /// 레인 슬롯을 쓰지 않는 단계는 파일이 있어도 시각을 올리지 않고 아무것도 남기지 않는다.
    private func untouched(_ label: String, prepare: (BorrowFixture) async throws -> Void,
                           step: (BorrowFixture, LaneCredentialsSignal) async throws -> Void) async throws {
        let fx = try BorrowFixture(trash: trash)
        try await prepare(fx)
        try Self.plantFile(in: fx.laneDirectory)
        let audit = InMemoryAuditLog()
        try await step(fx, Self.signal(.present, audit: audit))
        #expect(audit.recorded().isEmpty, "\(label)")
        #expect(try Self.modified(Self.credentialsFile(fx.laneDirectory)) == Self.past, "\(label)")
    }

    @Test func shareSyncLaneToDonorDoesNotTouch() async throws {
        try await untouched("공유 맞춤 레인에서 기증자로", prepare: { fx in
            _ = try await fx.run(.borrow(lane: .cc, donor: Self.shareDonor(fx)))
            await fx.keychain.plant(Self.grant("donor-acc-2", in: 7_200, extra: Self.laneKeys), in: fx.liveSlot)
        }) { (fx, signal) async throws in
            #expect(try await fx.run(.reconcileBorrow(lane: .cc), credentialsSignal: signal).shareSync == .laneToDonor)
        }
    }

    /// 반환 뒤 회전된 홈 grant 의 정착은 볼트 홈 슬롯만 쓴다.
    @Test func parkingOnlySettleDoesNotTouch() async throws {
        try await untouched("파킹 슬롯 정착", prepare: { fx in
            try await fx.borrow()
            _ = try await fx.run(.unborrow(lane: .cc))
            await fx.keychain.plant(Data(BorrowFixture.credential(
                access: "home-acc-R", refresh: "home-ref-R", expiresAt: (BorrowFixture.epoch + 28_800) * 1000,
                extra: #","mcpOAuth":{"srv":{"token":"lane-mcp-2"}}"#).utf8), in: fx.liveSlot)
            fx.clock.advance(BorrowRecovery.settleSeconds)
        }) { (fx, signal) async throws in
            #expect(try await fx.run(.reconcileBorrow(lane: .cc), credentialsSignal: signal).after == .returning(.publish))
            #expect(try await fx.access(fx.parkingSlot) == "home-acc-R")
        }
    }

    /// 레인 슬롯 쓰기 자체가 실패하면 갱신하지 않는다.
    @Test func failedLaneWriteDoesNotTouch() async throws {
        try await untouched("라이브 슬롯 쓰기 실패", prepare: { fx in
            await fx.keychain.failWrite(attempt: 2)
        }) { (fx, signal) async throws in
            await #expect(throws: (any Error).self) { try await fx.borrow(credentialsSignal: signal) }
            #expect(try await fx.access(fx.liveSlot) == "home-acc")
        }
    }
}
