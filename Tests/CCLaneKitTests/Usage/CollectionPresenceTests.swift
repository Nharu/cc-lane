import Testing
@testable import CCLaneKit

/// 요청을 보내도 되는 기기 상태의 판정. 세 판독은 모두 주입한 값이라 실제 기기 상태와 무관하다.
@Suite(.offPool) struct CollectionPresenceTests {
    /// 완전히 깬 기기의 전원 능력. CPU·그래픽·소리·네트워크 비트가 모두 섰다.
    static let awake = 15
    /// 화면 없이 잠깐 깬 기기의 전원 능력. 그래픽과 소리 비트가 없다.
    static let darkWake = 9

    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let power: Int?
        let locked: Bool?
        let leases: [String: Int]?
        let allowed: Bool

        var testDescription: String { name }
    }

    static func presence(_ power: Int?, _ locked: Bool?, _ leases: [String: Int]?) -> CollectionPresence {
        CollectionPresence(powerCapabilities: { power }, screenLocked: { locked }, runningLeases: { leases })
    }

    @Test(arguments: [
        Case(name: "절전", power: 0, locked: false, leases: ["a": 1], allowed: false),
        Case(name: "잠깐 깨어남", power: darkWake, locked: false, leases: ["a": 1], allowed: false),
        Case(name: "잠깐 깨어남·잠김·실행 있음", power: darkWake, locked: true, leases: ["a": 1], allowed: false),
        Case(name: "전원 판독 실패", power: nil, locked: false, leases: ["a": 1], allowed: false),
        Case(name: "잠김·실행 있음", power: awake, locked: true, leases: ["a": 0, "b": 1], allowed: true),
        Case(name: "잠김·실행 없음", power: awake, locked: true, leases: ["a": 0], allowed: false),
        Case(name: "잠김·계정 없음", power: awake, locked: true, leases: [:], allowed: false),
        Case(name: "잠김·실행 수 모름", power: awake, locked: true, leases: nil, allowed: false),
        Case(name: "잠금 판독 실패·실행 있음", power: awake, locked: nil, leases: ["a": 1], allowed: true),
        Case(name: "잠금 판독 실패·실행 없음", power: awake, locked: nil, leases: [:], allowed: false),
        Case(name: "잠금 판독 실패·실행 수 모름", power: awake, locked: nil, leases: nil, allowed: false),
        Case(name: "잠기지 않음", power: awake, locked: false, leases: [:], allowed: true),
        Case(name: "잠기지 않음·실행 수 모름", power: awake, locked: false, leases: nil, allowed: true),
        Case(name: "그래픽 비트만", power: 2, locked: false, leases: nil, allowed: true),
    ])
    func stateDecidesWhetherToRequest(_ state: Case) {
        #expect(Self.presence(state.power, state.locked, state.leases).allowsRequests() == state.allowed)
    }

    /// 임대 수는 잠겼을 때만 읽는다. 전원이 막으면 잠금도 읽지 않는다.
    @Test func laterReadsHappenOnlyWhenTheyDecide() {
        func reads(power: Int?, locked: Bool?) -> (lock: Int, leases: Int) {
            let lock = CollectReadCount()
            let leases = CollectReadCount()
            _ = CollectionPresence(powerCapabilities: { power },
                                   screenLocked: { _ = lock.next(); return locked },
                                   runningLeases: { _ = leases.next(); return [:] }).allowsRequests()
            return (lock.count, leases.count)
        }
        #expect(reads(power: Self.darkWake, locked: true) == (0, 0))
        #expect(reads(power: Self.awake, locked: false) == (1, 0))
        #expect(reads(power: Self.awake, locked: true) == (1, 1))
        #expect(reads(power: Self.awake, locked: nil) == (1, 1))
    }

    /// 부를 때마다 새로 읽는다.
    @Test func everyCallReadsAgain() {
        let calls = CollectReadCount()
        let presence = CollectionPresence(powerCapabilities: { calls.next() == 1 ? Self.awake : Self.darkWake },
                                          screenLocked: { false }, runningLeases: { nil })
        #expect(presence.allowsRequests())
        #expect(!presence.allowsRequests())
    }
}
