import Foundation
import Security

private struct ServiceLocation {
    let name: String
    let requirement: String
    let catalog: URL
    let store: URL
    let qwenHub: URL
    let voxtralModel: URL
    let workers: [FishModel: FishWorkerCommand]

    init(arguments: [String]) throws {
        let defaultHub = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
        let defaultVoxtral = VoxtralFullNativeProfile.localDirectory(in: FileManager.default.homeDirectoryForCurrentUser)
        if arguments == ["--bundled"] {
            guard let executable = Self.executableURL() else {
                throw FishServiceFailure("installation_invalid", "Could not locate the bundled Fish service.")
            }
            let contents = executable.deletingLastPathComponent().deletingLastPathComponent()
            guard let app = Bundle(url: contents.deletingLastPathComponent()),
                  let name = app.object(forInfoDictionaryKey: "ReadAloudFishServiceMachName") as? String,
                  let client = Self.clientIdentifier(app),
                  app.bundleIdentifier == client,
                  let requirement = Self.clientRequirement(app: app, identifier: client) else {
                throw FishServiceFailure("installation_invalid", "The signed Fish registration configuration is incomplete.")
            }
            self.name = name
            self.requirement = requirement
            qwenHub = defaultHub
            voxtralModel = defaultVoxtral
            catalog = contents.appendingPathComponent("Resources/fish-service", isDirectory: true)
            if let override = app.object(forInfoDictionaryKey: "ReadAloudFishServiceStore") as? String,
               override.hasPrefix("/") {
                store = Self.directory(override)
            } else {
                store = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                    "Library/Containers/\(client)/Data/Library/Application Support/\(client)/read_aloud/mlx-tts/fish-store/hub",
                    isDirectory: true)
            }
            let worker = contents.appendingPathComponent("Helpers/FishNativeWorker", isDirectory: false)
            if let team = FishServiceSigning.currentTeam() {
                guard let workerRequirement = FishServiceSigning.requirement(
                    identifier: "com.kellyjanderson.readAloud.FishNativeWorker", team: team),
                    FishServiceSigning.satisfies(workerRequirement, at: worker) else {
                    throw FishServiceFailure("installation_invalid", "The packaged native Fish worker signature is invalid.")
                }
            }
            let command = try Self.command(worker.path)
            var commands = [
                FishModel(backend: .native, profile: .fourBit): command,
                FishModel(backend: .native, profile: .eightBit): command,
                FishModel(backend: .native, profile: .bf16): command,
            ]
            let qwen = contents.appendingPathComponent("Helpers/QwenNative.app/Contents/MacOS/QwenNativeWorker")
            if FileManager.default.isExecutableFile(atPath: qwen.path) {
                if let team = FishServiceSigning.currentTeam() {
                    guard let requirement = FishServiceSigning.requirement(
                        identifier: "com.kellyjanderson.readAloud.QwenNativeWorker", team: team),
                        FishServiceSigning.satisfies(requirement, at: qwen) else {
                        throw FishServiceFailure("installation_invalid", "The packaged Qwen worker signature is invalid.")
                    }
                }
                let command = try Self.command(qwen.path)
                commands[FishModel(backend: .native, profile: .qwenBase)] = command
                commands[FishModel(backend: .native, profile: .qwenCustomVoice)] = command
            }
            let voxtral = contents.appendingPathComponent("Helpers/VoxtralNative.app/Contents/MacOS/VoxtralNativeWorker")
            if FileManager.default.isExecutableFile(atPath: voxtral.path) {
                if let team = FishServiceSigning.currentTeam() {
                    guard let requirement = FishServiceSigning.requirement(
                        identifier: "com.kellyjanderson.readAloud.VoxtralNativeWorker", team: team),
                        FishServiceSigning.satisfies(requirement, at: voxtral) else {
                        throw FishServiceFailure("installation_invalid", "The packaged Voxtral worker signature is invalid.")
                    }
                }
                let command = try Self.command(voxtral.path)
                commands[FishModel(backend: .native, profile: .voxtralFull)] = command
                commands[FishModel(backend: .native, profile: .voxtralFast)] = command
            }
            let moss = contents.appendingPathComponent("Helpers/MossNative.app/Contents/MacOS/MossNativeWorker")
            if FileManager.default.isExecutableFile(atPath: moss.path) {
                if let team = FishServiceSigning.currentTeam() {
                    guard let requirement = FishServiceSigning.requirement(
                        identifier: "com.kellyjanderson.readAloud.MossNativeWorker", team: team),
                        FishServiceSigning.satisfies(requirement, at: moss) else {
                        throw FishServiceFailure("installation_invalid", "The packaged MOSS worker signature is invalid.")
                    }
                }
                commands[FishModel(backend: .native, profile: .mossV15)] = try Self.command(moss.path)
            }
            workers = commands
        } else {
            guard arguments.count.isMultiple(of: 2) else { throw Self.invalidArguments }
            var options: [String: String] = [:]
            let keys = ["--mach-service", "--client-requirement", "--catalog", "--store",
                        "--native-worker", "--native-bf16", "--qwen-worker", "--qwen-hub", "--python-executable", "--python-script",
                        "--mlx-worker-directory", "--voxtral-worker", "--voxtral-model", "--moss-worker"]
            for index in stride(from: 0, to: arguments.count, by: 2) {
                let key = arguments[index]
                guard keys.contains(key), options[key] == nil else { throw Self.invalidArguments }
                options[key] = arguments[index + 1]
            }
            // Explicit worker paths and test peers belong only to diagnostic jobs.
            // The ordinary reader can look up only its sealed production name.
            guard let name = options["--mach-service"],
                  name.hasPrefix("com.kellyjanderson.readAloud.fish.qa"),
                  FishServiceSigning.validIdentifier(name),
                  let requirement = options["--client-requirement"],
                  let catalog = options["--catalog"], let store = options["--store"],
                  catalog.hasPrefix("/"), store.hasPrefix("/") else { throw Self.invalidArguments }
            self.name = name
            self.requirement = requirement
            self.catalog = Self.directory(catalog)
            self.store = Self.directory(store)
            if let hub = options["--qwen-hub"] {
                guard options["--qwen-worker"] != nil, hub.hasPrefix("/") else { throw Self.invalidArguments }
                qwenHub = Self.directory(hub)
            } else {
                qwenHub = defaultHub
            }
            if let model = options["--voxtral-model"] {
                guard options["--voxtral-worker"] != nil, model.hasPrefix("/") else { throw Self.invalidArguments }
                voxtralModel = Self.directory(model)
            } else {
                voxtralModel = defaultVoxtral
            }
            var workers: [FishModel: FishWorkerCommand] = [:]
            guard options["--native-bf16"] == nil ||
                    options["--native-bf16"] == "yes" && options["--native-worker"] != nil else {
                throw Self.invalidArguments
            }
            if let native = options["--native-worker"] {
                let command = try Self.command(native)
                workers[FishModel(backend: .native, profile: .fourBit)] = command
                workers[FishModel(backend: .native, profile: .eightBit)] = command
                if options["--native-bf16"] == "yes" {
                    workers[FishModel(backend: .native, profile: .bf16)] = command
                }
            }
            if let qwen = options["--qwen-worker"] {
                let command = try Self.command(qwen)
                workers[FishModel(backend: .native, profile: .qwenBase)] = command
                workers[FishModel(backend: .native, profile: .qwenCustomVoice)] = command
            }
            if let voxtral = options["--voxtral-worker"] {
                let command = try Self.command(voxtral)
                workers[FishModel(backend: .native, profile: .voxtralFull)] = command
                workers[FishModel(backend: .native, profile: .voxtralFast)] = command
            }
            if let moss = options["--moss-worker"] {
                workers[FishModel(backend: .native, profile: .mossV15)] = try Self.command(moss)
            }
            if let python = options["--python-executable"], let script = options["--python-script"],
               let directory = options["--mlx-worker-directory"], script.hasPrefix("/"), directory.hasPrefix("/") {
                guard FileManager.default.isReadableFile(atPath: script) else { throw Self.invalidArguments }
                let command = try Self.command(python, arguments: ["-I", script, directory])
                workers[FishModel(backend: .python, profile: .fourBit)] = command
                workers[FishModel(backend: .python, profile: .eightBit)] = command
                workers[FishModel(backend: .python, profile: .bf16)] = command
            }
            guard !workers.isEmpty else { throw Self.invalidArguments }
            self.workers = workers
        }
        var parsed: SecRequirement?
        guard FishServiceSigning.validIdentifier(name), !requirement.isEmpty,
              SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess else {
            throw Self.invalidArguments
        }
    }

    private static func executableURL() -> URL? {
        var capacity = UInt32(MAXPATHLEN)
        var path = [CChar](repeating: 0, count: Int(capacity))
        if _NSGetExecutablePath(&path, &capacity) != 0 {
            guard capacity <= 32 * UInt32(MAXPATHLEN) else { return nil }
            path = [CChar](repeating: 0, count: Int(capacity))
            guard _NSGetExecutablePath(&path, &capacity) == 0 else { return nil }
        }
        return URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
    }

    private static func clientRequirement(app: Bundle, identifier: String) -> String? {
        if let team = FishServiceSigning.currentTeam() {
            return FishServiceSigning.requirement(identifier: identifier, team: team)
        }
        return FishServiceSigning.adHocRequirement(at: app.bundleURL, verifyNestedCode: true)
    }

    private static func clientIdentifier(_ app: Bundle) -> String? {
        let identifier = app.object(forInfoDictionaryKey: "ReadAloudFishServiceClientIdentifier") as? String
            ?? "com.kellyjanderson.readAloud"
        return FishServiceSigning.validIdentifier(identifier) ? identifier : nil
    }

    private static func directory(_ path: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    private static func command(_ path: String, arguments: [String] = []) throws -> FishWorkerCommand {
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else {
            throw FishServiceFailure("installation_invalid", "An installed Fish worker is missing or invalid.")
        }
        return FishWorkerCommand(executable: URL(fileURLWithPath: path), arguments: arguments)
    }

    private static let invalidArguments = FishServiceFailure("installation_invalid",
        "Fish needs a registered Mach service, verified peer requirement, canonical model store and packaged worker.")
}

@main enum FishServiceMain {
    static func main() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            let location = try ServiceLocation(arguments: arguments)
            let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                "Library/Application Support/Read Aloud Fish Service", isDirectory: true)
            let receipts = support.appendingPathComponent(location.name, isDirectory: true)
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("FishService-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: scratch) }
            let catalog = try Data(contentsOf: location.catalog.appendingPathComponent("fish_drama_models.json"))
            let checksums = try Data(contentsOf: location.catalog.appendingPathComponent("fish_drama_model_checksums.json"))
            var manifests: [FishProfile: FishStoreManifest] = [:]
            for profile in Set(location.workers.keys.map(\.profile)) where profile.workerVerifiedName == nil {
                let manifest = try FishStoreManifest(modelID: profile.rawValue, models: catalog, checksums: checksums)
                guard manifest.repo == profile.repository, manifest.revision == profile.revision else {
                    throw FishServiceFailure("installation_invalid", "Fish service and packaged checkpoint catalog identities differ.")
                }
                manifests[profile] = manifest
            }
            let owner = FishService(configuration: FishServiceConfiguration(
                workers: location.workers, scratch: scratch,
                reservePerLease: 32_000_000,
                measure: FishMemorySample.measure(roots:), resolveModel: { [manifests] model, cancellation, report in
                    if let qwen = model.profile.qwen {
                        let snapshot = qwen.snapshot(inHub: location.qwenHub)
                        guard FileManager.default.isReadableFile(atPath: snapshot.path) else {
                            throw FishServiceFailure("model_missing", "Install the pinned \(qwen.name) snapshot in your local Hugging Face hub and retry.")
                        }
                        report(["stage": "modelVerification", "message": "Verifying the pinned \(qwen.name) files before loading."])
                        return snapshot
                    }
                    if model.profile == .voxtralFull || model.profile == .voxtralFast {
                        guard FileManager.default.isReadableFile(atPath: location.voxtralModel.path) else {
                            throw FishServiceFailure("model_missing", "Install the pinned Voxtral checkpoint at \(location.voxtralModel.path) and retry.")
                        }
                        report(["stage": "modelVerification", "message": "Verifying the pinned Voxtral files before loading."])
                        return location.voxtralModel
                    }
                    if model.profile == .mossV15 {
                        let home = FileManager.default.homeDirectoryForCurrentUser
                        let hub = MossNativeProfile.hub(in: home)
                        let codec = MossNativeProfile.codecSnapshot(in: hub)
                        let snapshots = [MossNativeProfile.modelSnapshot(in: hub), MossNativeProfile.installedModel(in: home)]
                        let manager = FileManager.default
                        guard manager.isReadableFile(atPath: codec.appendingPathComponent("config.json").path),
                              let checkpoint = snapshots.first(where: {
                                  manager.isReadableFile(atPath: $0.appendingPathComponent("config.json").path)
                              }) else {
                            throw FishServiceFailure("model_missing", "Install the pinned MOSS v1.5 checkpoint and audio tokenizer, then retry.")
                        }
                        report(["stage": "modelVerification", "message": "Verifying the pinned MOSS v1.5 model and codec."])
                        return checkpoint
                    }
                    guard let manifest = manifests[model.profile] else {
                        throw FishServiceFailure("installation_invalid", "The requested Fish checkpoint catalog is missing.")
                    }
                    let storeCancellation = FishStoreCancellation()
                    cancellation.install { storeCancellation.cancel() }
                    return try FishStore.openVerified(manifest: manifest, store: location.store, receipts: receipts,
                                                      cancellation: storeCancellation) { progress in
                        var fields: [String: Any] = ["stage": progress.stage, "message": progress.message]
                        if let completed = progress.completed { fields["completedUnits"] = completed }
                        if let total = progress.total { fields["totalUnits"] = total }
                        report(fields)
                    }.url
                }))
            let listener = NSXPCListener(machServiceName: location.name)
            listener.setConnectionCodeSigningRequirement(location.requirement)
            listener.delegate = owner
            listener.resume()
            withExtendedLifetime((owner, listener)) { RunLoop.current.run() }
        } catch let failure as FishServiceFailure {
            NSLog("Read Aloud Fish Service: %@", failure.message)
            exit(EX_CONFIG)
        } catch {
            NSLog("Read Aloud Fish Service: Could not initialize the packaged runtime: %@", error.localizedDescription)
            exit(EX_CONFIG)
        }
    }
}
