import Foundation

private enum CheckFailure: Error {
    case acceptedInvalidInput, invalidFixture
}

@main
enum MossSnapshotTests {
    static func main() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("moss-test-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at: home) }
        let hub = MossNativeProfile.hub(in: home)
        let canonical = MossNativeProfile.modelSnapshot(in: hub)
        let codec = MossNativeProfile.codecSnapshot(in: hub)
        let flat = MossNativeProfile.installedModel(in: home)
        let scratch = home.appendingPathComponent("scratch", isDirectory: true)
        for folder in [canonical, codec, flat, scratch] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let bytes = Data("abc".utf8)
        let entry = MossSnapshot.Entry("test.json", 3, "f2ba8f84ab5c1bce84a7b441cb1959cfc7093b7f")
        let codecRepository = codec.deletingLastPathComponent().deletingLastPathComponent()
        let blobs = codecRepository.appendingPathComponent("blobs", isDirectory: true)
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        let blob = blobs.appendingPathComponent(entry.digest)
        try bytes.write(to: blob)
        let localFile = flat.appendingPathComponent(entry.path)
        try bytes.write(to: localFile)
        let codecFile = codec.appendingPathComponent(entry.path)
        try fm.createSymbolicLink(at: codecFile, withDestinationURL: blob)
        guard try MossSnapshot.authorizedFile(entry, in: codec, hub: hub).path == blob.resolvingSymlinksInPath().path,
              try MossSnapshot.authorizedFile(entry, in: flat, hub: nil).path == localFile.path else {
            throw CheckFailure.invalidFixture
        }
        let copy = scratch.appendingPathComponent("copied")
        try VerifiedSnapshotFile.cloneAndVerify(blob, to: copy, bytes: entry.bytes,
            digest: entry.digest, label: entry.path, onHashedBytes: { _ in })
        guard try Data(contentsOf: copy) == bytes else { throw CheckFailure.invalidFixture }
        try Data("xyz".utf8).write(to: blob)
        try expectRefusal {
            try VerifiedSnapshotFile.cloneAndVerify(blob, to: scratch.appendingPathComponent("corrupt"),
                bytes: entry.bytes, digest: entry.digest, label: entry.path, onHashedBytes: { _ in })
        }
        try fm.removeItem(at: codecFile)
        try fm.createSymbolicLink(at: codecFile, withDestinationURL: localFile)
        try expectRefusal { _ = try MossSnapshot.authorizedFile(entry, in: codec, hub: hub) }
        let before = try Set(fm.contentsOfDirectory(atPath: scratch.path))
        var progress: [(Int, Int)] = []
        try expectRefusal {
            _ = try MossSnapshot.stage(from: canonical, home: home, in: scratch) { progress.append(($0, $1)) }
        }
        let after = try Set(fm.contentsOfDirectory(atPath: scratch.path))
        guard before == after, progress.count == 1, progress[0] == (0, 24_094_275_787) else {
            throw CheckFailure.invalidFixture
        }
        print("MOSS snapshot: exact Git-blob copy, authorized Hub link, foreign-link refusal, corruption refusal and incomplete-stage cleanup passed.")
    }

    private static func expectRefusal(_ operation: () throws -> Void) throws {
        do {
            try operation()
            throw CheckFailure.acceptedInvalidInput
        } catch is MossWorkerError {
            return
        } catch is SnapshotFileError {
            return
        }
    }
}
