import Testing
import Foundation
import CCLaneKit

/// 협력 스레드풀의 **유효 폭**을 재는 카나리.
///
/// 폭을 좁히는 환경변수가 무력화되면 그 변수에 기대는 게이트가 조용히 무의미해진다 — 게이트는
/// 계속 초록인데 재려던 조건이 사라진다. 이 프로브가 그 무력화를 관측 가능하게 만든다.
///
/// 측정 자체는 자식 프로세스 `PoolWidthProbe`가 한다. 폭 1에서 동시 진입이 없음을 보이려면 바디
/// 24개 × 120ms를 협력 풀에서 차례로 치러야 하는데, 그 독점을 이 번들 안에서 치르면 같은 번들의
/// 유일한 협력 워커를 약 2.9초 붙잡아 무관한 벽시계 단언이 함께 굶는다. 자식은 환경변수를
/// 그대로 물려받으므로 재는 조건은 같고, 이 테스트는 자식의 출력 줄을 그대로 중계한다.
@Suite struct PoolWidthCanaryTests {

    /// 자식 실행 파일의 위치. 이 번들 이미지(`…/CCLaneKitTests.xctest/Contents/MacOS/CCLaneKitTests`)에서
    /// 번들 밖 산출물 디렉터리로 올라간다 — `swift build --build-tests`가 실행 타깃을 같은 디렉터리에 만든다.
    private static func probeExecutable() -> URL? {
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let image = info.dli_fname else { return nil }
        return URL(fileURLWithPath: String(cString: image))
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("PoolWidthProbe")
    }

    /// 기동·출력 수집·회수를 한 전용 스레드에서 끝낸다. `environment`를 비워 두어 부모의 환경을
    /// 그대로 물려준다.
    private static func runProbe(_ executable: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = executable
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// **테스트는 판정하지 않는다.** 프로브 건전성만 단언하고 3조건 비교는 워크플로가 한다 —
    /// 판정을 여기 넣으면 빨간불이 "데드라인 회귀"인지 "카나리 붕괴"인지 구별되지 않는다.
    ///
    /// 출력은 기계 판독 1줄이다. `cores`는 로그 전용이며 판정에 쓰지 않는다 — 폭을 1로 좁힌
    /// 실행에서도 코어 수는 그대로 보고되므로 폭의 대리값이 될 수 없다.
    @Test func poolWidthProbeEmitsMachineReadableLine() async throws {
        let executable = try #require(Self.probeExecutable(), "테스트 번들 이미지 경로를 해소하지 못했다")
        let (status, output) = try await OffPool.run("cc-lane.test.pool-width-probe") {
            try Self.runProbe(executable)
        }
        let line = output.split(separator: "\n").first { $0.hasPrefix("CC_LANE_POOL_WIDTH ") }
        let relayed = try #require(line, "자식 프로브가 폭 줄을 내지 않았다 (exit \(status)): \(output)")
        print(relayed)
        #expect(status == 0, "자식 프로브가 비정상 종료했다 (exit \(status))")
        let peak = relayed.split(separator: " ")
            .first { $0.hasPrefix("width=") }
            .flatMap { Int($0.dropFirst("width=".count)) } ?? 0
        #expect(peak >= 1, "프로브가 동시 진입을 한 건도 관측하지 못했다")
    }
}
