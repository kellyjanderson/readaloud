import Foundation

enum MossNativeProfile {
    static let modelID = "moss_tts_8b"
    static let repository = "OpenMOSS-Team/MOSS-TTS-v1.5"
    static let revision = "cdd3b911b1585e3f2dbc7775ef10f9926f58850a"
    static let checkpoint = "\(repository)@\(revision)"
    static let codecRepository = "OpenMOSS-Team/MOSS-Audio-Tokenizer"
    static let codecRevision = "3cd226ba2947efa357ef453bcad111b6eafba782"
    static let codec = "\(codecRepository)@\(codecRevision)"
    static let coldMemoryBytes = 35_000_000_000

    static func hub(in home: URL) -> URL {
        home.appendingPathComponent(".cache/huggingface/hub", isDirectory: true).resolvingSymlinksInPath()
    }

    static func modelSnapshot(in hub: URL) -> URL {
        snapshot(repository, revision, in: hub)
    }

    static func codecSnapshot(in hub: URL) -> URL {
        snapshot(codecRepository, codecRevision, in: hub)
    }

    static func installedModel(in home: URL) -> URL {
        home.resolvingSymlinksInPath().appendingPathComponent(".cache/readaloud-mlx-tts/models/moss", isDirectory: true)
    }

    private static func snapshot(_ repo: String, _ revision: String, in hub: URL) -> URL {
        let folder = repo.replacingOccurrences(of: "/", with: "--")
        return hub.appendingPathComponent("models--\(folder)/snapshots/\(revision)", isDirectory: true)
    }
}
