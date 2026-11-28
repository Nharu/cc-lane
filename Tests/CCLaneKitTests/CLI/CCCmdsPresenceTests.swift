import Testing
import Foundation
@testable import CCLaneKit

/// cc-cmds 상태 디렉터리의 부재 판정. 그 자리에 아무것도 없을 때만 없음이고, 애매한 것은 전부 있음이다.
@Suite(.offPool) struct CCCmdsPresenceTests {
    private let trash = FixtureTrash()

    /// 임시 상태 루트. 판정 대상은 그 아래의 `cc-cmds` 다.
    private func stateRoot() throws -> URL {
        let root = testTemporaryRoot
            .appendingPathComponent("cc-lane-cc-cmds-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        return root
    }

    @Test func onlyNothingInPlaceIsAbsent() throws {
        let root = try stateRoot()
        let target = root.appendingPathComponent("cc-cmds", isDirectory: true)
        #expect(CCCmdsPresence.probe(stateDirectory: target) == .absent)

        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        #expect(CCCmdsPresence.probe(stateDirectory: target) == .present)
        try FileManager.default.removeItem(at: target)

        try FileManager.default.createSymbolicLink(at: target,
                                                   withDestinationURL: root.appendingPathComponent("missing"))
        #expect(CCCmdsPresence.probe(stateDirectory: target) == .present)
        try FileManager.default.removeItem(at: target)

        try Data("x".utf8).write(to: target)
        #expect(CCCmdsPresence.probe(stateDirectory: target) == .present)
    }

    /// 상위 디렉터리를 읽을 수 없어 조회가 실패하면 있음으로 접는다.
    @Test func failedLookupIsPresent() throws {
        let root = try stateRoot()
        let parent = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        let target = parent.appendingPathComponent("cc-cmds", isDirectory: true)
        #expect(CCCmdsPresence.probe(stateDirectory: target) == .present)
    }

    /// 경로는 XDG 상태 루트가 있으면 그 아래, 없으면 홈의 `.local/state` 아래이고, 임대 디렉터리의 두 단계 위다.
    @Test func stateDirectoryFollowsTheLeaseDirectory() throws {
        let home = try stateRoot()
        let xdg = home.appendingPathComponent("xdg-state", isDirectory: true).path
        let withXDG = try InventoryEnvironment.resolve(home: home.path, xdgConfigHome: nil, xdgStateHome: xdg)
        #expect(withXDG.ccCmdsStateDirectory.path == xdg + "/cc-cmds")
        let withoutXDG = try InventoryEnvironment.resolve(home: home.path, xdgConfigHome: nil, xdgStateHome: nil)
        #expect(withoutXDG.ccCmdsStateDirectory.path == home.path + "/.local/state/cc-cmds")
        for environment in [withXDG, withoutXDG] {
            #expect(environment.ccCmdsStateDirectory.path
                    == environment.leasesDirectory.deletingLastPathComponent().deletingLastPathComponent().path)
        }
    }

    // MARK: - 소스 불변식

    private struct SourceFile {
        let name: String
        let text: String
    }

    /// 조각으로 조립한다 — 이 파일 자신이 걸리지 않게.
    private static let presenceName = "CCCmds" + "Presence"
    private static let directoryName = "ccCmds" + "StateDirectory"

    private static func kitSources() throws -> [SourceFile] {
        let directory = packageRootDirectory().appendingPathComponent("Sources/CCLaneKit", isDirectory: true)
        let enumerator = try #require(FileManager.default.enumerator(atPath: directory.path))
        var found: [SourceFile] = []
        while let relative = enumerator.nextObject() as? String {
            guard relative.hasSuffix(".swift") else { continue }
            let url = directory.appendingPathComponent(relative)
            found.append(SourceFile(name: url.lastPathComponent, text: try String(contentsOf: url, encoding: .utf8)))
        }
        return found
    }

    /// 판정을 부르는 Kit 소스는 판정 자신과 두 보고 코어뿐이고, 경로를 부르는 Kit 소스는 환경 해석뿐이다. 차용·대여·
    /// 발행 소스는 판정을 읽지 않는다.
    @Test func onlyTheReportCoresNameThePresence() throws {
        let kit = try Self.kitSources()
        #expect(kit.count > 100)
        #expect(Set(kit.filter { $0.text.contains(Self.presenceName) }.map(\.name))
                == ["CCCmdsPresence.swift", "ObservationReport.swift", "WeeklyResetBackfill.swift"])
        #expect(Set(kit.filter { $0.text.contains(Self.directoryName) }.map(\.name)) == ["InventoryEnvironment.swift"])
    }
}
