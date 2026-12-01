// swift-tools-version: 6.3
import PackageDescription

let mlx: Target.Dependency = .product(name: "MLX", package: "mlx-swift")
let nn: Target.Dependency = .product(name: "MLXNN", package: "mlx-swift")
let fast: Target.Dependency = .product(name: "MLXFast", package: "mlx-swift")
let hub: Target.Dependency = .product(name: "HuggingFace", package: "swift-huggingface")

let package = Package(
    name: "ReadAloudQwenNative",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift.git", exact: "0.33.0"),
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"),
        .package(url: "https://github.com/huggingface/swift-huggingface.git", exact: "1.0.1"),
    ],
    targets: [
        .target(name: "MLXAudioCore", dependencies: [mlx, nn, fast, hub]),
        .target(name: "MLXAudioCodecs", dependencies: ["MLXAudioCore", mlx, nn, fast, hub,
            .product(name: "Transformers", package: "swift-transformers")],
            exclude: ["MiMoAudioTokenizer/README.md", "NemotronVoiceChat/README.md"]),
        .target(name: "MLXAudioTTS", dependencies: ["MLXAudioCore", "MLXAudioCodecs", mlx, nn, fast, hub,
            .product(name: "MLXFFT", package: "mlx-swift"),
            .product(name: "Tokenizers", package: "swift-transformers")],
            exclude: ["Models/Qwen3TTS/README.md"]),
        .executableTarget(name: "QwenNativeWorker", dependencies: ["MLXAudioTTS", "MLXAudioCore", mlx]),
    ]
)
