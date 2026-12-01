import Foundation

/// Both precision profiles use this pinned preset-voice checkpoint.
enum VoxtralFullNativeProfile {
    static let modelID = "voxtral_4b"
    static let repository = "mlx-community/Voxtral-4B-TTS-2603-mlx-bf16"
    static let revision = "dd85c02adbae551f5bb29ded35ee60ccdfb90927"
    static let checkpoint = "\(repository)@\(revision)"
    static let sampleRate = 24_000
    static let presetVoices: Set<String> = [
        "ar_male", "casual_female", "casual_male", "cheerful_female",
        "de_female", "de_male", "es_female", "es_male", "fr_female", "fr_male",
        "hi_female", "hi_male", "it_female", "it_male", "neutral_female", "neutral_male",
        "nl_female", "nl_male", "pt_female", "pt_male",
    ]

    static func localDirectory(in home: URL) -> URL {
        home.appendingPathComponent(".cache/readaloud-mlx-tts/models/voxtral", isDirectory: true)
    }
}

enum VoxtralFastNativeProfile {
    static let modelID = "voxtral_4b_fast"
    static let bits = 4
    static let groupSize = 64
    static let layerCount = 208
}
