import AVFoundation
import Darwin
import Foundation
import MLX
import MLXAudioCore
import MLXAudioTTS

private struct Command: Decodable, Sendable {
    let op: String
    let modelId: String?
    let checkpoint: String?
    let modelDirectory: String?
    let memoryLimitBytes: Int?
    let reportProgress: Bool?
    let renderToken: String?
    let voiceId: String?
    let referenceAudioPath: String?
    let referenceText: String?
    let language: String?
    let text: String?
}

// The authenticated service owns admission and timeout. This process accepts
// one command at a time. The detached task owns model and PCM, while stdin
// consumes token-matched cancellation. No pending render queue is retained.
private final class ResidentWorker: @unchecked Sendable {
    private let protocolOutput: FileHandle
    private let state = NSLock()
    private let output = NSLock()
    private let idle = DispatchGroup()
    private var current: (String?, Task<Void, Never>)?
    private var loadedModel: (profile: QwenNativeProfile, model: Qwen3TTSModel)?

    init(protocolOutput: FileHandle) {
        self.protocolOutput = protocolOutput
    }

    func send(_ fields: [String: Any]) {
        output.withLock {
            do {
                var bytes = try JSONSerialization.data(withJSONObject: fields)
                bytes.append(10)
                try protocolOutput.write(contentsOf: bytes)
            } catch { _exit(74) }
        }
    }

    func handle(_ command: Command) -> Bool {
        state.withLock {
            switch command.op {
            case "cancel":
                if let token = command.renderToken, current?.0 == token {
                    current?.1.cancel()
                }
                return true
            case "shutdown":
                current?.1.cancel()
                return false
            case "load", "synthesize":
                break
            default:
                send(["ok": false, "message": "Unknown Qwen worker command"])
                return true
            }
            guard current == nil else {
                send(["ok": false, "message": "A Qwen request is active"])
                return true
            }
            idle.enter()
            current = (command.renderToken, Task.detached { [self] in
                let failure: String?
                do {
                    if command.op == "load" {
                        try await load(command)
                    } else {
                        try render(command)
                    }
                    failure = nil
                } catch {
                    failure = error.localizedDescription
                }
                state.withLock {
                    if Task.isCancelled {
                        send(["ok": false, "message": "Cancelled"])
                    } else if let failure {
                        send(["ok": false, "message": failure])
                    } else {
                        send(["ok": true, "peakMemoryBytes": Memory.peakMemory])
                    }
                    current = nil
                    idle.leave()
                }
            })
            return true
        }
    }

    private func load(_ command: Command) async throws {
        guard loadedModel == nil,
              let profile = command.modelId.flatMap(QwenNativeProfile.init(rawValue:)),
              command.checkpoint == profile.checkpoint || command.checkpoint == profile.revision,
              let path = command.modelDirectory, path.hasPrefix("/"),
              let limit = command.memoryLimitBytes, limit > 0, limit <= 100_000_000_000 else {
            throw QwenWorkerError("Expected a verified Qwen bf16 profile pin and an admitted memory limit.")
        }
        Memory.memoryLimit = limit
        let scratch = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let progress: ((Int, Int) -> Void)? = command.reportProgress == true ? { completed, total in
            self.send(["type": "progress", "stage": "modelVerification",
                       "completedUnits": completed, "totalUnits": total])
        } : nil
        let loaded = try await QwenSnapshot.withVerifiedCopy(
            of: URL(fileURLWithPath: path, isDirectory: true), profile: profile,
            in: scratch, onProgress: progress
        ) { directory in
            try Task.checkCancellation()
            if command.reportProgress == true {
                self.send(["type": "progress", "stage": "modelLoading"])
            }
            return try await Qwen3TTSModel.fromModelDirectory(directory)
        }
        try Task.checkCancellation()
        guard loaded.sampleRate == 24_000 else { throw QwenWorkerError("Unexpected \(profile.name) sample rate.") }
        loadedModel = (profile, loaded)
    }

    private func render(_ command: Command) throws {
        guard let (profile, model) = loadedModel,
              let token = command.renderToken, !token.isEmpty, token.utf8.count <= 256,
              let text = command.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= 16 * 1024 else {
            throw QwenWorkerError("Qwen requires bounded text and a render token.")
        }
        let language = try Self.languageName(command.language)
        let maxTokens = 2048
        var frames = 0
        var pcmError: Error?
        let onAudio: (MaterializedArray) -> Void = { [self] chunk in
            guard pcmError == nil, !Task.isCancelled else { return }
            do {
                let samples = chunk.asArray(Float.self)
                frames += samples.count
                for start in stride(from: 0, to: samples.count, by: 4096) {
                    try Task.checkCancellation()
                    let end = min(samples.count, start + 4096)
                    let pcm = try samples[start..<end].map { sample -> Int16 in
                        guard sample.isFinite else { throw QwenWorkerError("Invalid Qwen PCM sample.") }
                        return Int16(clamping: Int((min(1, max(-1, sample)) * 32768).rounded())).littleEndian
                    }
                    self.send(["type": "pcm", "sampleRate": model.sampleRate, "channels": 1,
                          "pcm": pcm.withUnsafeBytes { Data($0).base64EncodedString() }])
                }
            } catch { pcmError = error }
        }
        let ended: Bool
        switch profile {
        case .base:
            guard let path = command.referenceAudioPath, path.hasPrefix("/"),
                  let transcript = command.referenceText,
                  !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  transcript.utf8.count <= 16 * 1024 else {
                throw QwenWorkerError("Qwen Base requires the selected voice's audio and transcript.")
            }
            let referenceURL = URL(fileURLWithPath: path)
            let referenceFile = try AVAudioFile(forReading: referenceURL)
            let duration = Double(referenceFile.length) / referenceFile.fileFormat.sampleRate
            guard duration.isFinite, (0.15...30).contains(duration) else {
                throw QwenWorkerError("Qwen Base reference must contain 0.15 to 30 seconds of audio.")
            }
            try Task.checkCancellation()
            let (_, audio) = try loadAudioArray(from: referenceURL, sampleRate: model.sampleRate)
            let generated = try model.renderReadAloudReference(
                text: text, audio: audio, transcript: transcript, language: language,
                maxTokens: maxTokens, onAudio: onAudio
            )
            ended = generated > 0 && generated < maxTokens
        case .customVoice:
            guard let voice = command.voiceId, QwenNativeProfile.customSpeakers.contains(voice),
                  command.referenceAudioPath == nil, command.referenceText == nil else {
                throw QwenWorkerError("Qwen CustomVoice requires a known preset with no reference audio or transcript.")
            }
            ended = try model.renderReadAloudPreset(
                text: text, voice: voice, language: language, maxTokens: maxTokens, onAudio: onAudio
            )
        }
        if let pcmError { throw pcmError }
        guard frames > 0, ended else {
            throw QwenWorkerError("\(profile.name) returned empty audio or reached the token limit before speech ended.")
        }
    }

    private static func languageName(_ locale: String?) throws -> String {
        let code = (locale ?? "en").lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" }).first
        let languages: [Substring: String] = [
            "en": "english", "zh": "chinese", "ja": "japanese", "ko": "korean",
            "fr": "french", "es": "spanish", "de": "german", "it": "italian",
            "pt": "portuguese", "ru": "russian",
        ]
        guard let code, let language = languages[code] else {
            throw QwenWorkerError("Unsupported Qwen render language.")
        }
        return language
    }

    func stop(acknowledge: Bool) {
        state.withLock { current?.1.cancel() }
        guard idle.wait(timeout: .now() + 8) == .success else { _exit(75) }
        if acknowledge { send(["ok": true]) }
    }
}

@main
private enum QwenNativeMain {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        // The Qwen SDK logs loading diagnostics to stdout. Reserve a dedicated
        // descriptor for replies before redirecting those diagnostics to stderr.
        let descriptor = dup(STDOUT_FILENO)
        guard descriptor >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { _exit(74) }
        let worker = ResidentWorker(protocolOutput: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
        while let line = readLine() {
            guard line.utf8.count <= 128 * 1024,
                  let command = try? JSONDecoder().decode(Command.self, from: Data(line.utf8)) else {
                worker.send(["ok": false, "message": "Invalid Qwen worker command"])
                continue
            }
            if !worker.handle(command) { worker.stop(acknowledge: true); return }
        }
        worker.stop(acknowledge: false)
    }
}
