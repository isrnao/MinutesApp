// swift-tools-version: 6.2
import PackageDescription

// FluidAudio 0.18.0（公開版のまま）の macOS 用ライブラリのみ。TTS、NeMo、外部 CLI とそのテストは不要。
let package = Package(
    name: "FluidAudio",
    platforms: [.macOS(.v14)],
    products: [.library(name: "FluidAudio", targets: ["FluidAudio"])],
    traits: [.trait(name: "Diarizer")],
    targets: [
        .target(
            name: "FluidAudio",
            dependencies: ["FastClusterWrapper", "MachTaskSelfWrapper"],
            exclude: ["ASR/Parakeet/Unified/benchmark.md"]
        ),
        .target(name: "FastClusterWrapper", publicHeadersPath: "include"),
        .target(name: "MachTaskSelfWrapper", publicHeadersPath: "include"),
    ],
    cxxLanguageStandard: .cxx17
)
