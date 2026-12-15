import Foundation
import Testing
@testable import CCLaneKit

/// `Scripts/enable-public-features.sh` — 설치 프로브가 먼저이고, 세 기능을 동의와 함께 켠 뒤 상태 세 줄이 모두
/// `켜짐` 일 때만 0 이다. 프로브는 `CC_LANE_INSTALL_PROBE`, CLI 는 `CC_LANE_CLI` 로 가짜를 끼운다 — 실제
/// 설치본·계정 홈·설정 파일에는 닿지 않는다.
@Suite(.offPool) struct EnableFeaturesScriptTests {
    private let trash = FixtureTrash()
    private static let script = packageRootDirectory().appendingPathComponent("Scripts/enable-public-features.sh")
    private static let allOn = ["auto-swap: 켜짐", "auto-lending: 켜짐", "profile-check: 켜짐"]

    private struct Rig {
        let probe: URL
        let cli: URL
        let calls: URL
        let status: URL

        /// 가짜 CLI 가 받은 인자 줄.
        var cliCalls: [String] {
            ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
    }

    private struct Outcome {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private static func write(_ text: String, to url: URL, executable: Bool = false) throws {
        try Data(text.utf8).write(to: url)
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }

    /// 프로브는 `probeExit` 로 끝나고, CLI 는 부를 때마다 인자를 기록한 뒤 `feature status` 에서 `statusLines`
    /// 를 낸다.
    private func rig(probeExit: Int32, statusLines: [String]) throws -> Rig {
        let directory = testTemporaryRoot
            .appendingPathComponent("cc-lane-enable-features-\(UUID().uuidString)", isDirectory: true)
        trash.track(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let rig = Rig(probe: directory.appendingPathComponent("probe"),
                      cli: directory.appendingPathComponent("cc-lane"),
                      calls: directory.appendingPathComponent("cli-calls"),
                      status: directory.appendingPathComponent("status"))
        try Self.write("#!/bin/bash\nexit \(probeExit)\n", to: rig.probe, executable: true)
        try Self.write(statusLines.map { $0 + "\n" }.joined(), to: rig.status)
        let cli = """
            #!/bin/bash
            printf '%s\\n' "$*" >> '\(rig.calls.path)'
            if [ "$*" = "feature status" ]; then
                cat '\(rig.status.path)'
            fi
            exit 0

            """
        try Self.write(cli, to: rig.cli, executable: true)
        return rig
    }

    private func run(_ rig: Rig) async throws -> Outcome {
        try await OffPool.run("cc-lane.test.enable-features") {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [Self.script.path]
            var environment = ProcessInfo.processInfo.environment
            environment["CC_LANE_INSTALL_PROBE"] = "'\(rig.probe.path)'"
            environment["CC_LANE_CLI"] = rig.cli.path
            process.environment = environment
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let errData = stderr.fileHandleForReading.readDataToEndOfFile()
            let outData = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return Outcome(status: process.terminationStatus,
                           stdout: String(decoding: outData, as: UTF8.self),
                           stderr: String(decoding: errData, as: UTF8.self))
        }
    }

    private static let enableCalls = [
        "feature enable auto-swap --accept-risk",
        "feature enable auto-lending --accept-risk",
        "feature enable profile-check --accept-risk",
    ]

    @Test func probeNeedingApplyStopsBeforeTheCLI() async throws {
        let rig = try rig(probeExit: 2, statusLines: Self.allOn)
        let outcome = try await run(rig)
        #expect(outcome.status == 2, "\(outcome.stderr)")
        #expect(rig.cliCalls.isEmpty, "\(rig.cliCalls)")
    }

    @Test func allThreeOnIsZero() async throws {
        let rig = try rig(probeExit: 0, statusLines: Self.allOn)
        let outcome = try await run(rig)
        #expect(outcome.status == 0, "\(outcome.stderr)")
        #expect(rig.cliCalls == Self.enableCalls + ["feature status"], "\(rig.cliCalls)")
    }

    @Test func anyFeatureOffIsOne() async throws {
        let rig = try rig(probeExit: 0,
                          statusLines: ["auto-swap: 켜짐", "auto-lending: 켜짐", "profile-check: 꺼짐(동의 필요)"])
        let outcome = try await run(rig)
        #expect(outcome.status == 1, "\(outcome.stderr)")
        #expect(outcome.stderr.contains("profile-check: 꺼짐(동의 필요)"), "\(outcome.stderr)")
    }

    @Test func runningTwiceIsZeroBothTimes() async throws {
        let rig = try rig(probeExit: 0, statusLines: Self.allOn)
        let first = try await run(rig)
        let second = try await run(rig)
        #expect(first.status == 0, "\(first.stderr)")
        #expect(second.status == 0, "\(second.stderr)")
        #expect(rig.cliCalls == (Self.enableCalls + ["feature status"]) + (Self.enableCalls + ["feature status"]),
                "\(rig.cliCalls)")
    }
}
