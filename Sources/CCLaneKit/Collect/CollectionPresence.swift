import Foundation
import IOKit

// 수집기가 지금 네트워크 요청을 보내도 되는가. 사람이 쓰지 않는 기기에서 요청이 나가지 않게 한다. 값은 부를 때마다
// 커널에서 새로 읽고 기억하지 않는다 — 회차가 도는 사이에도 기기가 잠들거나 잠긴다.

/// 요청을 보내도 되는 기기 상태의 판정. 위에서부터 먼저 맞는 줄을 쓴다.
/// - 전원 능력에 그래픽이 없거나 읽지 못하면 금지다. 기기가 잠들었거나 화면 없이 잠깐 깬 상태다.
/// - 화면이 잠겼거나 잠금을 읽지 못하면, 실행 중인 임대가 하나라도 있을 때만 허용한다. 임대 수를 정할 수 없으면
///   금지다.
/// - 그 밖은 허용한다. 화면만 꺼진 상태도 여기다.
struct CollectionPresence: Sendable {
    /// `System Capabilities` 의 그래픽 비트. 완전히 깬 기기에만 선다.
    static let graphicsCapability = 0x02

    let powerCapabilities: @Sendable () -> Int?
    let screenLocked: @Sendable () -> Bool?
    /// 계정마다 산 임대의 수. 잠겼을 때만 읽는다.
    let runningLeases: @Sendable () -> [String: Int]?

    func allowsRequests() -> Bool {
        guard let capabilities = powerCapabilities(), capabilities & Self.graphicsCapability != 0 else { return false }
        guard screenLocked() ?? true else { return true }
        guard let leases = runningLeases() else { return false }
        return leases.values.reduce(0, +) >= 1
    }

    static func production(inventory: InventoryEnvironment) -> CollectionPresence {
        let occupancy = LeaseOccupancy(inventory: inventory)
        return CollectionPresence(powerCapabilities: { systemCapabilities() }, screenLocked: { consoleLocked() },
                                  runningLeases: { occupancy.counts() })
    }

    // MARK: - IORegistry

    private static func systemCapabilities() -> Int? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        return (property("System Capabilities", of: root) as? NSNumber)?.intValue
    }

    private static func consoleLocked() -> Bool? {
        (property("IOConsoleLocked", of: IORegistryGetRootEntry(kIOMainPortDefault)) as? NSNumber)?.boolValue
    }

    /// 항목의 속성 하나를 읽고 항목을 놓는다. 항목이나 속성이 없으면 nil.
    private static func property(_ key: String, of entry: io_registry_entry_t) -> Any? {
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        return IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
