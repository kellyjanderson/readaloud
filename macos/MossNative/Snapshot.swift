import Foundation

struct MossWorkerError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum MossSnapshot {
    // Hugging Face metadata at the exact model and codec revisions.
    // Large File Storage digests are SHA-256. Git blobs use Git-envelope SHA-1.
    struct Entry {
        let path: String
        let bytes: Int
        let digest: String

        init(_ path: String, _ bytes: Int, _ digest: String) {
            self.path = path
            self.bytes = bytes
            self.digest = digest
        }
    }

    static let model: [Entry] = [
        .init("added_tokens.json", 704, "82da7c72d0a900d520bfe3ef5e2b3bb95bf87f6d"),
        .init("config.json", 2_275, "ddfae7149e06a804f5afbcae068fa77ac4ed103e"),
        .init("merges.txt", 1_671_853, "31349551d90c7606f325fe0f11bbb8bd5fa0d7c7"),
        .init("model-00001-of-00004.safetensors", 4_932_667_368, "749b82d07cebea77dd15af365e2efeb1dc0dd54537f7010795fdf42f520743a9"),
        .init("model-00002-of-00004.safetensors", 4_915_961_640, "4d891c8adb8bf9c135e8a44cd9f003f1dbf8b09278ced48d5af1fe7d989efb39"),
        .init("model-00003-of-00004.safetensors", 4_983_069_760, "111013e05174e67748443eafdd4d64c051292d0e5fce2cac23a16988b661eea1"),
        .init("model-00004-of-00004.safetensors", 2_148_040_304, "951ee88cf85996ee5c39441ace6e50f52894adad5da42ad2314b9a9db7f940b8"),
        .init("model.safetensors.index.json", 40_416, "ae07ffbcefc80e9f53c0c1d786836dbc295c1f6e"),
        .init("tokenizer.json", 11_422_691, "cb3c8fa82993d515469c2800cc455bff4aaa3c4fed9da1f2b0c0668c304f335a"),
        .init("tokenizer_config.json", 5_501, "c75c008749bc999e4749eafb407512f428b01acc"),
        .init("vocab.json", 2_776_833, "4783fe10ac3adce15ac8f358ef5462739852c569"),
    ]

    static let codec: [Entry] = [
        .init("config.json", 6_601, "7683ae6ce1697e4ce5894de857a28d08df79ef59"),
        .init("model-00001-of-00002.safetensors", 4_998_259_168, "037f441ed30a0ab59f6049de83b824a1b3bd6feb7dbd46c3fbca41fc2f649f28"),
        .init("model-00002-of-00002.safetensors", 2_100_202_560, "a187d73d2cda1c2d0676586d9d03c09c0a5813450266af32029c871493fc9582"),
        .init("model.safetensors.index.json", 148_113, "f29f2656102e41040db3d3e5223464249891b44e"),
    ]

    static func stage(
        from source: URL,
        home: URL,
        in scratch: URL,
        progress: (Int, Int) -> Void
    ) throws -> URL {
        let hub = MossNativeProfile.hub(in: home)
        let canonicalModel = MossNativeProfile.modelSnapshot(in: hub)
        let canonicalCodec = MossNativeProfile.codecSnapshot(in: hub)
        let installedModel = MossNativeProfile.installedModel(in: home)
        let model = source.standardizedFileURL
        guard [canonicalModel.path, installedModel.path].contains(model.path),
              model.resolvingSymlinksInPath().path == model.path,
              canonicalCodec.resolvingSymlinksInPath().path == canonicalCodec.path else {
            throw MossWorkerError("MOSS requires the exact authorized v1.5 model and codec directories.")
        }

        let fm = FileManager.default
        let copy = scratch.appendingPathComponent("moss-\(UUID().uuidString)", isDirectory: true)
        let copyCodec = copy.appendingPathComponent("audio_tokenizer", isDirectory: true)
        try fm.createDirectory(at: copy, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try fm.createDirectory(at: copyCodec, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let total = (Self.model + Self.codec).reduce(0) { $0 + $1.bytes }
            var completed = 0
            progress(completed, total)
            for (entries, input, output, usesHub) in [
                (Self.model, model, copy, model.path == canonicalModel.path),
                (Self.codec, canonicalCodec, copyCodec, true),
            ] {
                for entry in entries {
                    try Task.checkCancellation()
                    let file = try authorizedFile(entry, in: input, hub: usesHub ? hub : nil)
                    try VerifiedSnapshotFile.cloneAndVerify(
                        file, to: output.appendingPathComponent(entry.path), bytes: entry.bytes,
                        digest: entry.digest, label: "MOSS \(entry.path)"
                    ) { hashed in
                        progress(completed + hashed, total)
                    }
                    completed += entry.bytes
                    progress(completed, total)
                }
            }
            return copy
        } catch {
            try? fm.removeItem(at: copy)
            throw error
        }
    }

    static func authorizedFile(_ entry: Entry, in folder: URL, hub: URL?) throws -> URL {
        let file = folder.appendingPathComponent(entry.path)
        let resolved = file.resolvingSymlinksInPath()
        if file.path == resolved.path { return file }
        if let hub {
            let repository = folder.deletingLastPathComponent().deletingLastPathComponent()
            let blobs = repository.appendingPathComponent("blobs", isDirectory: true)
            let pooled = hub.appendingPathComponent("blobs", isDirectory: true)
            let blob = blobs.appendingPathComponent(entry.digest)
            if blobs.resolvingSymlinksInPath().path == blobs.path,
               pooled.resolvingSymlinksInPath().path == pooled.path,
               resolved.path == blob.resolvingSymlinksInPath().path,
               (resolved.path == blob.path || resolved.path.hasPrefix(pooled.path + "/")) {
                return resolved
            }
        }
        throw MossWorkerError("MOSS snapshot contains an unapproved link for \(entry.path).")
    }
}
