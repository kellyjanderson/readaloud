// swift-tools-version: 6.3
import PackageDescription

let mlx: Target.Dependency = .product(name: "MLX", package: "mlx-swift")
let nn: Target.Dependency = .product(name: "MLXNN", package: "mlx-swift")
let fast: Target.Dependency = .product(name: "MLXFast", package: "mlx-swift")
let hub: Target.Dependency = .product(name: "HuggingFace", package: "swift-huggingface")

let package = Package(
    name: "ReadAloudMossNative",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift.git", exact: "0.33.0"),
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"),
        .package(url: "https://github.com/huggingface/swift-huggingface.git", exact: "1.0.1"),
    ],
    targets: [
        .target(name: "MLXAudioCore", dependencies: [mlx, nn, fast, hub]),
        .target(name: "MLXAudioCodecs", dependencies: ["MLXAudioCore", mlx, nn, fast, hub]),
        .target(name: "MLXAudioTTS", dependencies: ["MLXAudioCore", "MLXAudioCodecs", mlx, nn, fast, hub,
            .product(name: "Tokenizers", package: "swift-transformers")],
            exclude: ["Models/MossTTS/README.md"]),
        .executableTarget(name: "MossNativeWorker", dependencies: ["MLXAudioTTS", "MLXAudioCore", "MLXAudioCodecs", mlx]),
    ]
)
