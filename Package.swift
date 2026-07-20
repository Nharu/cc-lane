// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "cc-lane",
    platforms: [ .macOS(.v14) ],            // floor = @Observable (Observation, macOS 14+)
    products: [
        .executable(name: "cc-lane",   targets: ["cc-lane"]),
        .executable(name: "CCLaneApp", targets: ["CCLaneApp"]),
        // CCLaneKit: 내부 타깃, 라이브러리 프로덕트 아님
        // EngineGuards: 플러그인 프로덕트 아님(패키지 내 소비 전용)
    ],
    targets: [
        .target(name: "CCLaneKit",
            plugins: [ .plugin(name: "EngineGuards") ]),   // 엔진 모드: 전체 5패턴
        .executableTarget(name: "cc-lane",   dependencies: ["CCLaneKit"]),
        .executableTarget(name: "CCLaneApp", dependencies: ["CCLaneKit"]),
        .plugin(name: "EngineGuards", capability: .buildTool()),   // dependencies 없음 — /bin/bash로 shell-out
        .testTarget(name: "CCLaneKitTests",    dependencies: ["CCLaneKit"],
            plugins: [ .plugin(name: "EngineGuards") ]),   // 테스트 모드 패턴 1-3
        .testTarget(name: "DifferentialTests", dependencies: ["CCLaneKit"],
            plugins: [ .plugin(name: "EngineGuards") ]),   // 엔진 구동 테스트: 테스트 모드 패턴 1-3
        .testTarget(name: "LegacySwapOracle",  dependencies: ["CCLaneKit"],
            plugins: [ .plugin(name: "EngineGuards") ]),   // 테스트 모드 패턴 1-3 (ccSwapGeneration 리터럴은 패턴 4 제외로 보존)
    ],
    swiftLanguageModes: [.v6]
)
