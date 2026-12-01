// swift-tools-version: 6.0
import PackageDescription

// The build script stages only these four library targets from Soniqo's pinned
// source. Linking the CLI would also resolve servers and unrelated engines.
let mlx: Target.Dependency = .product(name: "MLX", package: "mlx-swift")
let nn: Target.Dependency = .product(name: "MLXNN", package: "mlx-swift")
let fast: Target.Dependency = .product(name: "MLXFast", package: "mlx-swift")
let hub: Target.Dependency = .product(name: "Hub", package: "swift-transformers")
let package = Package(
    name: "ReadAloudFishWorker",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", from: "0.31.4"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.31.4"),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.1.6"),
    ],
    targets: [
        .target(name: "AudioCommon", dependencies: [hub]),
        .target(name: "SpeechRuntime"),
        .target(name: "MLXCommon", dependencies: ["AudioCommon", mlx, nn, fast,
            .product(name: "MLXFFT", package: "mlx-swift")]),
        .target(name: "FishAudioTTS", dependencies: ["AudioCommon", "MLXCommon", "SpeechRuntime",
            mlx, nn, fast, hub, .product(name: "Tokenizers", package: "swift-transformers"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm")]),
        .executableTarget(name: "FishNativeWorker", dependencies: ["FishAudioTTS", "AudioCommon", mlx]),
    ], swiftLanguageModes: [.v5])
