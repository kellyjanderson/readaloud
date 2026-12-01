import Foundation

/// Exact local profile supported by QwenNativeWorker. The service supplies the
/// canonical or explicitly authorized hub; the wire request never supplies it.
enum QwenBaseNativeProfile {
    static let modelID = "qwen3_tts_base_1_7b"
    static let repository = "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-bf16"
    static let revision = "a6eb4f68e4b056f1215157bb696209bc82a6db48"
    static let checkpoint = "\(repository)@\(revision)"
    static let repositoryDirectory = "models--mlx-community--Qwen3-TTS-12Hz-1.7B-Base-bf16"

    static func snapshot(inHub hub: URL) -> URL {
        hub.resolvingSymlinksInPath()
            .appendingPathComponent(repositoryDirectory, isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
    }
}
