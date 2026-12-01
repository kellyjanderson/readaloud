import CryptoKit
import Darwin
import Foundation

struct SnapshotFileError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum VerifiedSnapshotFile {
    static func cloneAndVerify(
        _ source: URL, to target: URL, bytes expectedBytes: Int, digest expectedDigest: String,
        label: String, onHashedBytes: (Int) -> Void
    ) throws {
        let sourceFD = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard sourceFD >= 0 else { throw SnapshotFileError("Missing or linked file \(label).") }
        defer { close(sourceFD) }
        var info = stat()
        guard fstat(sourceFD, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == expectedBytes else {
            throw SnapshotFileError("Invalid size or type for file \(label).")
        }

        let chunkBytes = 4 * 1024 * 1024
        if fclonefileat(sourceFD, AT_FDCWD, target.path, 0) != 0 {
            let targetFD = open(target.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard targetFD >= 0 else { throw SnapshotFileError("Cannot stage file \(label).") }
            defer { close(targetFD) }
            let input = FileHandle(fileDescriptor: sourceFD, closeOnDealloc: false)
            let output = FileHandle(fileDescriptor: targetFD, closeOnDealloc: false)
            var remaining = expectedBytes
            while remaining > 0 {
                try Task.checkCancellation()
                guard let bytes = try input.read(upToCount: min(remaining, chunkBytes)), !bytes.isEmpty else {
                    throw SnapshotFileError("File changed during staging: \(label).")
                }
                try output.write(contentsOf: bytes)
                remaining -= bytes.count
            }
        }

        let handle = try FileHandle(forReadingFrom: target)
        defer { try? handle.close() }
        var sha256 = SHA256()
        var git = Insecure.SHA1()
        let isLFS = expectedDigest.count == 64
        if !isLFS { git.update(data: Data("blob \(expectedBytes)\u{0}".utf8)) }
        var size = 0
        var lastReport = 0
        while let bytes = try handle.read(upToCount: chunkBytes), !bytes.isEmpty {
            size += bytes.count
            guard size <= expectedBytes else { break }
            try Task.checkCancellation()
            if isLFS { sha256.update(data: bytes) } else { git.update(data: bytes) }
            if size < expectedBytes, size - lastReport >= 64 * 1024 * 1024 {
                onHashedBytes(size)
                lastReport = size
            }
        }
        let digest = isLFS ? Array(sha256.finalize()) : Array(git.finalize())
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        guard size == expectedBytes, hex == expectedDigest else {
            throw SnapshotFileError("File failed integrity verification: \(label).")
        }
    }
}
