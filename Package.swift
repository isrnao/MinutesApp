// swift-tools-version: 6.2
// `.defaultIsolation` と依存の traits を使うため、tools は 6.2 にする。
import Foundation
import PackageDescription

/// どのターゲットにも付ける設定。今後の既定に合わせる。
let common: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

/// FluidAudio の C++ の部品（FastClusterWrapper）を、Xcode 16.2 の SDK と swift.org の
/// ツールチェーンの組み合わせでリンクするために要る（build_meeting_transcriber.sh の EXTRA_FLAGS と同じ）。
let cxx: [LinkerSetting] = [.linkedLibrary("c++"), .linkedLibrary("c++abi")]

let fluidAudio: Target.Dependency = .product(name: "FluidAudio", package: "fluidaudio")

let package = Package(
    name: "MinutesApp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "minutes", targets: ["minutes"]),
        .executable(name: "MinutesApp", targets: ["MinutesApp"]),
    ],
    dependencies: [
        // scripts/prepare_local.py が固定版のソースを検証し、専用のマニフェストを配置する。
        .package(path: ".deps/swiftpm/fluidaudio", traits: ["Diarizer"])
    ],
    targets: [
        .target(name: "MinutesCore", swiftSettings: common),
        // LocalVQE 1.0.3。展開後の全ファイルの固定値は scripts/local_assets.json。
        .binaryTarget(name: "CLocalVQE", path: ".deps/offline/LocalVQE.xcframework"),
        .target(
            name: "MinutesAudio", dependencies: ["MinutesCore", "CLocalVQE"], swiftSettings: common,
            linkerSettings: cxx + [.linkedFramework("Accelerate")]),
        .target(name: "MinutesML", dependencies: ["MinutesCore", fluidAudio], swiftSettings: common),
        .target(name: "MinutesLLM", dependencies: ["MinutesCore"], swiftSettings: common),
        .target(
            name: "MinutesPipeline", dependencies: ["MinutesCore"], swiftSettings: common),
        .target(
            name: "MinutesRuntime",
            dependencies: ["MinutesCore", "MinutesAudio", "MinutesML", "MinutesLLM", "MinutesPipeline"],
            resources: [
                .copy("Resources/ja_v4.md"), .copy("Resources/shared_models.json"),
            ],
            swiftSettings: common
        ),
        .executableTarget(
            name: "minutes",
            dependencies: ["MinutesCore", "MinutesRuntime", "MinutesPipeline"],
            swiftSettings: common,
            linkerSettings: cxx
        ),
        .executableTarget(
            name: "MinutesApp",
            dependencies: ["MinutesCore", "MinutesAudio", "MinutesRuntime", "MinutesPipeline"],
            swiftSettings: common + [.defaultIsolation(MainActor.self)],
            linkerSettings: cxx
        ),
        .testTarget(
            name: "MinutesAppTests",
            dependencies: ["MinutesApp", "MinutesAudio", "MinutesCore", "MinutesPipeline", "MinutesRuntime"],
            swiftSettings: common),
        .testTarget(name: "MinutesCoreTests", dependencies: ["MinutesCore"], swiftSettings: common),
        .testTarget(name: "MinutesAudioTests", dependencies: ["MinutesAudio", "MinutesCore"], swiftSettings: common),
        .testTarget(
            name: "MinutesMLTests", dependencies: ["MinutesML", "MinutesCore"], swiftSettings: common,
            linkerSettings: cxx),
        .testTarget(name: "MinutesLLMTests", dependencies: ["MinutesLLM", "MinutesCore"], swiftSettings: common),
        .testTarget(
            name: "MinutesPipelineTests", dependencies: ["MinutesCore", "MinutesPipeline"], swiftSettings: common),
        .testTarget(
            name: "MinutesRuntimeTests",
            dependencies: ["MinutesCore", "MinutesAudio", "MinutesML", "MinutesPipeline", "MinutesRuntime"],
            swiftSettings: common,
            linkerSettings: cxx
        ),
    ]
)

// エンジンやバイナリがない開発環境でも、処理順・保存・復旧・プロンプトを検証できる。
if ProcessInfo.processInfo.environment["MINUTES_LOGIC_ONLY"] == "1" {
    let logic: Set<String> = ["MinutesCore", "MinutesPipeline", "MinutesLLM"]
    package.dependencies = []
    package.products = []
    package.targets.removeAll { target in
        !logic.contains(target.name) && !logic.contains(where: { $0 + "Tests" == target.name })
    }
}
