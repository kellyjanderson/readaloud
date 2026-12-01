import Darwin
import Foundation
import MLX
import MLXAudioCore
import MLXAudioTTS

private struct Command: Decodable, Sendable {
    let op: String
    let modelId: String?
    let checkpoint: String?
    let quantizationBits: Int?
    let modelDirectory: String?
    let memoryLimitBytes: Int?
    let reportProgress: Bool?
    let renderToken: String?
    let voiceId: String?
    let text: String?
}

// The service owns admission, timeout and stale frame rejection. One detached
// task owns the model and writes PCM synchronously. Stdin can cancel its
// exact render token. There is no queue of pending load or render commands.
private final class ResidentWorker: @unchecked Sendable {
    private let responses: FileHandle
    private let state = NSLock()
    private let output = NSLock()
    private let idle = DispatchGroup()
    private var current: (token: String?, task: Task<Void, Never>)?
    private var model: VoxtralTTSModel?

    init(responses: FileHandle) {
        self.responses = responses
    }

    func send(_ fields: [String: Any]) {
        output.withLock {
            do {
                var bytes = try JSONSerialization.data(withJSONObject: fields)
                bytes.append(10)
                try responses.write(contentsOf: bytes)
            } catch { _exit(EX_IOERR) }
        }
    }

    func handle(_ command: Command) -> Bool {
        state.withLock {
            switch command.op {
            case "cancel":
                if let token = command.renderToken, current?.token == token {
                    current?.task.cancel()
                }
                return true
            case "shutdown":
                current?.task.cancel()
                return false
            case "load", "synthesize":
                break
            default:
                send(["ok": false, "message": "Unknown Voxtral worker command."])
                return true
            }
            guard current == nil else {
                send(["ok": false, "message": "A Voxtral request is active."])
                return true
            }
            idle.enter()
            current = (command.renderToken, Task.detached { [self] in
                let result: Result<[String: Any], Error>
                do {
                    if command.op == "load" {
                        result = .success(try await load(command))
                    } else {
                        try render(command)
                        result = .success([:])
                    }
                } catch {
                    result = .failure(error)
                }
                state.withLock {
                    if Task.isCancelled {
                        send(["ok": false, "message": "Cancelled"])
                    } else {
                        switch result {
                        case .success(var fields):
                            fields["ok"] = true
                            fields["peakMemoryBytes"] = Memory.peakMemory
                            send(fields)
                        case .failure(let error):
                            send(["ok": false, "message": error.localizedDescription])
                        }
                    }
                    current = nil
                    idle.leave()
                }
            })
            return true
        }
    }

    private func load(_ command: Command) async throws -> [String: Any] {
        let profile = VoxtralFullNativeProfile.self
        let fast = command.modelId == VoxtralFastNativeProfile.modelID
        let bits = fast ? VoxtralFastNativeProfile.bits : 0
        guard model == nil, command.modelId == profile.modelID || fast,
              (command.quantizationBits ?? bits) == bits,
              command.checkpoint == profile.checkpoint || command.checkpoint == profile.revision,
              let path = command.modelDirectory, path.hasPrefix("/"),
              let limit = command.memoryLimitBytes, (1...100_000_000_000).contains(limit) else {
            throw VoxtralWorkerError("Expected a supported Voxtral profile, its verified checkpoint and an admitted memory limit.")
        }
        let scratch = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let directory = try VoxtralFullSnapshot.stage(
            from: URL(fileURLWithPath: path, isDirectory: true), in: scratch
        ) { complete, total in
            if command.reportProgress == true {
                send(["type": "progress", "stage": "modelVerification",
                      "completedUnits": complete, "totalUnits": total])
            }
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        try Task.checkCancellation()
        if command.reportProgress == true {
            send(["type": "progress", "stage": "modelLoading"])
        }
        Memory.memoryLimit = limit
        let loaded = try await VoxtralTTSModel.fromModelDirectory(directory)
        guard loaded.sampleRate == profile.sampleRate, Set(loaded.availableVoices) == profile.presetVoices else {
            throw VoxtralWorkerError("The loaded Voxtral checkpoint has an unexpected sample rate or preset catalog.")
        }
        try loaded.prepareReadAloudPresets()
        try Task.checkCancellation()
        var diagnostics: [String: Any] = ["quantizationBits": bits]
        if fast {
            let layers = try VoxtralFastQuantization.apply(to: loaded) { complete, total in
                if command.reportProgress == true {
                    send(["type": "progress", "stage": "modelQuantization",
                          "completedUnits": complete, "totalUnits": total])
                }
            }
            diagnostics["quantizationGroupSize"] = VoxtralFastNativeProfile.groupSize
            diagnostics["quantizationMode"] = "affine"
            diagnostics["quantizedModules"] = layers
        }
        diagnostics["activeMemoryBytes"] = Memory.activeMemory
        model = loaded
        return diagnostics
    }

    private func render(_ command: Command) throws {
        guard let model, let token = command.renderToken, !token.isEmpty, token.utf8.count <= 256,
              let text = command.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= 8192, let voice = command.voiceId, model.availableVoices.contains(voice) else {
            throw VoxtralWorkerError("Voxtral requires bounded text and a known preset voice.")
        }
        var frames = 0
        try model.renderReadAloudPreset(text: text, voice: voice) { chunk in
            let samples = chunk.asArray(Float.self)
            for start in stride(from: 0, to: samples.count, by: 4096) {
                try Task.checkCancellation()
                let end = min(samples.count, start + 4096)
                let pcm = try samples[start..<end].map { sample -> Int16 in
                    guard sample.isFinite else { throw VoxtralWorkerError("Invalid Voxtral PCM sample.") }
                    return Int16(clamping: Int((min(1, max(-1, sample)) * 32768).rounded())).littleEndian
                }
                send(["type": "pcm", "sampleRate": model.sampleRate, "channels": 1,
                      "pcm": pcm.withUnsafeBytes { Data($0).base64EncodedString() }])
            }
            frames += samples.count
        }
        guard frames > 0 else { throw VoxtralWorkerError("Voxtral returned empty audio.") }
    }

    func stop(acknowledge: Bool) {
        state.withLock { current?.task.cancel() }
        guard idle.wait(timeout: .now() + 8) == .success else { _exit(EX_TEMPFAIL) }
        if acknowledge { send(["ok": true]) }
    }
}

@main
private enum VoxtralNativeMain {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let descriptor = dup(STDOUT_FILENO)
        guard descriptor >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { _exit(EX_IOERR) }
        let worker = ResidentWorker(responses: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
        while let line = readLine() {
            guard line.utf8.count <= 32 * 1024,
                  let command = try? JSONDecoder().decode(Command.self, from: Data(line.utf8)) else {
                worker.send(["ok": false, "message": "Invalid Voxtral worker command."])
                continue
            }
            if !worker.handle(command) { worker.stop(acknowledge: true); return }
        }
        worker.stop(acknowledge: false)
    }
}
