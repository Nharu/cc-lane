import Testing
import Foundation
@testable import CCLaneKit

// `Scripts/check-app-ownership.sh` 를 픽스처 소스 트리에 돌려 종료 코드를 확인한다.
// 스크립트가 공허하게 통과하지 않는다는 것 — 위반 트리에서 실제로 실패한다는 것 — 을 여기서 잰다.
// 스크립트는 실행마다 수백 번 fork 하므로 스위트를 직렬로 돌려, 같은 실행의 벽시계 테스트와
// CPU 를 다투는 스크립트가 한 번에 하나를 넘지 않게 한다.
@Suite(.serialized) struct AppOwnershipScriptTests {
    private static let script = packageRootDirectory()
        .appendingPathComponent("Scripts/check-app-ownership.sh")

    private static let delegate = """
    import AppKit
    @MainActor
    final class AppDelegate: NSObject, NSApplicationDelegate {
        let engineState = EngineState(notifications: NotificationGate(authorizer: A()))
        private var tickTimer: DispatchSourceTimer?
        func start() {
            let timer = DispatchSource.makeTimerSource(queue: q)
            tickTimer = timer
        }
        func assembleLane() throws {
            let queue = InteractiveNoticeQueue { drain() }
            let core = try InteractiveLaneCore.production(env: e, usage: u, keychainPath: k, audit: a)
            let runtime = try InteractiveLaneRuntime(core: core, inventory: i, notices: queue)
        }
    }
    """

    private static let app = """
    import SwiftUI
    @main
    struct CCLaneApp: App {
        @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
        var body: some Scene {
            MenuBarExtra { MenuContentView(state: delegate.engineState) } label: { Text("x") }
                .menuBarExtraStyle(.window)
        }
    }
    """

    private static let menu = """
    import SwiftUI
    struct MenuContentView: View {
        let state: EngineState
        @State private var expanded = false
        var body: some View { Text(state.menuBarTitle) }
    }
    """

    private struct Outcome {
        let status: Int32
        let stderr: String
    }

    private func run(files: [String: String]) async throws -> Outcome {
        let root = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Sources/CCLaneApp", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        for (name, text) in files {
            try Data(text.utf8).write(to: app.appendingPathComponent(name))
        }
        return try await run(root: root)
    }

    /// 실행·stderr 배출·종료 대기를 전용 `Thread` 로 옮긴다. 스크립트가 끝날 때까지 멈추는 이 대기가
    /// 협력 워커 위에서 돌면 풀이 그만큼 좁아지고, 같은 실행의 무관한 벽시계 테스트가 굶어 빨개진다.
    private func run(root: URL) async throws -> Outcome {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Outcome, any Error>) in
            let thread = Thread {
                let outcome: Swift.Result<Outcome, any Error>
                do {
                    outcome = .success(try Self.runBlocking(root: root))
                } catch {
                    outcome = .failure(error)
                }
                continuation.resume(with: outcome)
            }
            thread.name = "cc-lane.test.app-ownership-script"
            thread.stackSize = 512 * 1024
            thread.start()
        }
    }

    /// 스크립트가 끝날 때까지 동기 blocking 하므로 **협력 스레드풀의 워커에서 부르지 않는다.**
    /// 테스트 본문은 `run(root:)` 를 쓴다.
    private static func runBlocking(root: URL) throws -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [Self.script.path, root.path]
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let data = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Outcome(status: process.terminationStatus, stderr: String(decoding: data, as: UTF8.self))
    }

    private var goodTree: [String: String] {
        ["AppDelegate.swift": Self.delegate, "CCLaneApp.swift": Self.app, "MenuContentView.swift": Self.menu]
    }

    @Test func conformingTreePasses() async throws {
        let outcome = try await run(files: goodTree)
        #expect(outcome.status == 0, "\(outcome.stderr)")
    }

    @Test func repositoryAppSourcesPass() async throws {
        let outcome = try await run(root: packageRootDirectory())
        #expect(outcome.status == 0, "\(outcome.stderr)")
    }

    /// 메뉴 콘텐츠가 타이머를 만드는 형태 — 메뉴가 닫히면 틱이 멈추는 바로 그 결함.
    @Test func timerConstructedOutsideTheDelegateFails() async throws {
        var files = goodTree
        files["MenuContentView.swift"] = Self.menu.replacingOccurrences(
            of: "@State private var expanded = false",
            with: "let t = DispatchSource.makeTimerSource(queue: .main)")
        let outcome = try await run(files: files)
        #expect(outcome.status == 1)
        #expect(outcome.stderr.contains("MenuContentView.swift"))
    }

    /// 차용 컨트롤러와 조정자의 팩토리도 델리게이트 밖에서 부르면 실패한다.
    @Test func borrowFactoriesCalledOutsideTheDelegateFail() async throws {
        for call in ["let b = BorrowController.production(env: e)",
                     "let c = MutationCoordinator.production(env: e)"] {
            var files = goodTree
            files["MenuContentView.swift"] = Self.menu.replacingOccurrences(
                of: "@State private var expanded = false", with: call)
            let outcome = try await run(files: files)
            #expect(outcome.status == 1, "\(call)")
            #expect(outcome.stderr.contains("MenuContentView.swift"), "\(call)")
        }
    }

    /// 레인 핵심·런타임·알림 큐와 레인 잠금도 델리게이트 밖에서 만들면 실패한다. 상태 선언이 큐를 붙들어도
    /// 실패한다.
    @Test func laneTypesConstructedOutsideTheDelegateFail() async throws {
        for call in ["let c = try InteractiveLaneCore.production(env: e)",
                     "let r = try InteractiveLaneRuntime(core: c)",
                     "let q = InteractiveNoticeQueue { drain() }",
                     "let l = try LaneLock(vaultDirectory: v)",
                     "@State private var q: InteractiveNoticeQueue"] {
            var files = goodTree
            files["MenuContentView.swift"] = Self.menu.replacingOccurrences(
                of: "@State private var expanded = false", with: call)
            let outcome = try await run(files: files)
            #expect(outcome.status == 1, "\(call)")
            #expect(outcome.stderr.contains("MenuContentView.swift"), "\(call)")
        }
    }

    /// 등록 흐름은 로그인 자식 프로세스를 쥐므로 델리게이트만 만든다. 델리게이트 밖의 생성과 상태 선언의
    /// 보유는 실패하고, 델리게이트 파일 안의 생성은 통과한다.
    @Test func registrationFlowIsOwnedByTheDelegate() async throws {
        for call in ["let f = AccountRegistrationFlow(lifecycle: l, queue: q)",
                     "@State private var flow = AccountRegistrationFlow(lifecycle: l)",
                     "@State private var flow: AccountRegistrationFlow?"] {
            var files = goodTree
            files["MenuContentView.swift"] = Self.menu.replacingOccurrences(
                of: "@State private var expanded = false", with: call)
            let outcome = try await run(files: files)
            #expect(outcome.status == 1, "\(call)")
            #expect(outcome.stderr.contains("MenuContentView.swift"), "\(call)")
        }
        var files = goodTree
        files["AppDelegate.swift"] = Self.delegate.replacingOccurrences(
            of: "private var tickTimer: DispatchSourceTimer?",
            with: "private var tickTimer: DispatchSourceTimer?\n"
                + "    let registrationFlow = AccountRegistrationFlow(lifecycle: l, queue: q)")
        files["MenuContentView.swift"] = Self.menu.replacingOccurrences(
            of: "@State private var expanded = false", with: "let flow: AccountRegistrationFlow")
        let outcome = try await run(files: files)
        #expect(outcome.status == 0, "\(outcome.stderr)")
    }

    /// 이름에 `LaneLock` 을 품은 다른 호출은 생성이 아니다.
    @Test func laneLockMatchesOnAWordBoundary() async throws {
        var files = goodTree
        files["MenuContentView.swift"] = Self.menu.replacingOccurrences(
            of: "@State private var expanded = false", with: "let l = try openLaneLock(vaultDirectory: v)")
        let outcome = try await run(files: files)
        #expect(outcome.status == 0, "\(outcome.stderr)")
    }

    /// 델리게이트가 레인 핵심이나 런타임을 만들지 않으면 실패한다.
    @Test func delegateWithoutTheLaneFails() async throws {
        for (dropped, message) in [
            ("let core = try InteractiveLaneCore.production(env: e, usage: u, keychainPath: k, audit: a)",
             "InteractiveLaneCore.production"),
            ("let runtime = try InteractiveLaneRuntime(core: core, inventory: i, notices: queue)",
             "InteractiveLaneRuntime"),
        ] {
            var files = goodTree
            files["AppDelegate.swift"] = Self.delegate.replacingOccurrences(of: dropped, with: "")
            let outcome = try await run(files: files)
            #expect(outcome.status == 1, "\(message)")
            #expect(outcome.stderr.contains(message), "\(message)")
        }
    }

    @Test func engineStateConstructedInTheSceneFails() async throws {
        var files = goodTree
        files["CCLaneApp.swift"] = Self.app.replacingOccurrences(
            of: "MenuContentView(state: delegate.engineState)",
            with: "MenuContentView(state: EngineState(notifications: g))")
        let outcome = try await run(files: files)
        #expect(outcome.status == 1)
        #expect(outcome.stderr.contains("CCLaneApp.swift"))
    }

    /// 메뉴 콘텐츠의 상태 선언이 엔진 상태를 붙드는 형태. 속성과 선언이 다른 줄이어도 잡는다.
    @Test func stateDeclarationHoldingEngineStateFails() async throws {
        for declaration in ["@State private var owned: EngineState?",
                            "@StateObject private var timer: TickWork",
                            "@ObservedObject\n    var engine: EngineState"] {
            var files = goodTree
            files["MenuContentView.swift"] = Self.menu.replacingOccurrences(
                of: "@State private var expanded = false", with: declaration)
            let outcome = try await run(files: files)
            #expect(outcome.status == 1, "\(declaration) 을 놓쳤다")
            #expect(outcome.stderr.contains("MenuContentView.swift"))
        }
    }

    /// 델리게이트를 직접 만드는 형태. 델리게이트 파일 안이라도 어댑터 밖의 생성이면 실패한다 —
    /// 기동 단언의 「유일한 등록자」 판정이 그 전제에 기대기 때문이다.
    @Test func delegateConstructedOutsideTheAdaptorFails() async throws {
        for (file, replacement) in [
            ("MenuContentView.swift", "let d = AppDelegate()"),
            ("AppDelegate.swift", "static let spare: AppDelegate = .init()"),
        ] {
            var files = goodTree
            if file == "AppDelegate.swift" {
                files[file] = Self.delegate.replacingOccurrences(
                    of: "private var tickTimer: DispatchSourceTimer?",
                    with: "private var tickTimer: DispatchSourceTimer?\n    \(replacement)")
            } else {
                files[file] = Self.menu.replacingOccurrences(
                    of: "@State private var expanded = false", with: replacement)
            }
            let outcome = try await run(files: files)
            #expect(outcome.status == 1, "\(file) 의 \(replacement) 을 놓쳤다")
            #expect(outcome.stderr.contains(file))
        }
    }

    /// 아무것도 만들지 않는 델리게이트는 단언 1 을 공허하게 통과하지 못한다.
    @Test func delegateThatConstructsNothingFails() async throws {
        var files = goodTree
        files["AppDelegate.swift"] = "final class AppDelegate {}\n"
        let outcome = try await run(files: files)
        #expect(outcome.status == 1)
    }

    @Test func missingDelegateFileIsAWiringFailure() async throws {
        var files = goodTree
        files["AppDelegate.swift"] = nil
        let outcome = try await run(files: files)
        #expect(outcome.status == 1)
        #expect(outcome.stderr.contains("배선 실패"))
    }

    /// 주석과 문자열 속의 이름은 생성이 아니다.
    @Test func commentsAndStringsAreIgnored() async throws {
        var files = goodTree
        files["MenuContentView.swift"] = Self.menu + """

        // let t = DispatchSource.makeTimerSource(queue: .main)
        let label = "EngineState(notifications:)"
        """
        let outcome = try await run(files: files)
        #expect(outcome.status == 0)
    }
}
