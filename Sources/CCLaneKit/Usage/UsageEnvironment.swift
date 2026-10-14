import Foundation

/// 사용량 발행기가 쓰는 주입 경로.
///
/// ``InventoryEnvironment`` 와 같은 원칙이다 — 엔진은 자기 루트를 환경에서 해석하지 않고, 조립 지점이
/// 읽어 온 문자열을 받아 계산만 한다. 홈·XDG 규칙(빈 XDG 는 미설정, 홈이 비었거나 상대 경로이거나
/// `/` 로 끝나면 거부, 상대 XDG 거부)은 인벤토리 쪽 해석을 그대로 거친다. 두 파일이 같은 홈을 다른
/// 규칙으로 읽으면 발행기가 라우터가 보지 않는 인벤토리를 조인하게 된다.
package struct UsageEnvironment: Sendable, Equatable {
    /// 조인할 인벤토리의 경로와 불변식 접두.
    package let inventory: InventoryEnvironment
    /// `${XDG_STATE_HOME:-$HOME/.local/state}/cc-lane/usage.json`.
    package let usageFile: URL
    /// 서드파티 사용량 트래커의 preference plist. 읽기만 한다.
    package let trackerPlist: URL

    package init(inventory: InventoryEnvironment, usageFile: URL, trackerPlist: URL) {
        self.inventory = inventory
        self.usageFile = usageFile
        self.trackerPlist = trackerPlist
    }

    /// 조립 지점이 읽은 환경 값으로 경로를 계산한다.
    ///
    /// `trackerPlist` 는 기본 경로를 덮어쓰는 값이며 비었으면 미설정으로 본다. 상대 경로는 거부한다 —
    /// 작업 디렉터리에 따라 다른 plist 를 읽는 발행기는 어느 트래커를 관측했는지 말할 수 없다.
    package static func resolve(home: String?, xdgConfigHome: String?, xdgStateHome: String?,
                                trackerPlist: String? = nil) throws(UsageEnvironmentError) -> UsageEnvironment {
        let inventory: InventoryEnvironment
        do {
            inventory = try InventoryEnvironment.resolve(home: home, xdgConfigHome: xdgConfigHome,
                                                         xdgStateHome: xdgStateHome)
        } catch {
            throw .inventory(error)
        }
        let stateRoot: String
        if let xdgStateHome, !xdgStateHome.isEmpty {
            stateRoot = xdgStateHome
        } else {
            stateRoot = inventory.home + "/.local/state"
        }
        let tracker: String
        if let trackerPlist, !trackerPlist.isEmpty {
            guard trackerPlist.hasPrefix("/") else { throw .trackerPlistNotAbsolute(trackerPlist) }
            tracker = trackerPlist
        } else {
            tracker = inventory.home + "/" + defaultTrackerPlistRelativePath
        }
        return UsageEnvironment(
            inventory: inventory,
            usageFile: URL(fileURLWithPath: stateRoot, isDirectory: true)
                .appendingPathComponent("cc-lane", isDirectory: true)
                .appendingPathComponent(usageFileName),
            trackerPlist: URL(fileURLWithPath: tracker, isDirectory: false))
    }

    /// 사용량 파일이 사는 디렉터리.
    package var usageDirectory: URL { usageFile.deletingLastPathComponent() }

    /// 사람이 쓴 리셋권 기록. 인벤토리와 같은 디렉터리에 산다 — 둘 다 사람이 손으로 고치는 설정이다.
    package var resetPassFile: URL {
        inventory.inventoryDirectory.appendingPathComponent(ResetPassRecord.fileName)
    }

    package static let usageFileName = "usage.json"
    /// 홈 아래 트래커 plist 의 기본 자리. `fleet.sh` 의 `TRACKER_PLIST` 기본값과 같은 철자다.
    package static let defaultTrackerPlistRelativePath = "Library/Preferences/HamedElfayome.Claude-Usage.plist"
}

/// 사용량 경로 주입의 실패.
package enum UsageEnvironmentError: Error, Equatable, Sendable {
    case inventory(InventoryEnvironmentError)
    case trackerPlistNotAbsolute(String)
}
