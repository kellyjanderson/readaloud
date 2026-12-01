import Foundation

@main enum FixtureWorker {
    static func main() throws {
        let output = FileHandle.standardOutput
        let render = DispatchQueue(label: "fixture.render")
        let lock = NSLock()
        var token: String?
        var cancelled = false
        var resident: String?

        func record(_ event: String, _ model: String) throws {
            guard CommandLine.arguments.count == 2 else { return }
            let descriptor = open(CommandLine.arguments[1], O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR)
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try file.write(contentsOf: Data("\(event) \(model) \(getpid())\n".utf8))
        }

        nonisolated func emit(_ frame: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: frame)
            data.append(10)
            try output.write(contentsOf: data)
        }

        while let line = readLine() {
            let command = (try JSONSerialization.jsonObject(with: Data(line.utf8))) as! [String: Any]
            switch command["op"] as? String {
            case "load":
                let model = command["modelId"] as! String
                let pins = [
                    "qwen3_tts_base_1_7b": "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-bf16@a6eb4f68e4b056f1215157bb696209bc82a6db48",
                    "qwen3_tts_1_7b": "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16@52f4770fd9726457eae3d3b6aa92047a25a10776",
                    "fish_drama3_4bit": "mlx-community/fish-audio-drama-3-4bit@2b0c8028998533972e77359cce56b8bf1c5d6d4a",
                    "fish_drama3_8bit": "mlx-community/fish-audio-drama-3-8bit@fedc7cc92bab5a180709cbaae6208d10b390bb97",
                    "voxtral_4b": "mlx-community/Voxtral-4B-TTS-2603-mlx-bf16@dd85c02adbae551f5bb29ded35ee60ccdfb90927",
                    "voxtral_4b_fast": "mlx-community/Voxtral-4B-TTS-2603-mlx-bf16@dd85c02adbae551f5bb29ded35ee60ccdfb90927",
                ]
                guard resident == nil, let pin = pins[model], command["checkpoint"] as? String == pin else {
                    try emit(["ok": false, "message": "Wrong fixture identity."])
                    continue
                }
                resident = model
                try record("load", model)
                if command["reportProgress"] as? Bool == true {
                    try emit(["type": "progress", "stage": "modelVerification", "completedUnits": 12, "totalUnits": 24])
                    Thread.sleep(forTimeInterval: 0.15)
                    try emit(["type": "progress", "stage": "modelLoading"])
                }
                Thread.sleep(forTimeInterval: 0.15)
                if model == "voxtral_4b_fast" {
                    try emit(["type": "progress", "stage": "modelQuantization", "completedUnits": 16, "totalUnits": 208])
                    Thread.sleep(forTimeInterval: 0.15)
                    try emit(["type": "progress", "stage": "modelQuantization", "completedUnits": 208, "totalUnits": 208])
                    let wrong = (command["modelDirectory"] as? String)?.hasSuffix("_invalid") == true
                    try emit(["ok": true, "quantizationBits": wrong ? 0 : 4,
                              "quantizationGroupSize": 64, "quantizationMode": "affine"])
                } else {
                    try emit(["ok": true])
                }
            case "synthesize":
                if resident == "qwen3_tts_1_7b" {
                    guard command["voiceId"] as? String == "Vivian", command["referenceText"] == nil,
                          command["referenceAudioPath"] == nil else {
                        try emit(["ok": false, "message": "Wrong fixture preset."])
                        continue
                    }
                }
                if resident == "voxtral_4b" || resident == "voxtral_4b_fast",
                   command["referenceAudioPath"] != nil || command["referenceText"] != nil {
                    try emit(["ok": false, "message": "Voxtral can only receive a preset."])
                    continue
                }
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
                if let resident { try record("unload", resident) }
                try emit(["ok": true])
                return
            default:
                try emit(["ok": false, "message": "Unexpected fixture command."])
            }
        }
    }
}
