import Foundation

private enum CheckFailure: Error {
    case acceptedInvalidInput, invalidFixture
}

@main
enum SnapshotTests {
    static func main() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("voxtral-test-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }

        let bytes = Data("abc".utf8)
        let source = directory.appendingPathComponent("original")
        let staged = directory.appendingPathComponent("verified")
        let link = directory.appendingPathComponent("link")
        let entry = VoxtralFullSnapshot.Entry("fixture", 3,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        try bytes.write(to: source)
        try VoxtralFullSnapshot.cloneAndVerify(source, to: staged, entry: entry, onHashedBytes: { _ in })
        guard try Data(contentsOf: staged) == bytes else { throw CheckFailure.invalidFixture }

        try fm.createSymbolicLink(at: link, withDestinationURL: source)
        try expectRefusal {
            try VoxtralFullSnapshot.cloneAndVerify(
                link, to: directory.appendingPathComponent("linked"), entry: entry, onHashedBytes: { _ in }
            )
        }
        try Data("xyz".utf8).write(to: source)
        try expectRefusal {
            try VoxtralFullSnapshot.cloneAndVerify(
                source, to: directory.appendingPathComponent("corrupt"), entry: entry, onHashedBytes: { _ in }
            )
        }
        let before = try Set(fm.contentsOfDirectory(atPath: directory.path))
        var progress: [(Int, Int)] = []
        try expectRefusal {
            _ = try VoxtralFullSnapshot.stage(from: directory, in: directory) { progress.append(($0, $1)) }
        }
        let after = try Set(fm.contentsOfDirectory(atPath: directory.path))
        let pinnedVoices = Set(VoxtralFullSnapshot.entries.filter { $0.path.hasPrefix("voice_embedding/") }.map {
            URL(fileURLWithPath: $0.path).deletingPathExtension().lastPathComponent
        })
        guard before == after, progress.count == 1, progress[0] == (0, 8_037_603_763),
              pinnedVoices == VoxtralFullNativeProfile.presetVoices else {
            throw CheckFailure.invalidFixture
        }
        print("Verified file copy, symlink refusal, same-size corruption refusal and incomplete stage cleanup.")
    }

    private static func expectRefusal(_ operation: () throws -> Void) throws {
        do {
            try operation()
            throw CheckFailure.acceptedInvalidInput
        } catch is VoxtralWorkerError {
            return
        }
    }
}
