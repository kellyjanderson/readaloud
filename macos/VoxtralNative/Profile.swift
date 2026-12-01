import Foundation

/// The worker and service use this identity for the full preset-voice model.
enum VoxtralFullNativeProfile {
    static let engineID = "voxtral_4b"
    static let modelID = engineID
    static let repository = "mlx-community/Voxtral-4B-TTS-2603-mlx-bf16"
    static let revision = "dd85c02adbae551f5bb29ded35ee60ccdfb90927"
    static let checkpoint = "\(repository)@\(revision)"
    static let sampleRate = 24_000

    static func localDirectory(in home: URL) -> URL {
        home.appendingPathComponent(".cache/readaloud-mlx-tts/models/voxtral", isDirectory: true)
    }
}
