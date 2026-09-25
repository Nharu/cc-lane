import Testing
import Foundation
@testable import CCLaneKit

/// 계정 디렉터리 준비·드리프트 검사·재연결. 홈은 전부 임시 디렉터리이며 실제 설정 디렉터리에
/// 닿는 경로가 없다.
@Suite struct AccountProvisioningTests {
    private let trash = FixtureTrash()

    /// 공유 원본 여섯 항목을 모두 갖춘 임시 홈.
    private func makeHome(omitting omitted: Set<SharedItem> = []) throws -> AccountHomeLayout {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-provision-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        trash.track(home)
        let layout = AccountHomeLayout(home: home)
        try FileManager.default.createDirectory(at: layout.sharedRoot, withIntermediateDirectories: true)
        for item in SharedItem.allCases where !omitted.contains(item) {
            let url = layout.source(item)
            switch item {
            case .claudeMD, .settingsJSON:
                try Data("source \(item.fileName)\n".utf8).write(to: url)
            case .skills, .commands, .agents, .plugins:
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
        }
        return layout
    }

    private func id(_ raw: String) throws -> AccountDirID {
        try #require(AccountDirID(raw))
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? NSNumber).intValue
    }

    // MARK: - id 값역

    @Test func rejectsInvalidAndReservedIDs() {
        for raw in ["", "..", ".", "a/b", "/abs", "shared", "Shared", "cc", "CC", "a b", "é", "a_b", "a.b"] {
            #expect(AccountDirID(raw) == nil, "거부돼야 한다: \(raw)")
        }
        for raw in ["work", "work-1", "A2", "cci"] {
            #expect(AccountDirID(raw) != nil, "허용돼야 한다: \(raw)")
        }
    }

    @Test func accountDirectoryIsNamedUnderHome() throws {
        let layout = AccountHomeLayout(home: URL(fileURLWithPath: "/fixture/home"))
        #expect(layout.accountDirectory(try id("work")).path == "/fixture/home/.claude-work")
        #expect(layout.sharedRoot.path == "/fixture/home/.claude-shared")
        #expect(layout.linkTarget(.settingsJSON) == "/fixture/home/.claude-shared/settings.json")
    }

    // MARK: - 준비

    @Test func provisionCreatesSixAbsoluteLinksWithOwnerOnlyMode() throws {
        let layout = try makeHome()
        let account = try id("work")
        let report = try AccountProvisioner(layout: layout).provision(account)

        #expect(report.directory == .present)
        #expect(!report.isDrifted)
        #expect(report.items.count == 6)
        #expect(try permissions(layout.accountDirectory(account)) == 0o700)
        for item in SharedItem.allCases {
            let destination = try FileManager.default.destinationOfSymbolicLink(
                atPath: layout.linkLocation(item, in: account).path)
            #expect(destination == layout.source(item).path)
        }
    }

    @Test func provisionIsIdempotent() throws {
        let layout = try makeHome()
        let account = try id("work")
        let provisioner = AccountProvisioner(layout: layout)
        let first = try provisioner.provision(account)
        let listing = try FileManager.default.contentsOfDirectory(atPath: layout.accountDirectory(account).path).sorted()
        let second = try provisioner.provision(account)
        #expect(first == second)
        #expect(try FileManager.default.contentsOfDirectory(atPath: layout.accountDirectory(account).path).sorted() == listing)
    }

    @Test func provisionDoesNotOverwriteRealSettingsFile() throws {
        let layout = try makeHome()
        let account = try id("work")
        let directory = layout.accountDirectory(account)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: NSNumber(value: 0o700)])
        let own = Data("{\"mine\":true}\n".utf8)
        try own.write(to: layout.linkLocation(.settingsJSON, in: account))

        let report = try AccountProvisioner(layout: layout).provision(account)

        #expect(report.state(of: .settingsJSON) == .replaced(.file))
        #expect(report.isDrifted)
        #expect(try Data(contentsOf: layout.linkLocation(.settingsJSON, in: account)) == own)
        #expect(report.state(of: .skills) == .linked)
    }

    @Test func provisionRefusesWidenedExistingDirectoryWithoutFixingIt() throws {
        let layout = try makeHome()
        let account = try id("work")
        let directory = layout.accountDirectory(account)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: NSNumber(value: 0o755)])
        #expect(throws: ProvisionError.directoryModeMismatch(path: directory.path, expected: 0o700, found: 0o755)) {
            try AccountProvisioner(layout: layout).provision(account)
        }
        #expect(try permissions(directory) == 0o755)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func provisionLeavesNoDanglingLinkWhenSourceIsMissing() throws {
        let layout = try makeHome(omitting: [.plugins])
        let account = try id("work")
        let report = try AccountProvisioner(layout: layout).provision(account)
        #expect(report.state(of: .plugins) == .sourceMissing)
        #expect(FileNode.at(layout.linkLocation(.plugins, in: account)) == .absent)
        #expect(report.isDrifted)
    }

    // MARK: - 드리프트 판정

    @Test func inspectorClassifiesEveryDriftState() throws {
        let layout = try makeHome(omitting: [.agents])
        let account = try id("work")
        try AccountProvisioner(layout: layout).provision(account)
        let fm = FileManager.default

        // commands: 링크를 지운다 → missing
        try fm.removeItem(at: layout.linkLocation(.commands, in: account))
        // skills: 다른 곳을 가리키게 한다 → wrongTarget
        try fm.removeItem(at: layout.linkLocation(.skills, in: account))
        try fm.createSymbolicLink(atPath: layout.linkLocation(.skills, in: account).path,
                                  withDestinationPath: "/elsewhere/skills")
        // plugins: 실물 디렉터리로 치환 → replaced(directory)
        try fm.removeItem(at: layout.linkLocation(.plugins, in: account))
        try fm.createDirectory(at: layout.linkLocation(.plugins, in: account), withIntermediateDirectories: false)
        // settings.json: 실물 파일로 치환 → replaced(file)
        try fm.removeItem(at: layout.linkLocation(.settingsJSON, in: account))
        try Data("{}".utf8).write(to: layout.linkLocation(.settingsJSON, in: account))

        let report = AccountDriftInspector(layout: layout).inspect(account)
        #expect(report.state(of: .claudeMD) == .linked)
        #expect(report.state(of: .commands) == .missing)
        #expect(report.state(of: .skills) == .wrongTarget(actual: "/elsewhere/skills"))
        #expect(report.state(of: .plugins) == .replaced(.directory))
        #expect(report.state(of: .settingsJSON) == .replaced(.file))
        #expect(report.state(of: .agents) == .sourceMissing)
        #expect(report.isDrifted)
    }

    @Test func linkWhoseSourceDisappearedIsSourceMissing() throws {
        let layout = try makeHome()
        let account = try id("work")
        try AccountProvisioner(layout: layout).provision(account)
        try FileManager.default.removeItem(at: layout.source(.claudeMD))
        #expect(AccountDriftInspector(layout: layout).inspect(account).state(of: .claudeMD) == .sourceMissing)
    }

    @Test func missingAccountDirectoryIsReportedWithoutItems() throws {
        let layout = try makeHome()
        let report = AccountDriftInspector(layout: layout).inspect(try id("ghost"))
        #expect(report.directory == .missing)
        #expect(report.items.isEmpty)
        #expect(report.isDrifted)
    }

    @Test func checkAllReportsEveryAccountDespiteDrift() throws {
        let layout = try makeHome()
        let clean = try id("clean")
        let drifted = try id("drifted")
        let absent = try id("absent")
        let provisioner = AccountProvisioner(layout: layout)
        try provisioner.provision(clean)
        try provisioner.provision(drifted)
        try FileManager.default.removeItem(at: layout.linkLocation(.settingsJSON, in: drifted))
        try Data("{}".utf8).write(to: layout.linkLocation(.settingsJSON, in: drifted))

        let check = AccountDriftInspector(layout: layout).inspectAll([drifted, absent, clean])

        #expect(check.accounts.map(\.id) == [drifted, absent, clean])
        #expect(check.excluded == [drifted, absent])
        #expect(!check.isClean)
        #expect(check.accounts[2].isDrifted == false)
        #expect(check.accounts[2].items.count == 6)
    }

    // MARK: - 재연결

    @Test func relinkMovesReplacedFileAsideAndRestoresLink() throws {
        let layout = try makeHome()
        let account = try id("work")
        try AccountProvisioner(layout: layout).provision(account)
        let settings = layout.linkLocation(.settingsJSON, in: account)
        try FileManager.default.removeItem(at: settings)
        let written = Data("{\"written\":\"by cli\"}\n".utf8)
        try written.write(to: settings)

        let fixed = Date(timeIntervalSince1970: 1_790_000_000)   // 2026-09-21T14:13:20Z
        let report = try AccountRelinker(layout: layout, now: { fixed }).relink(account)

        let aside = layout.accountDirectory(account)
            .appendingPathComponent("settings.json.cc-lane-drift-20260921T141320Z")
        #expect(report.action(for: .settingsJSON) == .movedAsideAndLinked(movedTo: aside.path))
        #expect(try Data(contentsOf: aside) == written)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: settings.path) == layout.linkTarget(.settingsJSON))
        #expect(!report.after.isDrifted)
        #expect(report.action(for: .claudeMD) == .unchanged)
    }

    @Test func relinkNeverOverwritesAnEarlierMovedAsideCopy() throws {
        let layout = try makeHome()
        let account = try id("work")
        try AccountProvisioner(layout: layout).provision(account)
        let settings = layout.linkLocation(.settingsJSON, in: account)
        let fixed = Date(timeIntervalSince1970: 1_790_000_000)
        let relinker = AccountRelinker(layout: layout, now: { fixed })

        for round in 1...2 {
            try FileManager.default.removeItem(at: settings)
            try Data("round \(round)".utf8).write(to: settings)
            try relinker.relink(account)
        }

        let directory = layout.accountDirectory(account)
        let first = directory.appendingPathComponent("settings.json.cc-lane-drift-20260921T141320Z")
        let second = directory.appendingPathComponent("settings.json.cc-lane-drift-20260921T141320Z-2")
        #expect(try Data(contentsOf: first) == Data("round 1".utf8))
        #expect(try Data(contentsOf: second) == Data("round 2".utf8))
    }

    @Test func relinkRetargetsCreatesAndReportsOnly() throws {
        let layout = try makeHome(omitting: [.agents])
        let account = try id("work")
        try AccountProvisioner(layout: layout).provision(account)
        let fm = FileManager.default
        try fm.removeItem(at: layout.linkLocation(.skills, in: account))
        try fm.createSymbolicLink(atPath: layout.linkLocation(.skills, in: account).path,
                                  withDestinationPath: "/elsewhere/skills")
        try fm.removeItem(at: layout.linkLocation(.commands, in: account))

        let report = try AccountRelinker(layout: layout).relink(account)

        #expect(report.action(for: .skills) == .retargeted(previous: "/elsewhere/skills"))
        #expect(report.action(for: .commands) == .created)
        #expect(report.action(for: .agents) == .reportedOnly(.sourceMissing))
        #expect(report.after.state(of: .skills) == .linked)
        #expect(report.after.state(of: .commands) == .linked)
        #expect(report.after.state(of: .agents) == .sourceMissing)
        // 재연결이 원본이 없는 자리에 링크를 지어내지 않았다.
        #expect(FileNode.at(layout.linkLocation(.agents, in: account)) == .absent)
        // 임시 링크가 남지 않았다.
        let leftovers = try fm.contentsOfDirectory(atPath: layout.accountDirectory(account).path)
            .filter { $0.hasPrefix(".") }
        #expect(leftovers.isEmpty)
    }

    @Test func relinkKeepsRealItemWhenSourceIsMissing() throws {
        let layout = try makeHome(omitting: [.claudeMD])
        let account = try id("work")
        try AccountProvisioner(layout: layout).provision(account)
        let own = Data("only copy".utf8)
        try own.write(to: layout.linkLocation(.claudeMD, in: account))

        let report = try AccountRelinker(layout: layout).relink(account)

        #expect(report.action(for: .claudeMD) == .reportedOnly(.sourceMissing))
        #expect(try Data(contentsOf: layout.linkLocation(.claudeMD, in: account)) == own)
    }

    @Test func relinkRefusesMissingAccountDirectory() throws {
        let layout = try makeHome()
        let account = try id("ghost")
        #expect(throws: ProvisionError.accountDirectoryMissing(path: layout.accountDirectory(account).path)) {
            try AccountRelinker(layout: layout).relink(account)
        }
        #expect(FileNode.at(layout.accountDirectory(account)) == .absent)
    }
}
