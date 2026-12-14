import Foundation
import os
import Testing
@testable import CCLaneKit

/// 설치된 Claude Code 의 승인 계약 정적 검사 — 다섯 판정, 근접 조건, 기억 열쇠, 버전 성분.
@Suite(.offPool) struct AccountMoveContractProbeTests {
    private let trash = FixtureTrash()
    private static let machHeader: [UInt8] = [0xcf, 0xfa, 0xed, 0xfe]
    private static let assembly = #"approvedAccountMoves?.[`login:${a.accountUuid}:${a.organizationUuid??""}>`]"#

    private static func binary(_ parts: String..., header: [UInt8] = machHeader) -> Data {
        var data = Data(header)
        for part in parts {
            data.append(Data(repeating: 0x2e, count: 64))
            data.append(Data(part.utf8))
        }
        data.append(Data(repeating: 0x2e, count: 64))
        return data
    }

    private static func padding(_ count: Int) -> String { String(repeating: "x", count: count) }

    // MARK: - 판정

    @Test func fiveVerdicts() {
        #expect(AccountMoveContractProbe.classify(Self.binary("sessionOwnerHold", Self.assembly)) == .intact)
        #expect(AccountMoveContractProbe.classify(Self.binary("sessionOwnerHold", "approvedAccountMoves?.[x]"))
            == .broken)
        #expect(AccountMoveContractProbe.classify(Self.binary("sessionOwnerHold")) == .broken)
        #expect(AccountMoveContractProbe.classify(Self.binary("sessionOwnerHold", "approvedAccountMoves"))
            == .undetermined)
        #expect(AccountMoveContractProbe.classify(Self.binary(Self.assembly)) == .holdAbsent)
        #expect(AccountMoveContractProbe.classify(Self.binary("sessionOwnerHold", Self.assembly, header: [0, 1, 2, 3]))
            == .unreadable)
        #expect(AccountMoveContractProbe.classify(Data()) == .unreadable)
    }

    @Test func eitherHoldMarkerMeansTheHoldExists() {
        #expect(AccountMoveContractProbe.classify(Self.binary("tengu_serene_hammock", Self.assembly)) == .intact)
        #expect(AccountMoveContractProbe.classify(Self.binary("sessionOwnerHold", Self.assembly)) == .intact)
        #expect(AccountMoveContractProbe.classify(Self.binary("tengu_serene_hammock")) == .broken)
    }

    /// 읽기 자리 표지가 없는 형태는 승인 이름이 남아 있으면 판정할 수 없고, 사라졌으면 깨졌다.
    @Test func withoutTheReadSiteTheNameDecides() {
        for hold in ["sessionOwnerHold", "tengu_serene_hammock"] {
            #expect(AccountMoveContractProbe.classify(Self.binary(hold, "approvedAccountMoves")) == .undetermined,
                    "\(hold)")
            #expect(AccountMoveContractProbe.classify(Self.binary(hold, "accountUuid", "organizationUuid")) == .broken,
                    "\(hold)")
        }
        // 이름만 남고 창 기전이 없으면 창 기전 판정이 앞선다.
        #expect(AccountMoveContractProbe.classify(Self.binary("approvedAccountMoves")) == .holdAbsent)
        // 읽기 자리 표지가 있으면 이름만으로 판정하지 않는다.
        #expect(AccountMoveContractProbe.classify(Self.binary("sessionOwnerHold", "approvedAccountMoves?.[k]"))
            == .broken)
    }

    @Test func everyMachMagicIsReadable() {
        for magic in AccountMoveContractProbe.machMagics {
            #expect(AccountMoveContractProbe.classify(Self.binary("sessionOwnerHold", Self.assembly, header: magic))
                == .intact, "\(magic)")
        }
    }

    /// 스크립트 래퍼는 Mach-O 가 아니다.
    @Test func scriptWrapperIsUnreadable() {
        let script = Data("#!/bin/sh\nexec node cli.js sessionOwnerHold \(Self.assembly)\n".utf8)
        #expect(AccountMoveContractProbe.classify(script) == .unreadable)
    }

    /// 두 조각이 표지에서 256 바이트 밖이면 조립으로 보지 않는다. 조각이 표지 앞에 있어도 창 안이면 된다.
    @Test func piecesMustBeNearTheMarker() {
        let far = "approvedAccountMoves?.[" + Self.padding(300) + #".accountUuid}:${x.organizationUuid??""}"#
        #expect(AccountMoveContractProbe.classify(Self.binary("sessionOwnerHold", far)) == .broken)

        let before = #".accountUuid}:${x.organizationUuid??""}"# + Self.padding(100) + "approvedAccountMoves?.[k]"
        #expect(AccountMoveContractProbe.classify(Self.binary("sessionOwnerHold", before)) == .intact)

        let split = ".accountUuid}:${" + Self.padding(400) + "approvedAccountMoves?.[" + Self.padding(10)
            + #".organizationUuid??""}"#
        #expect(AccountMoveContractProbe.classify(Self.binary("sessionOwnerHold", split)) == .broken)

        // 첫 출현은 조각이 멀고 둘째 출현이 조립이면 있다.
        let second = "approvedAccountMoves?.[" + Self.padding(600) + Self.assembly
        #expect(AccountMoveContractProbe.classify(Self.binary("sessionOwnerHold", second)) == .intact)
    }

    // MARK: - 실행 파일 결정과 기억

    /// 경로 하나짜리 가짜 파일 시스템. 읽기 횟수를 센다.
    private final class FakeDisk: Sendable {
        struct File {
            var bytes: Data?
            var identity: AccountMoveContractFileSystem.Identity?
        }

        private let state: OSAllocatedUnfairLock<(files: [String: File], links: [String: String], reads: Int)>

        init(files: [String: File] = [:], links: [String: String] = [:]) {
            state = OSAllocatedUnfairLock(initialState: (files, links, 0))
        }

        var reads: Int { state.withLock { $0.reads } }

        func set(_ path: String, _ file: File?) { state.withLock { $0.files[path] = file } }

        var fileSystem: AccountMoveContractFileSystem {
            AccountMoveContractFileSystem(
                isExecutableFile: { path in
                    self.state.withLock { s in s.files[s.links[path] ?? path] != nil }
                },
                resolve: { path in self.state.withLock { $0.links[path] ?? path } },
                identity: { path in self.state.withLock { $0.files[path]?.identity } },
                read: { path in
                    self.state.withLock { s in
                        s.reads += 1
                        return s.files[path]?.bytes
                    }
                })
        }
    }

    private static let home = "/home/u"
    private static let real = "/home/u/.local/share/claude/versions/2.1.7"
    private static let link = "/home/u/.local/bin/claude"

    private static func file(_ bytes: Data?, size: Int64 = 10, modified: Double = 1) -> FakeDisk.File {
        FakeDisk.File(bytes: bytes, identity: .init(size: size, modified: modified))
    }

    @Test func resolvesTheFirstCandidateAndNamesItsVersion() {
        let disk = FakeDisk(files: [Self.real: Self.file(Self.binary("sessionOwnerHold", Self.assembly)),
                                    "/opt/homebrew/bin/claude": Self.file(Self.binary(Self.assembly))],
                            links: [Self.link: Self.real])
        let probe = AccountMoveContractProbe(fileSystem: disk.fileSystem)
        #expect(probe.check(home: Self.home)
            == AccountMoveContractCheck(verdict: .intact, version: "2.1.7", isFirstSight: true))
    }

    @Test func sameIdentityIsNotScannedAgain() {
        let disk = FakeDisk(files: [Self.real: Self.file(Self.binary("sessionOwnerHold"))], links: [Self.link: Self.real])
        let probe = AccountMoveContractProbe(fileSystem: disk.fileSystem)

        #expect(probe.check(home: Self.home) == .init(verdict: .broken, version: "2.1.7", isFirstSight: true))
        #expect(probe.check(home: Self.home) == .init(verdict: .broken, version: "2.1.7", isFirstSight: false))
        #expect(disk.reads == 1)

        // 수정 시각이 바뀌면 다시 훑는다.
        disk.set(Self.real, Self.file(Self.binary("sessionOwnerHold", Self.assembly), modified: 2))
        #expect(probe.check(home: Self.home) == .init(verdict: .intact, version: "2.1.7", isFirstSight: true))
        #expect(disk.reads == 2)
    }

    /// 판정할 수 없는 판정도 파일 열쇠로 기억해 다시 훑지 않는다.
    @Test func undeterminedIsRememberedByFileKey() {
        let disk = FakeDisk(files: [Self.real: Self.file(Self.binary("sessionOwnerHold", "approvedAccountMoves"))],
                            links: [Self.link: Self.real])
        let probe = AccountMoveContractProbe(fileSystem: disk.fileSystem)

        #expect(probe.check(home: Self.home) == .init(verdict: .undetermined, version: "2.1.7", isFirstSight: true))
        #expect(probe.check(home: Self.home) == .init(verdict: .undetermined, version: "2.1.7", isFirstSight: false))
        #expect(disk.reads == 1)
    }

    @Test func missingBinaryIsRememberedUnderTheNoneKey() {
        let disk = FakeDisk()
        let probe = AccountMoveContractProbe(fileSystem: disk.fileSystem)
        #expect(probe.check(home: Self.home) == .init(verdict: .unreadable, version: "unknown", isFirstSight: true))
        #expect(probe.check(home: Self.home) == .init(verdict: .unreadable, version: "unknown", isFirstSight: false))
        #expect(disk.reads == 0)
    }

    /// 읽지 못한 판정은 실제 경로 열쇠라 크기·시각이 바뀌어도 처음 본 것이 아니다.
    @Test func unreadableIsRememberedByPath() {
        let wrapper = "/usr/local/bin/claude"
        let disk = FakeDisk(files: [wrapper: Self.file(Data("#!/bin/sh\n".utf8))])
        let probe = AccountMoveContractProbe(fileSystem: disk.fileSystem)
        #expect(probe.check(home: Self.home) == .init(verdict: .unreadable, version: "unknown", isFirstSight: true))
        disk.set(wrapper, Self.file(Data("#!/bin/sh\n# v2\n".utf8), size: 20, modified: 5))
        #expect(probe.check(home: Self.home) == .init(verdict: .unreadable, version: "unknown", isFirstSight: false))

        disk.set(wrapper, FakeDisk.File(bytes: nil, identity: .init(size: 1, modified: 9)))
        #expect(probe.check(home: Self.home).verdict == .unreadable)
    }

    @Test func versionComponent() {
        #expect(AccountMoveContractProbe.version(ofResolvedPath: "/a/versions/2.0.1") == "2.0.1")
        #expect(AccountMoveContractProbe.version(ofResolvedPath: "/a/versions/1.9/claude") == "1.9")
        #expect(AccountMoveContractProbe.version(ofResolvedPath: "/opt/homebrew/bin/claude") == "unknown")
        #expect(AccountMoveContractProbe.version(ofResolvedPath: "/a/versions") == "unknown")
    }

    /// 운영 파일 시스템은 실제 파일을 매핑해 읽고 링크를 푼다.
    @Test func systemFileSystemReadsRealFiles() throws {
        let root = trash.track(
            testTemporaryRoot.appendingPathComponent("cc-lane-contract-\(UUID().uuidString)", isDirectory: true))
        let target = root.appendingPathComponent("versions").appendingPathComponent("3.0.0")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.binary("sessionOwnerHold", Self.assembly).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        let bin = root.appendingPathComponent(".local").appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("claude"), withDestinationURL: target)

        let check = AccountMoveContractProbe().check(home: root.path)
        #expect(check == .init(verdict: .intact, version: "3.0.0", isFirstSight: true))
    }
}
