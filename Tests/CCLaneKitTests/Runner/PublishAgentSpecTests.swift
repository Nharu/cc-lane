import Testing
import Foundation
@testable import CCLaneKit

/// LaunchAgent plist 의 렌더링과 다시 읽기.
@Suite struct PublishAgentSpecTests {
    private static let token = String(repeating: "e", count: 32)

    private func spec(programPath: String = "/opt/cc lane/libexec/cc-lane", xdgConfigHome: String? = "/cfg",
                      xdgStateHome: String? = "/state", interval: Int64 = 60) -> PublishAgentSpec {
        PublishAgentSpec(programPath: programPath, home: "/Users/fixture", xdgConfigHome: xdgConfigHome,
                         xdgStateHome: xdgStateHome, token: Self.token, interval: interval,
                         logPath: "/state/cc-lane/log/usage-publisher.log")
    }

    private func root(_ spec: PublishAgentSpec) throws -> [String: Any] {
        let object = try PropertyListSerialization.propertyList(from: spec.render(), options: [], format: nil)
        return try #require(object as? [String: Any])
    }

    @Test func roundTripsToTheSameValue() {
        let original = spec()
        #expect(PublishAgentSpec.parse(original.render()) == .ours(original))
        let bare = spec(xdgConfigHome: nil, xdgStateHome: nil)
        #expect(PublishAgentSpec.parse(bare.render()) == .ours(bare))
    }

    @Test func rendersExactlyTheEightKeys() throws {
        let keys = Set(try root(spec()).keys)
        #expect(keys == ["Label", "ProgramArguments", "EnvironmentVariables", "RunAtLoad", "StartInterval",
                         "StandardOutPath", "StandardErrorPath", "Umask"])
    }

    @Test func rendersTheAgreedValues() throws {
        let root = try root(spec())
        #expect(root["Label"] as? String == "cc-lane.usage-publisher")
        #expect(root["RunAtLoad"] as? Bool == true)
        #expect((root["StartInterval"] as? NSNumber)?.int64Value == 60)
        #expect((root["Umask"] as? NSNumber)?.int64Value == 63)
        #expect(root["StandardOutPath"] as? String == "/state/cc-lane/log/usage-publisher.log")
        #expect(root["StandardErrorPath"] as? String == "/state/cc-lane/log/usage-publisher.log")
        #expect(PublishAgentSpec.plistFileName == "cc-lane.usage-publisher.plist")
    }

    @Test func startIntervalIsTheInjectedValue() throws {
        #expect((try root(spec(interval: 60))["StartInterval"] as? NSNumber)?.int64Value == 60)
        #expect((try root(spec(interval: 120))["StartInterval"] as? NSNumber)?.int64Value == 120)
    }

    @Test func pathWithSpacesIsOneElement() throws {
        let arguments = try #require(try root(spec())["ProgramArguments"] as? [String])
        #expect(arguments == ["/opt/cc lane/libexec/cc-lane", "publish-agent", "run"])
    }

    @Test func environmentAlwaysCarriesHomeAndTokenAndOnlyNonEmptyXDG() throws {
        let full = try #require(try root(spec())["EnvironmentVariables"] as? [String: String])
        #expect(full == ["HOME": "/Users/fixture", "XDG_CONFIG_HOME": "/cfg", "XDG_STATE_HOME": "/state",
                         PublishAgentSpec.tokenEnvironmentKey: Self.token])
        let empty = try #require(try root(spec(xdgConfigHome: "", xdgStateHome: ""))["EnvironmentVariables"]
            as? [String: String])
        #expect(empty == ["HOME": "/Users/fixture", PublishAgentSpec.tokenEnvironmentKey: Self.token])
        let absent = try #require(try root(spec(xdgConfigHome: nil, xdgStateHome: nil))["EnvironmentVariables"]
            as? [String: String])
        #expect(absent == empty)
    }

    @Test func parseReturnsTokenIntervalAndEnvironment() throws {
        guard case .ours(let parsed) = PublishAgentSpec.parse(spec(interval: 120).render()) else {
            Issue.record("우리 plist 로 읽히지 않음")
            return
        }
        #expect(parsed.token == Self.token)
        #expect(parsed.interval == 120)
        #expect(parsed.home == "/Users/fixture")
        #expect(parsed.xdgStateHome == "/state")
        #expect(parsed.xdgConfigHome == "/cfg")
    }

    @Test func foreignLabelIsForeign() throws {
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["Label": "com.example.other", "ProgramArguments": ["/bin/true"]],
            format: .xml, options: 0)
        #expect(PublishAgentSpec.parse(data) == .foreign)
        let array = try PropertyListSerialization.data(fromPropertyList: ["x"], format: .xml, options: 0)
        #expect(PublishAgentSpec.parse(array) == .foreign)
    }

    @Test func garbageAndBrokenOursAreUnparseable() throws {
        #expect(PublishAgentSpec.parse(Data("not a plist <<<".utf8)) == .unparseable)
        let broken = try PropertyListSerialization.data(
            fromPropertyList: ["Label": PublishAgentSpec.label, "ProgramArguments": ["/x"]], format: .xml, options: 0)
        #expect(PublishAgentSpec.parse(broken) == .unparseable)
    }
}
