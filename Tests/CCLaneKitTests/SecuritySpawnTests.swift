import Testing
import Foundation
@testable import CCLaneKit

// off-executor Process 브리지 — keychain과 무관한 실 자식으로 spawn 코어를 검증한다.
@Suite(.offPool) struct SecuritySpawnTests {
    @Test func returnsExitAndStdout() async throws {
        let spawner = SecuritySpawn(executablePath: "/bin/echo")
        let result = try await spawner.run(.read, arguments: ["hello"], stdin: nil, deadline: .seconds(2))
        #expect(result.exitCode == 0)
        #expect(result.stdout == Data("hello\n".utf8))
    }

    @Test func writesStdinToChild() async throws {
        let spawner = SecuritySpawn(executablePath: "/bin/cat")
        let result = try await spawner.run(.write, arguments: [], stdin: Data("piped\n".utf8), deadline: .seconds(2))
        #expect(result.exitCode == 0)
        #expect(result.stdout == Data("piped\n".utf8))
    }

    // 자식 미기동은 securityCommandFailed(exitCode: -1)로 라우팅된다.
    @Test func missingExecutableFailsClosed() async {
        let spawner = SecuritySpawn(executablePath: "/nonexistent/bin/nope")
        do {
            _ = try await spawner.run(.read, arguments: [], stdin: nil, deadline: .seconds(2))
            Issue.record("실행 실패에서 throw가 기대됨")
        } catch let error as KeychainError {
            guard case .securityCommandFailed(_, let code, _) = error else {
                Issue.record("securityCommandFailed 기대, 실제 \(error)"); return
            }
            #expect(code == -1)
        } catch {
            Issue.record("예상치 못한 에러 타입")
        }
    }

    // 데드라인 만료 시 매달린 자식을 SIGTERM→SIGKILL로 회수하고 timedOut을 던진다.
    @Test func timeoutRecoversHungChild() async {
        let spawner = SecuritySpawn(grace: .milliseconds(100), executablePath: "/bin/sleep")
        let start = Date()
        do {
            _ = try await spawner.run(.read, arguments: ["30"], stdin: nil, deadline: .milliseconds(300))
            Issue.record("타임아웃 throw가 기대됨")
        } catch let error as KeychainError {
            guard case .timedOut(let op, _) = error else {
                Issue.record("timedOut 기대, 실제 \(error)"); return
            }
            #expect(op == .read)
        } catch {
            Issue.record("예상치 못한 에러 타입")
        }
        // 무한 대기가 아니라 데드라인+grace 안에 회수됨.
        #expect(Date().timeIntervalSince(start) < 3.0)
    }
}
