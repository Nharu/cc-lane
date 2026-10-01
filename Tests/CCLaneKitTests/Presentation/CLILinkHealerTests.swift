import Testing
import Foundation
@testable import CCLaneKit

// 링크 치유의 픽스처 시험. 치유기 소스는 `AppPresentation` 심볼릭 링크로 앱 타깃과 같은 파일을 이
// 모듈에 컴파일한다. 번들과 링크는 모두 임시 디렉터리 안의 주입한 URL 이다.
@Suite struct CLILinkHealerTests {
    private struct Fixture {
        let root: URL
        let bundle: URL
        let link: URL
        var target: String { bundle.path + "/Contents/MacOS/cc-lane" }

        func healer() -> CLILinkHealer { CLILinkHealer(bundleURL: bundle, linkURL: link) }
        func readLink() -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) }
    }

    /// `bundleName` 아래에 실행 가능한(또는 아닌) `Contents/MacOS/cc-lane` 을 둔 번들을 만든다.
    private func makeFixture(bundleName: String = "cc-lane.app", executable: Bool = true) throws -> Fixture {
        let root = try presentationTemporaryDirectory()
        let bundle = root.appendingPathComponent(bundleName, isDirectory: true)
        let macOS = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let cli = macOS.appendingPathComponent("cc-lane")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644],
                                              ofItemAtPath: cli.path)
        return Fixture(root: root, bundle: bundle,
                       link: root.appendingPathComponent("home/.local/bin/cc-lane"))
    }

    private func makeLinkDirectory(_ fixture: Fixture) throws {
        try FileManager.default.createDirectory(at: fixture.link.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
    }

    private func entries(_ directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    @Test func missingLinkAndParentAreCreated() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(f.healer().heal() == .healed)
        #expect(f.readLink() == f.target)
    }

    @Test func correctLinkIsLeftAlone() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try makeLinkDirectory(f)
        try FileManager.default.createSymbolicLink(atPath: f.link.path, withDestinationPath: f.target)
        let before = try FileManager.default.attributesOfItem(atPath: f.link.path)[.systemFileNumber] as? Int
        #expect(f.healer().heal() == .alreadyCorrect)
        let after = try FileManager.default.attributesOfItem(atPath: f.link.path)[.systemFileNumber] as? Int
        #expect(before == after)
        #expect(f.readLink() == f.target)
    }

    @Test func linkToAnotherFileIsReplaced() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try makeLinkDirectory(f)
        let other = f.root.appendingPathComponent("other")
        try Data("x".utf8).write(to: other)
        try FileManager.default.createSymbolicLink(atPath: f.link.path, withDestinationPath: other.path)
        #expect(f.healer().heal() == .healed)
        #expect(f.readLink() == f.target)
    }

    /// 같은 파일을 가리켜도 텍스트가 다르면 틀린 링크다 — 셸 쪽 프로브가 텍스트를 바이트 단위로 비교한다.
    @Test func relativeLinkToSameFileIsReplaced() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try makeLinkDirectory(f)
        try FileManager.default.createSymbolicLink(
            atPath: f.link.path, withDestinationPath: "../../../cc-lane.app/Contents/MacOS/cc-lane")
        #expect(FileManager.default.isExecutableFile(atPath: f.link.path))
        #expect(f.healer().heal() == .healed)
        #expect(f.readLink() == f.target)
    }

    @Test func danglingLinkIsReplaced() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try makeLinkDirectory(f)
        try FileManager.default.createSymbolicLink(atPath: f.link.path,
                                                   withDestinationPath: f.root.appendingPathComponent("gone").path)
        #expect(f.healer().heal() == .healed)
        #expect(f.readLink() == f.target)
    }

    /// 디렉터리를 가리키는 링크는 따라 들어가지 않고 링크 자체가 바뀐다.
    @Test func linkToDirectoryIsReplacedWithoutEnteringIt() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try makeLinkDirectory(f)
        let directory = f.root.appendingPathComponent("dir", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: f.link.path, withDestinationPath: directory.path)
        #expect(f.healer().heal() == .healed)
        #expect(f.readLink() == f.target)
        #expect(try entries(directory).isEmpty)
        #expect(try entries(f.link.deletingLastPathComponent()) == ["cc-lane"])
    }

    @Test func regularFileIsBlocked() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try makeLinkDirectory(f)
        try Data("mine".utf8).write(to: f.link)
        #expect(f.healer().heal() == .blocked)
        #expect(try Data(contentsOf: f.link) == Data("mine".utf8))
        #expect(f.readLink() == nil)
    }

    @Test func directoryIsBlocked() throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try FileManager.default.createDirectory(at: f.link, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: f.link.appendingPathComponent("inside"))
        #expect(f.healer().heal() == .blocked)
        #expect(try entries(f.link) == ["inside"])
    }

    @Test func nonExecutableTargetIsMissing() throws {
        let f = try makeFixture(executable: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(f.healer().heal() == .targetMissing)
        #expect(!FileManager.default.fileExists(atPath: f.link.deletingLastPathComponent().path))
    }

    /// `.build` 아래의 개발 빌드는 다음 빌드가 지우는 자리이므로 링크를 그쪽으로 돌리지 않는다.
    @Test func bundleUnderBuildDirectoryIsNotApplicable() throws {
        let f = try makeFixture(bundleName: ".build/app/CC Lane.app")
        defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(f.healer().heal() == .notApplicable)
        #expect(!FileManager.default.fileExists(atPath: f.link.deletingLastPathComponent().path))
    }

    @Test func nonAppBundleIsNotApplicable() throws {
        let f = try makeFixture(bundleName: "release")
        defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(f.healer().heal() == .notApplicable)
        #expect(!FileManager.default.fileExists(atPath: f.link.deletingLastPathComponent().path))
    }
}
