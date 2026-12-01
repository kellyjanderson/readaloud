import Foundation

struct FishWorkerCommand {
    let executable: URL
    let arguments: [String]
}

struct FishPCM {
    let data: Data
    let rate: Int
    let channels: Int

    init(_ fields: [String: Any]) throws {
        guard let encoded = fields["pcm"] as? String, let data = Data(base64Encoded: encoded),
              let rate = fields["sampleRate"] as? Int, (8000...192000).contains(rate),
              let channels = fields["channels"] as? Int, (1...2).contains(channels),
              !data.isEmpty, data.count % (channels * 2) == 0, data.count <= 4096 * channels * 2 else {
            throw FishServiceFailure("backend_restarted", "The Fish worker returned an invalid PCM block.")
        }
        self.data = data
        self.rate = rate
        self.channels = channels
    }
}

/// One blocking I/O lane owns the pipe and its read buffer. The service state
/// lane may send signals through Process and receives only bounded messages.
final class FishServiceWorker {
    let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var pending = Data()
    private let writer = NSLock()

    init(_ command: FishWorkerCommand, scratch: URL, exited: @escaping () -> Void) throws {
        process.executableURL = command.executable
        process.arguments = command.arguments
        process.currentDirectoryURL = scratch
        process.environment = [
            "PATH": "/usr/bin:/bin",
            "HF_HUB_OFFLINE": "1",
            "TRANSFORMERS_OFFLINE": "1",
            "PYTHONNOUSERSITE": "1",
            "TMPDIR": scratch.path,
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        process.terminationHandler = { _ in exited() }
        try process.run()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    func write(_ command: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: command)
        data.append(10)
        try writer.withLock { try input.fileHandleForWriting.write(contentsOf: data) }
    }

    @discardableResult
    func exchange(_ command: [String: Any], sent: () -> Void = {},
                  receive: ([String: Any]) throws -> Void = { _ in }) throws -> [String: Any] {
        try write(command)
        sent()
        while true {
            let line = try nextLine()
            guard let frame = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                throw brokenPipe
            }
            if let ok = frame["ok"] as? Bool {
                if ok { return frame }
                throw FishServiceFailure("worker_refused",
                    String((frame["message"] as? String ?? "The Fish worker refused the operation.").prefix(2048)))
            }
            try receive(frame)
        }
    }

    private func nextLine() throws -> Data {
        while true {
            if let newline = pending.firstIndex(of: 10) {
                let line = Data(pending[..<newline])
                pending.removeSubrange(...newline)
                return line
            }
            guard pending.count < 64 * 1024 else { throw brokenPipe }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let descriptor = output.fileHandleForReading.fileDescriptor
            let count = bytes.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count == -1 && errno == EINTR { continue }
            guard count > 0 else { throw brokenPipe }
            pending.append(contentsOf: bytes.prefix(count))
        }
    }

    private var brokenPipe: FishServiceFailure {
        FishServiceFailure("backend_restarted", "The Fish worker stopped responding. Reopen the model to continue.")
    }
}
