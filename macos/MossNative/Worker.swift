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
    private var model: MossTTSModel?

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
                send(["ok": false, "message": "Unknown MOSS worker command"])
                return true
            }
            guard current == nil else {
                send(["ok": false, "message": "A MOSS request is active"])
                return true
            }
            idle.enter()
            current = (command.renderToken, Task.detached { [self] in
                let failure: String?
                do {
                    if command.op == "load" {
                        try await load(command)
                    } else {
                        try await render(command)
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
        guard model == nil, command.modelId == MossNativeProfile.modelID,
              command.checkpoint == MossNativeProfile.checkpoint,
              let path = command.modelDirectory, path.hasPrefix("/"),
              let limit = command.memoryLimitBytes, limit >= MossNativeProfile.coldMemoryBytes else {
            throw MossWorkerError("Expected the pinned MOSS v1.5 checkpoint and at least 35 GB of admitted memory.")
        }
        Memory.memoryLimit = MossNativeProfile.coldMemoryBytes
        Memory.cacheLimit = 512 * 1024 * 1024
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let scratch = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let privateCopy = try MossSnapshot.stage(from: folder,
            home: FileManager.default.homeDirectoryForCurrentUser, in: scratch) { completed, total in
                if command.reportProgress == true {
                    self.send(["type": "progress", "stage": "modelVerification",
                               "completedUnits": completed, "totalUnits": total])
                }
            }
        defer { try? FileManager.default.removeItem(at: privateCopy) }
        try Task.checkCancellation()
        if command.reportProgress == true {
            send(["type": "progress", "stage": "modelLoading"])
        }
        // The staged codec is loaded by this API. The private directory contains
        // both verified weights sets and every input to the text tokenizer.
        let loaded = try await MossTTSModel.fromModelDirectory(privateCopy)
        try Task.checkCancellation()
        guard loaded.config.modelType == "moss_tts_delay", loaded.config.nVQ == 32,
              loaded.sampleRate == 24_000, loaded.audioTokenizer != nil else {
            throw MossWorkerError("The MOSS v1.5 model or codec has an unexpected format.")
        }
        model = loaded
    }

    private func render(_ command: Command) async throws {
        guard let model, let token = command.renderToken, !token.isEmpty, token.utf8.count <= 256,
              let text = command.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= 16 * 1024,
              let path = command.referenceAudioPath, path.hasPrefix("/"),
              let transcript = command.referenceText, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              transcript.utf8.count <= 16 * 1024 else {
            throw MossWorkerError("MOSS requires bounded text and the selected voice's reference audio and transcript.")
        }
        let scratch = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
        let referenceURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard referenceURL.path.hasPrefix(scratch.path + "/") else {
            throw MossWorkerError("The MOSS reference is outside the service's private scratch directory.")
        }
        let referenceFile = try AVAudioFile(forReading: referenceURL)
        let duration = Double(referenceFile.length) / referenceFile.fileFormat.sampleRate
        guard duration.isFinite, (0.15...30).contains(duration) else {
            throw MossWorkerError("MOSS reference audio must be 0.15 to 30 seconds long.")
        }
        try Task.checkCancellation()
        let (_, reference) = try loadAudioArray(from: referenceURL, sampleRate: model.sampleRate)
        let parameters = GenerateParameters(maxTokens: 512, temperature: 1.7, topP: 0.8,
                                            topK: 25, repetitionPenalty: 1)
        // The reader's Python MOSS route conditions on reference audio in
        // generation mode. Supplying refText to Swift would select continuation.
        let generated = try await model.generate(text: text, voice: nil, refAudio: reference,
            refText: nil, language: try Self.languageName(command.language), generationParameters: parameters)
        try Task.checkCancellation()
        let samples = generated.asArray(Float.self)
        guard !samples.isEmpty, samples.count <= 512 * 1_920, samples.allSatisfy(\.isFinite) else {
            throw MossWorkerError("MOSS returned empty, oversized, or invalid PCM.")
        }
        for start in stride(from: 0, to: samples.count, by: 4096) {
            try Task.checkCancellation()
            let end = min(samples.count, start + 4096)
            let pcm = samples[start..<end].map {
                Int16(clamping: Int((min(1, max(-1, $0)) * 32768).rounded())).littleEndian
            }
            send(["type": "pcm", "sampleRate": model.sampleRate, "channels": 1,
                  "pcm": pcm.withUnsafeBytes { Data($0).base64EncodedString() }])
        }
    }

    private static let languages: [Substring: String] = [
        "ar": "Arabic", "cs": "Czech", "da": "Danish", "de": "German",
        "el": "Greek", "en": "English", "es": "Spanish", "fa": "Persian",
        "fi": "Finnish", "fr": "French", "he": "Hebrew", "hi": "Hindi",
        "hu": "Hungarian", "it": "Italian", "ja": "Japanese", "ko": "Korean",
        "mk": "Macedonian", "ms": "Malay", "nl": "Dutch", "pl": "Polish",
        "pt": "Portuguese", "ro": "Romanian", "ru": "Russian", "sv": "Swedish",
        "sw": "Swahili", "th": "Thai", "tl": "Tagalog", "tr": "Turkish",
        "vi": "Vietnamese", "yue": "Cantonese", "zh": "Chinese",
    ]

    private static func languageName(_ locale: String?) throws -> String {
        if let code = (locale ?? "en").lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" }).first,
           let language = languages[code] {
            return language
        }
        throw MossWorkerError("Unsupported MOSS v1.5 render language.")
    }

    func stop(acknowledge: Bool) {
        state.withLock { current?.1.cancel() }
        guard idle.wait(timeout: .now() + 8) == .success else { _exit(75) }
        if acknowledge { send(["ok": true]) }
    }
}

@main
private enum MossNativeMain {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        // SDK diagnostics may go to stdout; preserve a separate reply descriptor.
        let descriptor = dup(STDOUT_FILENO)
        guard descriptor >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { _exit(74) }
        let worker = ResidentWorker(protocolOutput: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
        while let line = readLine() {
            guard line.utf8.count <= 128 * 1024,
                  let command = try? JSONDecoder().decode(Command.self, from: Data(line.utf8)) else {
                worker.send(["ok": false, "message": "Invalid MOSS worker command"])
                continue
            }
            if !worker.handle(command) { worker.stop(acknowledge: true); return }
        }
        worker.stop(acknowledge: false)
    }
}
