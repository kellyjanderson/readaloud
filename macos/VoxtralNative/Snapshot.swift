import Foundation

struct VoxtralWorkerError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }
}

enum VoxtralFullSnapshot {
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

    // Metadata from the exact checkpoint tree. LFS objects use SHA-256.
    // Small ordinary Git objects use SHA-1 over their Git blob envelope.
    static let entries: [Entry] = [
        .init("config.json", 4_140, "3630d7e4e78e9126d74a5d8f8925a42b32bde524"),
        .init("model-00001-of-00002.safetensors", 5_347_995_246, "5c9a69e0d545d2e8ede13c3ae86a4da5dc72be6c1dd4168754ea1b8e7f6af621"),
        .init("model-00002-of-00002.safetensors", 2_656_763_924, "4f1be4677be52013780d96eb489221c54fbaac71701d631c1803c43f42fd707e"),
        .init("params.json", 3_482, "126f50d9dad2def039fc552e8e8ffc72f612dc31"),
        .init("tekken.json", 14_894_731, "587989c9f56676b35e7d16d6fc61461301e402d908392a8ce16f0349f61b56d7"),
        .init("voice_embedding/ar_male.safetensors", 411_736, "f4c480657b730c169614c66dcb26684bc234ee2829cb2a9e490c300f60b1782a"),
        .init("voice_embedding/casual_female.safetensors", 1_314_904, "9a2027d9265fd7ef4a55294b10ae8b2095dcad7547d50762a5012a3955ca0860"),
        .init("voice_embedding/casual_male.safetensors", 903_256, "2056ade898f6f1b04c1af764f54d705038ac046f0b4967457a36989b69730fa8"),
        .init("voice_embedding/cheerful_female.safetensors", 811_096, "35441e3030ba0076356ef1ad54fbfd5adfbde9e34bbf8a1a6535d6efabe63af1"),
        .init("voice_embedding/de_female.safetensors", 903_256, "a89197fe5e77a2dd3cfc4ac0ed1cb5248e4e1ac26fdb13500e9782e43a90a69e"),
        .init("voice_embedding/de_male.safetensors", 1_001_560, "cabfeeb98db0b713a80f234e11d90c3105fe83e64de75876509c3cda43946656"),
        .init("voice_embedding/es_female.safetensors", 847_960, "52bca0b4e770afaccc3f2899d7396009422a0b3fdb5a6a96c523bcdc2f35c165"),
        .init("voice_embedding/es_male.safetensors", 1_278_040, "b63fd5dff4dbc5070d470a364b8691f63fd6c10412a2692101bf6a90549c36e1"),
        .init("voice_embedding/fr_female.safetensors", 596_056, "e8be0f673696dc1bf668fa6cc9999ab09ab43b29a6d6e85c5ac3f9f8ed43c449"),
        .init("voice_embedding/fr_male.safetensors", 596_056, "d34fde0b57acaea4c3f78e841c93dd290f104a167dd0bea9e0673d9cdfedadd5"),
        .init("voice_embedding/hi_female.safetensors", 528_472, "01e987092046cf5dc1041f00d10b0763f9ab4080c3bf124d97a01ccb04428e26"),
        .init("voice_embedding/hi_male.safetensors", 577_624, "342d40fcda1e2a6ded081f0d2d8eefadcc7b8102a20da6e7e803ef4b4a21785c"),
        .init("voice_embedding/it_female.safetensors", 1_056_856, "378b9bab596a68780ca07f4bf2032a9c70847825772aed9ee148ba8173b477d3"),
        .init("voice_embedding/it_male.safetensors", 1_032_280, "05e313648254a57e4ca7e503b416590a4c832a106f7201efd4dea02ecce79035"),
        .init("voice_embedding/neutral_female.safetensors", 1_339_480, "e229d5646ab8c2cad1b4e24cd63b88192f34da61de8f0595291799232460752f"),
        .init("voice_embedding/neutral_male.safetensors", 1_038_424, "b114132e7301b2d2308ff7b0c1843574bab9ffeac5fc2dd48ca27db70a24ea0c"),
        .init("voice_embedding/nl_female.safetensors", 897_112, "0124a62762a89b9a4ef0ff0c016db045ccfe30ed9fa3d886db0e78e444673ea3"),
        .init("voice_embedding/nl_male.safetensors", 847_960, "6f931e4c34cf496cce4ed7ce5d8af286140c4969860f9410b12237ff28de2d33"),
        .init("voice_embedding/pt_female.safetensors", 1_075_288, "ce23b97302fe6ca58507b1ae2c2fe1d0a472268b1faf597901cbf75e326a08f9"),
        .init("voice_embedding/pt_male.safetensors", 884_824, "4ccd63a39d35f483c89485112d35a8a2121cbb0e6d5d124e403e40d03e0c0e82"),
    ]

    /// The service supplies the authorized source. The verified copies outlive
    /// model load because the SDK reads preset embeddings on first use.
    static func stage(
        from source: URL, in scratch: URL, progress: (Int, Int) -> Void
    ) throws -> URL {
        let manager = FileManager.default
        let model = source.resolvingSymlinksInPath()
        let voices = model.appendingPathComponent("voice_embedding", isDirectory: true)
        guard voices.resolvingSymlinksInPath().path == voices.path else {
            throw VoxtralWorkerError("The Voxtral preset directory must be inside the authorized checkpoint.")
        }
        let copy = scratch.appendingPathComponent("voxtral-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: copy, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        do {
            try manager.createDirectory(at: copy.appendingPathComponent("voice_embedding", isDirectory: true),
                                        withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let total = entries.reduce(0) { $0 + $1.bytes }
            var complete = 0
            progress(complete, total)
            for entry in entries {
                try Task.checkCancellation()
                try cloneAndVerify(model.appendingPathComponent(entry.path),
                                   to: copy.appendingPathComponent(entry.path), entry: entry) { bytes in
                    progress(complete + bytes, total)
                }
                complete += entry.bytes
                progress(complete, total)
            }
            return copy
        } catch {
            try? manager.removeItem(at: copy)
            throw error
        }
    }

    static func cloneAndVerify(
        _ source: URL, to target: URL, entry: Entry, onHashedBytes: (Int) -> Void
    ) throws {
        do {
            try VerifiedSnapshotFile.cloneAndVerify(source, to: target, bytes: entry.bytes,
                digest: entry.digest, label: "Voxtral \(entry.path)", onHashedBytes: onHashedBytes)
        } catch let error as SnapshotFileError {
            throw VoxtralWorkerError(error.localizedDescription)
        }
    }
}
