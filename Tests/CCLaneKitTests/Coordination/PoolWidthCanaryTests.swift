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

    /// `Bundle(for:)`가 이 테스트 번들을 가리키게 하는 닻.
    private final class BundleAnchor {}

    /// 자식 실행 파일의 위치. `swift build --build-tests`는 실행 타깃을 테스트 번들
    /// (`…/CCLaneKitTests.xctest`)과 같은 산출물 디렉터리에 만든다.
    private static func probeExecutable() -> URL {
        Bundle(for: BundleAnchor.self).bundleURL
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

    /// `CC_LANE_POOL_WIDTH width=<peak> threads=<n> cores=<n> strict=<0|1>` 한 줄을 읽는다.
    /// 필드가 빠졌거나 정수가 아니면 nil이다.
    private static func parse(_ line: Substring) -> (width: Int, strict: Int)? {
        let parts = line.split(separator: " ")
        guard parts.first == "CC_LANE_POOL_WIDTH" else { return nil }
        var fields: [Substring: Int] = [:]
        for part in parts.dropFirst() {
            guard let eq = part.firstIndex(of: "="),
                  let value = Int(part[part.index(after: eq)...]) else { return nil }
            fields[part[..<eq]] = value
        }
        guard let width = fields["width"], fields["threads"] != nil, fields["cores"] != nil,
              let strict = fields["strict"], strict == 0 || strict == 1 else { return nil }
        return (width, strict)
    }

    /// **테스트는 판정하지 않는다.** 프로브 건전성만 단언하고 3조건 비교는 워크플로가 한다 —
    /// 판정을 여기 넣으면 빨간불이 "데드라인 회귀"인지 "카나리 붕괴"인지 구별되지 않는다.
    ///
    /// 출력은 기계 판독 1줄이다. `cores`는 로그 전용이며 판정에 쓰지 않는다 — 폭을 1로 좁힌
    /// 실행에서도 코어 수는 그대로 보고되므로 폭의 대리값이 될 수 없다.
    ///
    /// 자식이 줄을 내지 못한 경우에는 줄을 찍지 않는다. 워크플로는 줄의 부재를 카나리 붕괴로
    /// 읽으므로, 여기서 번들 안 측정으로 되돌아가면 그 붕괴가 가려진다.
    @Test func poolWidthProbeEmitsMachineReadableLine() async {
        let executable = Self.probeExecutable()
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            Issue.record("자식 프로브 실행 파일을 찾지 못했다: \(executable.path)"); return
        }
        let run: (status: Int32, output: String)
        do {
            run = try await OffPool.run("cc-lane.test.pool-width-probe") { try Self.runProbe(executable) }
        } catch {
            Issue.record("자식 프로브를 기동하지 못했다: \(error)"); return
        }
        guard run.status == 0 else {
            Issue.record("자식 프로브가 비정상 종료했다 (exit \(run.status)): \(run.output)"); return
        }
        let lines = run.output.split(separator: "\n").filter { $0.hasPrefix("CC_LANE_POOL_WIDTH ") }
        guard lines.count == 1, let line = lines.first, let parsed = Self.parse(line) else {
            Issue.record("자식 프로브의 폭 줄이 정확히 한 줄로 파싱되지 않았다: \(run.output)"); return
        }
        let strict = ProcessInfo.processInfo.environment["LIBDISPATCH_COOPERATIVE_POOL_STRICT"] == "1" ? 1 : 0
        guard parsed.strict == strict else {
            Issue.record("자식의 strict=\(parsed.strict)가 부모 환경의 strict=\(strict)와 다르다 — 환경이 상속되지 않았다")
            return
        }
        let peak = parsed.width
        #expect(peak >= 1, "프로브가 동시 진입을 한 건도 관측하지 못했다")
        guard peak >= 1 else { return }
        print(line)
    }
}
