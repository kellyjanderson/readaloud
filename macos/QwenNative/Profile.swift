import Foundation

/// Exact local profiles supported by QwenNativeWorker. The service supplies the
/// canonical or explicitly authorized hub; the wire request never supplies it.
enum QwenNativeProfile: String {
    case base = "qwen3_tts_base_1_7b"
    case customVoice = "qwen3_tts_1_7b"

    static let customSpeakers: Set<String> = [
        "Ryan", "Aiden", "Vivian", "Serena", "Dylan", "Eric", "Uncle_Fu", "Ono_Anna", "Sohee",
    ]

    var name: String { self == .base ? "Qwen Base" : "Qwen CustomVoice" }
    var repository: String {
        switch self {
        case .base: "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-bf16"
        case .customVoice: "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16"
        }
    }
    var revision: String {
        switch self {
        case .base: "a6eb4f68e4b056f1215157bb696209bc82a6db48"
        case .customVoice: "52f4770fd9726457eae3d3b6aa92047a25a10776"
        }
    }
    var checkpoint: String { "\(repository)@\(revision)" }

    func snapshot(inHub hub: URL) -> URL {
        hub.resolvingSymlinksInPath()
            .appendingPathComponent("models--\(repository.replacingOccurrences(of: "/", with: "--"))", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
    }
}
