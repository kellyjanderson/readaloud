import CryptoKit
import Darwin
import Foundation

struct QwenWorkerError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum QwenBaseSnapshot {
    private static let reportingInterval = 64 * 1024 * 1024

    private struct Entry {
        let path: String
        let size: Int
        let digest: String

        init(_ path: String, _ size: Int, _ digest: String) {
            self.path = path
            self.size = size
            self.digest = digest
        }
    }

    // Hugging Face tree metadata for QwenBaseNativeProfile.revision. Small Git
    // objects use SHA-1 over their Git blob envelope, LFS objects use SHA-256.
    private static let entries: [Entry] = [
        .init("config.json", 5_317, "7292c06f63ee990989f1fa9475b2df7310f313d1"),
        .init("generation_config.json", 245, "1872b16d4535564abf2db5d6debe6cddd82b7f2e"),
        .init("merges.txt", 1_671_839, "20024bfe7c83998e9aeaf98a0cd6a2ce6306c2f0"),
        .init("model.safetensors", 3_857_414_009, "81fb76175ff74e69be25fef2cc3e54f016df3034f1514c8e1c89da06a3510cff"),
        .init("model.safetensors.index.json", 38_742, "565be76a6c664d2187bbe47a0d1700cebeb73642"),
        .init("preprocessor_config.json", 127, "0525dd953bb9241912f7147666f0d535165d5d4f"),
        .init("speech_tokenizer/config.json", 2_336, "06cc8dc4c5ec8a1929086b71b98c313020d9268b"),
        .init("speech_tokenizer/configuration.json", 76, "ab58e2eaf53cd14a1a2a7527d9261ceea93a24cd"),
        .init("speech_tokenizer/model.safetensors", 682_293_092, "836b7b357f5ea43e889936a3709af68dfe3751881acefe4ecf0dbd30ba571258"),
        .init("speech_tokenizer/preprocessor_config.json", 234, "ba40914f4f49ab98a8ca545d4892ef7291a39592"),
        .init("tokenizer_config.json", 7_344, "6ff9fd60cc623bb54bbd603cbd418c97a11528d7"),
        .init("vocab.json", 2_776_833, "4783fe10ac3adce15ac8f358ef5462739852c569"),
    ]

    static func withVerifiedCopy<T>(
        of snapshot: URL,
        in scratch: URL,
        onProgress: ((Int, Int) -> Void)? = nil,
        _ load: (URL) async throws -> T
    ) async throws -> T {
        let original = snapshot.standardizedFileURL
        let repository = original.deletingLastPathComponent().deletingLastPathComponent()
        let hub = repository.deletingLastPathComponent()
        let expected = QwenBaseNativeProfile.snapshot(inHub: hub)
        let codec = expected.appendingPathComponent("speech_tokenizer", isDirectory: true)
        let blobs = expected.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("blobs", isDirectory: true)
        let pooledBlobs = hub.appendingPathComponent("blobs", isDirectory: true)
        guard original.path == expected.path, expected.resolvingSymlinksInPath().path == expected.path,
              codec.resolvingSymlinksInPath().path == codec.path,
              blobs.resolvingSymlinksInPath().path == blobs.path,
              pooledBlobs.resolvingSymlinksInPath().path == pooledBlobs.path else {
            throw QwenWorkerError("Expected the exact Qwen Base snapshot in the authorized hub.")
        }

        let fm = FileManager.default
        let privateCopy = scratch.appendingPathComponent("qwen-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: privateCopy, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: privateCopy) }
        try fm.createDirectory(at: privateCopy.appendingPathComponent("speech_tokenizer", isDirectory: true),
                               withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        let total = entries.reduce(0) { $0 + $1.size }
        var completed = 0
        onProgress?(completed, total)
        for entry in entries {
            try Task.checkCancellation()
            let file = expected.appendingPathComponent(entry.path)
            let source = file.resolvingSymlinksInPath()
            let blob = blobs.appendingPathComponent(entry.digest)
            let isRepositoryBlob = source.path == blob.path
            let isPooledBlob = source.path.hasPrefix(pooledBlobs.path + "/") &&
                source.path == blob.resolvingSymlinksInPath().path
            guard source.path == file.path || isRepositoryBlob || isPooledBlob else {
                throw QwenWorkerError("Qwen Base snapshot contains an unapproved link for \(entry.path).")
            }
            let target = privateCopy.appendingPathComponent(entry.path)
            try cloneAndVerify(source, to: target, entry: entry) { hashedBytes in
                onProgress?(completed + hashedBytes, total)
            }
            completed += entry.size
            onProgress?(completed, total)
        }
        return try await load(privateCopy)
    }

    private static func cloneAndVerify(
        _ source: URL, to target: URL, entry: Entry, onHashedBytes: (Int) -> Void
    ) throws {
        // Clone the open regular file on APFS. Copying by descriptor preserves the
        // private-copy boundary when the authorized hub is on another volume.
        let sourceFD = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard sourceFD >= 0 else { throw QwenWorkerError("Missing Qwen Base file \(entry.path).") }
        defer { close(sourceFD) }
        var info = stat()
        guard fstat(sourceFD, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == entry.size else {
            throw QwenWorkerError("Invalid Qwen Base file size or type for \(entry.path).")
        }
        if fclonefileat(sourceFD, AT_FDCWD, target.path, 0) != 0 {
            let targetFD = open(target.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard targetFD >= 0 else { throw QwenWorkerError("Cannot stage Qwen Base file \(entry.path).") }
            defer { close(targetFD) }
            // Bound large fallback copies and check cancellation between blocks.
            let input = FileHandle(fileDescriptor: sourceFD, closeOnDealloc: false)
            let output = FileHandle(fileDescriptor: targetFD, closeOnDealloc: false)
            var remaining = entry.size
            while remaining > 0 {
                try Task.checkCancellation()
                guard let bytes = try input.read(upToCount: min(remaining, 4 * 1024 * 1024)), !bytes.isEmpty else {
                    throw QwenWorkerError("Qwen Base source changed during copy for \(entry.path).")
                }
                try output.write(contentsOf: bytes)
                remaining -= bytes.count
            }
        }

        let handle = try FileHandle(forReadingFrom: target)
        defer { try? handle.close() }
        var sha256 = SHA256()
        var git = Insecure.SHA1()
        let isLFS = entry.digest.count == 64
        if !isLFS { git.update(data: Data("blob \(entry.size)\u{0}".utf8)) }
        var size = 0
        var lastReport = 0
        while let bytes = try handle.read(upToCount: 4 * 1024 * 1024), !bytes.isEmpty {
            size += bytes.count
            guard size <= entry.size else { break }
            try Task.checkCancellation()
            if isLFS { sha256.update(data: bytes) } else { git.update(data: bytes) }
            if size < entry.size, size - lastReport >= reportingInterval {
                onHashedBytes(size)
                lastReport = size
            }
        }
        let digest = isLFS ? Array(sha256.finalize()) : Array(git.finalize())
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        guard size == entry.size, hex == entry.digest else {
            throw QwenWorkerError("Qwen Base integrity check failed for \(entry.path).")
        }
    }
}
