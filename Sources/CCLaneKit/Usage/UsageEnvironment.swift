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

    /// 사람이 쓴 대여 덮어쓰기. 인벤토리와 같은 디렉터리에 산다 — 리셋권 기록처럼 사람이 정하는 설정이다.
    package var lendingOverrideFile: URL {
        inventory.inventoryDirectory.appendingPathComponent(Self.lendingOverrideFileName)
    }

    /// 발행기의 대여 상태(표본·이력·트립와이어). 사용량 파일 곁에 살고, 그 파일의 잠금 아래에서만 읽고 쓴다.
    package var lendingStateFile: URL {
        usageDirectory.appendingPathComponent(Self.lendingStateFileName)
    }

    /// 계정별 창 값의 상시 이력. 하루 파일(`<UTC 날짜>.jsonl`)이 이 디렉터리에 쌓인다.
    var usageHistoryDirectory: URL {
        usageDirectory.appendingPathComponent(Self.usageHistoryDirectoryName, isDirectory: true)
    }

    /// 주간 리셋 대조 행. 그룹마다 리셋 한 번에 한 줄이고 정리하지 않는다.
    var weeklyResetsFile: URL {
        usageDirectory.appendingPathComponent(Self.weeklyResetsFileName)
    }

    /// 그룹마다 마지막으로 관측한 주간 리셋의 기억. 대조 행 기록자만 쓰고, 사용량 파일의 잠금 아래에서만 읽고 쓴다.
    var weeklyResetStateFile: URL {
        usageDirectory.appendingPathComponent(Self.weeklyResetStateFileName)
    }

    /// 놓친 주간 리셋 사건 기록. 덧붙이기만 하고 정리하지 않으며, 대조 행 기록자가 사용량 파일의 잠금 아래에서만 쓴다.
    var weeklyResetMissesFile: URL {
        usageDirectory.appendingPathComponent(Self.weeklyResetMissesFileName)
    }

    /// 조직마다의 5시간 한도 판정과 진행 중인 고정 0 구간. 판정기만 쓰고, 사용량 파일의 잠금 아래에서만 읽고 쓴다.
    var fiveHourLimitStateFile: URL {
        usageDirectory.appendingPathComponent(Self.fiveHourLimitStateFileName)
    }

    /// 계정별 사용량 수집 상태. 수집기만 원자 교체로 쓰고, 발행기는 읽기만 한다.
    package var usageCollectionFile: URL {
        usageDirectory.appendingPathComponent(Self.usageCollectionFileName)
    }

    /// 수집기의 토큰 갱신을 멈추는 표지 파일. 있으면 갱신과 되쓰기를 하지 않는다. 수집기가 회차마다 다시 본다.
    package var usageRefreshDisabledFile: URL {
        usageDirectory.appendingPathComponent(Self.usageRefreshDisabledFileName)
    }

    /// 수집 작업의 설치 기록. 표지를 만들지 정하는 근거라 수집 상태 파일과 따로 둔다 — 상태 파일을 지우거나
    /// 초기화해도 이 기록이 남아 있으면 표지를 다시 만들지 않는다.
    package var usageCollectionInstallFile: URL {
        usageDirectory.appendingPathComponent(Self.usageCollectionInstallFileName)
    }

    /// cc-cmds 라우터의 관측 로그. 임대 표 디렉터리의 형제 `observe/` 에 있다. 읽기만 한다.
    var routeObserveFile: URL {
        inventory.leasesDirectory.deletingLastPathComponent()
            .appendingPathComponent(Self.routeObserveDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.routeObserveFileName)
    }

    package static let usageFileName = "usage.json"
    package static let lendingOverrideFileName = "lending.json"
    package static let lendingStateFileName = "lending-state.json"
    static let usageHistoryDirectoryName = "usage-history"
    static let weeklyResetsFileName = "weekly-resets.jsonl"
    static let weeklyResetStateFileName = "weekly-reset-state.json"
    static let weeklyResetMissesFileName = "weekly-reset-misses.jsonl"
    static let fiveHourLimitStateFileName = "five-hour-limit-state.json"
    package static let usageCollectionFileName = "usage-collection.json"
    package static let usageRefreshDisabledFileName = "usage-refresh.disabled"
    package static let usageCollectionInstallFileName = "usage-collection-install.json"
    static let routeObserveDirectoryName = "observe"
    static let routeObserveFileName = "route.jsonl"
    /// 홈 아래 트래커 plist 의 기본 자리. `fleet.sh` 의 `TRACKER_PLIST` 기본값과 같은 철자다.
    package static let defaultTrackerPlistRelativePath = "Library/Preferences/HamedElfayome.Claude-Usage.plist"
}

/// 사용량 경로 주입의 실패.
package enum UsageEnvironmentError: Error, Equatable, Sendable {
    case inventory(InventoryEnvironmentError)
    case trackerPlistNotAbsolute(String)
}
