import Foundation

@main enum FixtureWorker {
    static func main() throws {
        let output = FileHandle.standardOutput
        let render = DispatchQueue(label: "fixture.render")
        let lock = NSLock()
        var token: String?
        var cancelled = false

        nonisolated func emit(_ frame: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: frame)
            data.append(10)
            try output.write(contentsOf: data)
        }

        while let line = readLine() {
            let command = (try JSONSerialization.jsonObject(with: Data(line.utf8))) as! [String: Any]
            switch command["op"] as? String {
            case "load":
                Thread.sleep(forTimeInterval: 0.15)
                try emit(["ok": true])
            case "synthesize":
                let requestToken = command["renderToken"] as! String
                let text = command["text"] as! String
                lock.withLock { token = requestToken; cancelled = false }
                render.async {
                    if text == "crash" { exit(93) }
                    let marker = text.utf8.first!
                    let block = Data(repeating: marker, count: 8192).base64EncodedString()
                    let count = text == "full" ? 1100 : 2
                    for _ in 0..<count {
                        if lock.withLock({ cancelled }) { break }
                        try! emit(["type": "pcm", "sampleRate": 44100, "channels": 1, "pcm": block])
                        if text == "cancel" { Thread.sleep(forTimeInterval: 0.2) }
                    }
                    let didCancel = lock.withLock { () -> Bool in
                        token = nil
                        return cancelled
                    }
                    try! emit(didCancel ? ["ok": false, "message": "Cancelled"] : ["ok": true])
                }
            case "cancel":
                lock.withLock {
                    if token == command["renderToken"] as? String { cancelled = true }
                }
            case "shutdown":
                try emit(["ok": true])
                return
            default:
                try emit(["ok": false, "message": "Unexpected fixture command."])
            }
        }
    }
}
