import Testing
import Foundation
@testable import CCLaneKit

/// 사용량 경로 주입. 경로 계산만 보며 파일 시스템에 닿지 않는다.
@Suite struct UsageEnvironmentTests {
    private static let home = "/fixture/home"

    @Test func defaultsFollowHome() throws {
        let environment = try UsageEnvironment.resolve(home: Self.home, xdgConfigHome: nil, xdgStateHome: nil)
        #expect(environment.usageFile.path == "/fixture/home/.local/state/cc-lane/usage.json")
        #expect(environment.trackerPlist.path
                == "/fixture/home/Library/Preferences/HamedElfayome.Claude-Usage.plist")
        #expect(environment.inventory.inventoryFile.path == "/fixture/home/.config/cc-lane/accounts.json")
        #expect(environment.inventory.configDirPrefix == "/fixture/home/.claude-")
    }

    @Test func xdgStateHomeMovesUsageFile() throws {
        let environment = try UsageEnvironment.resolve(home: Self.home, xdgConfigHome: "/x/config",
                                                       xdgStateHome: "/x/state")
        #expect(environment.usageFile.path == "/x/state/cc-lane/usage.json")
        #expect(environment.inventory.inventoryFile.path == "/x/config/cc-lane/accounts.json")
    }

    @Test func observationPathsFollowStateRoot() throws {
        let plain = try UsageEnvironment.resolve(home: Self.home, xdgConfigHome: nil, xdgStateHome: nil)
        #expect(plain.usageHistoryDirectory.path == "/fixture/home/.local/state/cc-lane/usage-history")
        #expect(plain.weeklyResetsFile.path == "/fixture/home/.local/state/cc-lane/weekly-resets.jsonl")
        #expect(plain.weeklyResetStateFile.path == "/fixture/home/.local/state/cc-lane/weekly-reset-state.json")
        #expect(plain.fiveHourLimitStateFile.path == "/fixture/home/.local/state/cc-lane/five-hour-limit-state.json")
        #expect(plain.routeObserveFile.path == "/fixture/home/.local/state/cc-cmds/pace/observe/route.jsonl")
        let moved = try UsageEnvironment.resolve(home: Self.home, xdgConfigHome: nil, xdgStateHome: "/x/state")
        #expect(moved.usageHistoryDirectory.path == "/x/state/cc-lane/usage-history")
        #expect(moved.weeklyResetsFile.path == "/x/state/cc-lane/weekly-resets.jsonl")
        #expect(moved.weeklyResetStateFile.path == "/x/state/cc-lane/weekly-reset-state.json")
        #expect(moved.fiveHourLimitStateFile.path == "/x/state/cc-lane/five-hour-limit-state.json")
        #expect(moved.routeObserveFile.path == "/x/state/cc-cmds/pace/observe/route.jsonl")
    }

    @Test func weeklyResetMissesFileFollowsStateRoot() throws {
        let plain = try UsageEnvironment.resolve(home: Self.home, xdgConfigHome: nil, xdgStateHome: nil)
        #expect(plain.weeklyResetMissesFile.path == "/fixture/home/.local/state/cc-lane/weekly-reset-misses.jsonl")
        let moved = try UsageEnvironment.resolve(home: Self.home, xdgConfigHome: nil, xdgStateHome: "/x/state")
        #expect(moved.weeklyResetMissesFile.path == "/x/state/cc-lane/weekly-reset-misses.jsonl")
    }

    @Test func collectionPathsFollowStateRoot() throws {
        let plain = try UsageEnvironment.resolve(home: Self.home, xdgConfigHome: nil, xdgStateHome: nil)
        #expect(plain.usageCollectionFile.path == "/fixture/home/.local/state/cc-lane/usage-collection.json")
        #expect(plain.usageRefreshDisabledFile.path == "/fixture/home/.local/state/cc-lane/usage-refresh.disabled")
        #expect(plain.usageCollectionInstallFile.path
                == "/fixture/home/.local/state/cc-lane/usage-collection-install.json")
        let moved = try UsageEnvironment.resolve(home: Self.home, xdgConfigHome: nil, xdgStateHome: "/x/state")
        #expect(moved.usageCollectionFile.path == "/x/state/cc-lane/usage-collection.json")
        #expect(moved.usageRefreshDisabledFile.path == "/x/state/cc-lane/usage-refresh.disabled")
        #expect(moved.usageCollectionInstallFile.path == "/x/state/cc-lane/usage-collection-install.json")
        // 세 파일 모두 usage.json 옆이다.
        for file in [moved.usageCollectionFile, moved.usageRefreshDisabledFile, moved.usageCollectionInstallFile] {
            #expect(file.deletingLastPathComponent() == moved.usageDirectory)
        }
    }

    @Test func emptyXDGIsUnset() throws {
        let environment = try UsageEnvironment.resolve(home: Self.home, xdgConfigHome: "", xdgStateHome: "",
                                                       trackerPlist: "")
        #expect(environment.usageFile.path == "/fixture/home/.local/state/cc-lane/usage.json")
        #expect(environment.trackerPlist.path
                == "/fixture/home/Library/Preferences/HamedElfayome.Claude-Usage.plist")
    }

    @Test func relativeXDGStateHomeIsRefused() {
        #expect(throws: UsageEnvironmentError.inventory(.xdgNotAbsolute(name: "XDG_STATE_HOME", value: "state"))) {
            try UsageEnvironment.resolve(home: Self.home, xdgConfigHome: nil, xdgStateHome: "state")
        }
    }

    @Test func homeFaultsAreRefused() {
        #expect(throws: UsageEnvironmentError.inventory(.homeMissing)) {
            try UsageEnvironment.resolve(home: nil, xdgConfigHome: nil, xdgStateHome: nil)
        }
        #expect(throws: UsageEnvironmentError.inventory(.homeNotAbsolute("home"))) {
            try UsageEnvironment.resolve(home: "home", xdgConfigHome: nil, xdgStateHome: nil)
        }
        #expect(throws: UsageEnvironmentError.inventory(.homeTrailingSlash("/fixture/home/"))) {
            try UsageEnvironment.resolve(home: "/fixture/home/", xdgConfigHome: nil, xdgStateHome: nil)
        }
    }

    @Test func trackerPlistOverride() throws {
        let environment = try UsageEnvironment.resolve(home: Self.home, xdgConfigHome: nil, xdgStateHome: nil,
                                                       trackerPlist: "/elsewhere/tracker.plist")
        #expect(environment.trackerPlist.path == "/elsewhere/tracker.plist")
        #expect(throws: UsageEnvironmentError.trackerPlistNotAbsolute("tracker.plist")) {
            try UsageEnvironment.resolve(home: Self.home, xdgConfigHome: nil, xdgStateHome: nil,
                                         trackerPlist: "tracker.plist")
        }
    }
}
