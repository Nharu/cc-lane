import Testing
import Foundation
@testable import CCLaneKit

// `Scripts/check-app-ownership.sh` 를 픽스처 소스 트리에 돌려 종료 코드를 확인한다.
// 스크립트가 공허하게 통과하지 않는다는 것 — 위반 트리에서 실제로 실패한다는 것 — 을 여기서 잰다.
@Suite struct AppOwnershipScriptTests {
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

    private func run(files: [String: String]) throws -> Outcome {
        let root = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Sources/CCLaneApp", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        for (name, text) in files {
            try Data(text.utf8).write(to: app.appendingPathComponent(name))
        }
        return try run(root: root)
    }

    private func run(root: URL) throws -> Outcome {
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

    @Test func conformingTreePasses() throws {
        let outcome = try run(files: goodTree)
        #expect(outcome.status == 0, "\(outcome.stderr)")
    }

    @Test func repositoryAppSourcesPass() throws {
        let outcome = try run(root: packageRootDirectory())
        #expect(outcome.status == 0, "\(outcome.stderr)")
    }

    /// 메뉴 콘텐츠가 타이머를 만드는 형태 — 메뉴가 닫히면 틱이 멈추는 바로 그 결함.
    @Test func timerConstructedOutsideTheDelegateFails() throws {
        var files = goodTree
        files["MenuContentView.swift"] = Self.menu.replacingOccurrences(
            of: "@State private var expanded = false",
            with: "let t = DispatchSource.makeTimerSource(queue: .main)")
        let outcome = try run(files: files)
        #expect(outcome.status == 1)
        #expect(outcome.stderr.contains("MenuContentView.swift"))
    }

    @Test func engineStateConstructedInTheSceneFails() throws {
        var files = goodTree
        files["CCLaneApp.swift"] = Self.app.replacingOccurrences(
            of: "MenuContentView(state: delegate.engineState)",
            with: "MenuContentView(state: EngineState(notifications: g))")
        let outcome = try run(files: files)
        #expect(outcome.status == 1)
        #expect(outcome.stderr.contains("CCLaneApp.swift"))
    }

    /// 메뉴 콘텐츠의 상태 선언이 엔진 상태를 붙드는 형태. 속성과 선언이 다른 줄이어도 잡는다.
    @Test func stateDeclarationHoldingEngineStateFails() throws {
        for declaration in ["@State private var owned: EngineState?",
                            "@StateObject private var timer: TickWork",
                            "@ObservedObject\n    var engine: EngineState"] {
            var files = goodTree
            files["MenuContentView.swift"] = Self.menu.replacingOccurrences(
                of: "@State private var expanded = false", with: declaration)
            let outcome = try run(files: files)
            #expect(outcome.status == 1, "\(declaration) 을 놓쳤다")
            #expect(outcome.stderr.contains("MenuContentView.swift"))
        }
    }

    /// 델리게이트를 직접 만드는 형태. 델리게이트 파일 안이라도 어댑터 밖의 생성이면 실패한다 —
    /// 기동 단언의 「유일한 등록자」 판정이 그 전제에 기대기 때문이다.
    @Test func delegateConstructedOutsideTheAdaptorFails() throws {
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
            let outcome = try run(files: files)
            #expect(outcome.status == 1, "\(file) 의 \(replacement) 을 놓쳤다")
            #expect(outcome.stderr.contains(file))
        }
    }

    /// 아무것도 만들지 않는 델리게이트는 단언 1 을 공허하게 통과하지 못한다.
    @Test func delegateThatConstructsNothingFails() throws {
        var files = goodTree
        files["AppDelegate.swift"] = "final class AppDelegate {}\n"
        #expect(try run(files: files).status == 1)
    }

    @Test func missingDelegateFileIsAWiringFailure() throws {
        var files = goodTree
        files["AppDelegate.swift"] = nil
        let outcome = try run(files: files)
        #expect(outcome.status == 1)
        #expect(outcome.stderr.contains("배선 실패"))
    }

    /// 주석과 문자열 속의 이름은 생성이 아니다.
    @Test func commentsAndStringsAreIgnored() throws {
        var files = goodTree
        files["MenuContentView.swift"] = Self.menu + """

        // let t = DispatchSource.makeTimerSource(queue: .main)
        let label = "EngineState(notifications:)"
        """
        #expect(try run(files: files).status == 0)
    }
}
