import AudioCommon
import Darwin
import FishAudioTTS
import Foundation
import MLX

private struct WorkerError: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

// One owner writes bounded commands to stdin. A separate task renders so a
// token-matched cancel can interrupt inference while the model stays resident.
private final class ResidentWorker {
    private let state = NSLock()
    private let output = NSLock()
    private let idle = DispatchGroup()
    private var model: FishAudioDrama3Model?
    private var current: (String, Task<Void, Never>)?
    private static let revision = "2b0c8028998533972e77359cce56b8bf1c5d6d4a"

    func send(_ object: [String: Any]) {
        output.lock()
        defer { output.unlock() }
        do {
            var line = try JSONSerialization.data(withJSONObject: object)
            line.append(10)
            try FileHandle.standardOutput.write(contentsOf: line)
        } catch { _exit(74) } // Owner closed its read end.
    }

    func command(_ input: [String: Any]) -> Bool {
        let op = input["op"] as? String
        state.lock()
        defer { state.unlock() }
        if op == "cancel" {
            if let token = input["renderToken"] as? String, current?.0 == token {
                current?.1.cancel()
            }
            return true
        }
        if op == "shutdown" {
            current?.1.cancel()
            return false
        }
        guard current == nil else {
            send(["ok": false, "message": "A Fish request is active"])
            return true
        }
        let token = input["renderToken"] as? String ?? ""
        idle.enter()
        let task = Task.detached { [self] in
            let reply: [String: Any]
            do {
                switch op {
                case "load":
                    guard model == nil, input["modelId"] as? String == "fish_drama3_4bit",
                          let checkpoint = input["checkpoint"] as? String,
                          [Self.revision, FishAudioDrama3Model.defaultModelId + "@" + Self.revision].contains(checkpoint),
                          let path = input["modelDirectory"] as? String, path.hasPrefix("/"),
                          let limit = input["memoryLimitBytes"] as? Int, limit > 0, limit <= 100_000_000_000
                    else { throw WorkerError("Expected the verified 4-bit pin and an admitted memory limit") }
                    Memory.memoryLimit = limit
                    model = try await FishAudioDrama3Model.fromBundle(URL(fileURLWithPath: path))
                case "synthesize":
                    guard !token.isEmpty, let model, let text = input["text"] as? String,
                          !text.isEmpty, text.utf8.count <= 64 * 1024
                    else { throw WorkerError("Missing loaded model, render identity or bounded text") }
                    try await render(model, text: text, input: input)
                default: throw WorkerError("Unknown Fish worker command")
                }
                reply = ["ok": true]
            } catch {
                reply = ["ok": false, "message": Task.isCancelled ? "Cancelled" : error.localizedDescription]
            }
            finish(reply)
        }
        current = (token, task)
        return true
    }

    private func finish(_ reply: [String: Any]) {
        state.lock()
        current = nil
        send(reply)
        idle.leave()
        state.unlock()
    }

    private func render(_ model: FishAudioDrama3Model, text: String, input: [String: Any]) async throws {
        let emit: (AudioChunk) async throws -> Void = { chunk in
            for start in stride(from: 0, to: chunk.samples.count, by: 4096) {
                try Task.checkCancellation()
                let end = min(chunk.samples.count, start + 4096)
                let pcm = try chunk.samples[start..<end].map { sample -> Int16 in
                    guard sample.isFinite else { throw WorkerError("Invalid Fish audio sample") }
                    return Int16(clamping: Int((min(1, max(-1, sample)) * 32768).rounded())).littleEndian
                }
                self.send(["type": "pcm", "sampleRate": chunk.sampleRate, "channels": 1,
                           "pcm": pcm.withUnsafeBytes { Data($0).base64EncodedString() }])
            }
        }
        let path = input["referenceAudioPath"] as? String ?? ""
        let transcript = input["referenceText"] as? String ?? ""
        if path.isEmpty && transcript.isEmpty {
            try await model.generateStreaming(text: text, onChunk: emit)
        } else {
            guard !path.isEmpty, !transcript.isEmpty else { throw WorkerError("Incomplete Fish voice reference") }
            let samples = try AudioFileLoader.load(url: URL(fileURLWithPath: path), targetSampleRate: model.sampleRate)
            try await model.generateStreaming(text: text, referenceAudio: samples,
                referenceSampleRate: model.sampleRate, referenceText: transcript, onChunk: emit)
        }
    }

    func stop(acknowledge: Bool) {
        state.lock()
        current?.1.cancel()
        state.unlock()
        guard idle.wait(timeout: .now() + 8) == .success else { _exit(75) }
        if acknowledge { send(["ok": true]) }
    }
}

@main
private enum FishWorkerMain {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let worker = ResidentWorker()
        while let line = readLine() {
            guard line.utf8.count <= 1024 * 1024,
                  let command = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            else { worker.send(["ok": false, "message": "Invalid worker command"]); continue }
            if !worker.command(command) { worker.stop(acknowledge: true); return }
        }
        worker.stop(acknowledge: false)
    }
}
