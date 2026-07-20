import PackagePlugin
import Foundation

@main
struct EngineGuards: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        guard let module = target as? SourceModuleTarget else { return [] }
        let files = module.sourceFiles(withSuffix: "swift").map { $0.url.path }
        let scanner = context.package.directoryURL
            .appending(path: "Plugins/EngineGuards/scan-engine-guards.sh").path
        // 테스트 타깃은 패턴 1-3만(patterns 4·5는 엔진 전용). 모드는 타깃 kind로 결정 — 구조적 사실.
        let modeArgs = (module.kind == .test) ? ["--tests"] : []
        return [
            .prebuildCommand(
                displayName: "EngineGuards: scan \(target.name) for banned APIs",
                executable: URL(fileURLWithPath: "/bin/bash"),
                arguments: [scanner] + modeArgs + files,
                outputFilesDirectory: context.pluginWorkDirectoryURL.appending(path: "engine-guards")
            )
        ]
    }
}
