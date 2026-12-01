import Foundation

private func check(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("Fish service test failed: \(message)\n", stderr)
        exit(1)
    }
}

private final class Client {
    private let xpc: NSXPCConnection
    private(set) var lease: [String: Any] = [:]

    init(_ endpoint: NSXPCListenerEndpoint) {
        xpc = NSXPCConnection(listenerEndpoint: endpoint)
        xpc.remoteObjectInterface = NSXPCInterface(with: FishServiceProtocol.self)
        xpc.resume()
    }

    func close() { xpc.invalidate() }

    func open(version: Int = 1, backend: String = "native", profile: FishProfile = .fourBit,
              checkpoint: String? = nil) throws -> [String: Any] {
        let reply = try call("open", ["protocolVersion": version, "backend": backend,
            "modelId": profile.rawValue, "checkpoint": checkpoint ?? profile.revision])
        if reply["sessionId"] != nil {
            lease = reply.filter { ["sessionId", "generation", "modelIdentity"].contains($0.key) }
        }
        return reply
    }

    func status() throws -> [String: Any] { try call("status") }

    func submit(_ text: String, id: String, revision: Int = 1) throws -> [String: Any] {
        try call("submit", ["requestId": id, "revision": revision, "text": text,
            "referenceText": "reference", "voiceId": "example", "priority": "playback",
            "referenceAudio": Data("RIFF0000WAVE".utf8)])
    }

    func pull(_ id: String, frames: Int = 1000, revision: Int = 1) throws -> [String: Any] {
        try call("pull", ["requestId": id, "revision": revision, "maxFrames": frames])
    }

    func call(_ method: String, _ arguments: [String: Any] = [:]) throws -> [String: Any] {
        var request = lease.merging(arguments) { _, new in new }
        request["method"] = method
        let signal = DispatchSemaphore(value: 0)
        var response: Result<Data, Error>?
        let proxy = xpc.remoteObjectProxyWithErrorHandler {
            response = .failure($0)
            signal.signal()
        } as! FishServiceProtocol
        proxy.exchange(try FishServiceWire.encode(request)) {
            response = .success($0)
            signal.signal()
        }
        check(signal.wait(timeout: .now() + 4) == .success, "\(method) timed out")
        return try FishServiceWire.decode(response!.get())
    }
}

@main enum OwnerTest {
    static func main() throws {
        let workerURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let scratch = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let pressure = NSLock()
        var refused = false
        let workerCommand = FishWorkerCommand(executable: workerURL, arguments: [])
        let owner = FishService(configuration: .init(
            workers: [FishModel(backend: .native, profile: .fourBit): workerCommand],
            scratch: scratch, reservePerLease: 1024,
            idleSeconds: 0.2, loadSeconds: 3, renderSeconds: 8, measure: { roots in
                let actual = try FishMemorySample.measure(roots: roots)
                return FishMemorySample(footprint: actual.footprint, available: 100_000_000_000,
                    physical: 128_000_000_000, pressure: pressure.withLock { refused ? 2 : 1 },
                    processFootprints: actual.processFootprints,
                    sampledAt: actual.sampledAt)
            }, resolveModel: { _, _, report in
                report(["stage": "modelVerification", "completedUnits": 1, "totalUnits": 2])
                Thread.sleep(forTimeInterval: 0.2)
                return scratch
            }))
        let listener = NSXPCListener.anonymous()
        listener.delegate = owner
        listener.resume()
        defer { listener.invalidate() }
        let a = Client(listener.endpoint)
        let b = Client(listener.endpoint)
        defer { a.close(); b.close() }

        check(try a.open(version: 9)["errorCode"] as? String == "protocol_mismatch", "reject protocol 9")
        pressure.withLock { refused = true }
        check(try a.open()["errorCode"] as? String == "memory_refused", "reject warning pressure")
        pressure.withLock { refused = false }
        let first = try a.open()
        let joined = try b.open()
        check(first["status"] as? String == "waiting", "cold open responds before load")
        check(first["generation"] as? String == joined["generation"] as? String, "coalesced cold generation")
        check(first["sessionId"] as? String != joined["sessionId"] as? String, "distinct peer leases")
        let wrongLease = try b.call("status", a.lease)
        check(wrongLease["errorCode"] as? String == "stale_session", "isolate peer lease identities")

        _ = try a.call("cancel", ["requestId": "tombstone", "revision": 4])
        check(try a.submit("late", id: "tombstone", revision: 4)["errorCode"] as? String == "stale_request",
              "cancel fencing survives a submit arriving out of order")
        let ready = try wait { try a.status() } where: { $0["status"] as? String == "ready" }
        let second = try b.status()
        let worker = ready["workerPID"] as! Int
        check(second["workerPID"] as? Int == worker && second["loadCount"] as? Int == 1,
              "one worker and cold load for two leases")
        check((ready["memory"] as? [String: Any])?["totalFootprintBytes"] as? Int != nil,
              "owner reports measured whole process footprint")

        check(try a.submit("cancel", id: "A")["status"] as? String == "queued", "queue A")
        check(try b.submit("blue", id: "B")["status"] as? String == "queued", "queue B")
        let aAudio = try wait { try a.pull("A") } where: { $0["status"] as? String == "pcm" }
        check((aAudio["pcm"] as? Data)?.count == 2000 && aAudio["packetIndex"] as? Int == 0,
              "first pull honors 1000-frame credit")
        check((aAudio["pcm"] as? Data)?.first == Character("c").asciiValue, "A PCM belongs to A")
        let cancelled = try a.call("cancel", ["requestId": "A", "revision": 1])
        check(cancelled["status"] as? String == "cancelled", "prompt cancellation")
        check(try a.pull("A")["errorCode"] as? String == "stale_request", "fence cancelled audio")
        check(try b.pull("B", revision: 0)["errorCode"] as? String == "stale_request", "fence stale revision")
        try drain(b, id: "B", marker: Character("b").asciiValue!)
        check(try b.status()["workerPID"] as? Int == worker, "cancel does not restart a good worker")

        _ = try a.submit("full", id: "full")
        _ = try b.submit("green", id: "canPlay")
        try drain(b, id: "canPlay", marker: Character("g").asciiValue!)
        check(try a.pull("full")["errorCode"] as? String == "render_failed", "bounded full reader credit")

        _ = try a.submit("cancel", id: "leaving")
        _ = try b.submit("yellow", id: "survivor")
        a.close()
        try drain(b, id: "survivor", marker: Character("y").asciiValue!)
        check(try b.status()["workerPID"] as? Int == worker, "disconnect leaves other reader active")

        _ = try b.submit("crash", id: "crash")
        let died = try wait { try b.pull("crash") } where: { $0["errorCode"] as? String == "backend_restarted" }
        check(died["errorCode"] as? String == "backend_restarted", "reports generation failure")
        let recovered = try b.open()
        check(recovered["generation"] as? String != second["generation"] as? String, "reopen rotates generation")
        let reloaded = try wait { try b.status() } where: { $0["status"] as? String == "ready" }
        let replacement = reloaded["workerPID"] as! Int
        check(replacement != worker && reloaded["loadCount"] as? Int == 2, "one replacement worker")
        _ = try b.call("close")
        _ = try wait { ["exited": kill(pid_t(replacement), 0) == -1 && errno == ESRCH] }
            where: { $0["exited"] as? Bool == true }
        check(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty,
              "worker and reference artifacts clean up")
        try exerciseProfiles(workerURL: workerURL, scratch: scratch)
        print("Fish service owner: coalescing, admission, credit, fair progress, cancellation, crash/reconnect and cleanup passed.")
    }

    private static func exerciseProfiles(workerURL: URL, scratch: URL) throws {
        let log = scratch.deletingLastPathComponent().appendingPathComponent("profiles.log")
        let fixture = FishWorkerCommand(executable: workerURL, arguments: [log.path])
        let lock = NSLock()
        var available: UInt64 = 128_000_000_000
        var resolved: [FishProfile] = []
        var wrongFastPrecision = false
        let owner = FishService(configuration: .init(
            workers: [FishModel(backend: .native, profile: .fourBit): fixture,
                      FishModel(backend: .native, profile: .eightBit): fixture,
                      FishModel(backend: .native, profile: .qwenBase): fixture,
                      FishModel(backend: .native, profile: .qwenCustomVoice): fixture,
                      FishModel(backend: .native, profile: .voxtralFull): fixture,
                      FishModel(backend: .native, profile: .voxtralFast): fixture],
            scratch: scratch, reservePerLease: 32_000_000, idleSeconds: 0.1,
            contentionSeconds: 3, loadSeconds: 3, renderSeconds: 8, measure: { roots in
                let actual = try FishMemorySample.measure(roots: roots)
                return FishMemorySample(footprint: actual.footprint, available: lock.withLock { available },
                    physical: 128_000_000_000, pressure: 1, processFootprints: actual.processFootprints,
                    sampledAt: actual.sampledAt)
            }, resolveModel: { requested, _, _ in
                let path = lock.withLock {
                    resolved.append(requested.profile)
                    return wrongFastPrecision && requested.profile == .voxtralFast
                        ? "voxtral_4b_fast_invalid" : requested.profile.rawValue
                }
                return scratch.appendingPathComponent(path, isDirectory: true)
            }))
        let listener = NSXPCListener.anonymous()
        listener.delegate = owner
        listener.resume()
        defer { listener.invalidate() }
        let a = Client(listener.endpoint)
        let b = Client(listener.endpoint)
        let c = Client(listener.endpoint)
        let d = Client(listener.endpoint)
        defer { a.close(); b.close(); c.close(); d.close() }

        check(try a.open(profile: .eightBit, checkpoint: FishProfile.fourBit.revision)["errorCode"] as? String ==
              "unsupported_model", "reject a mismatched profile and revision")
        check(try a.open(backend: "python", profile: .eightBit)["errorCode"] as? String ==
              "unsupported_backend", "reject an unavailable exact backend/profile pair")
        check(try a.open(profile: .bf16)["errorCode"] as? String == "unsupported_backend", "bf16 is explicit")
        let cold = try a.open(profile: .eightBit, checkpoint: FishProfile.eightBit.checkpoint)
        let coldJoin = try b.open(profile: .eightBit)
        check(cold["generation"] as? String == coldJoin["generation"] as? String &&
              coldJoin["sessionId"] as? String != cold["sessionId"] as? String,
              "concurrent 8-bit opens share a generation and have distinct leases")
        let initial = try ready(a)
        let oldWorker = initial["workerPID"] as! Int
        check(try ready(b)["workerPID"] as? Int == oldWorker, "coalesced 8-bit load starts one worker")
        _ = try b.call("close")
        lock.withLock { available = 12_000_000_000 }
        let joined = try b.open(profile: .eightBit)
        check(joined["status"] as? String == "ready" && joined["workerPID"] as? Int == oldWorker &&
              joined["loadCount"] as? Int == 1, "warm 8-bit join needs only incremental headroom")
        check(try a.open(profile: .fourBit)["errorCode"] as? String == "lease_active",
              "a same-connection switch cannot discard the old lease")

        lock.withLock { available = 6_401_000_000 }
        check(try c.open(profile: .fourBit)["errorCode"] as? String == "memory_refused",
              "reject a waiter at low headroom without evicting another reader")
        _ = try b.submit("blue", id: "stillReady")
        try drain(b, id: "stillReady", marker: Character("b").asciiValue!)
        check(try b.status()["workerPID"] as? Int == oldWorker, "old worker survived the admission refusal")

        lock.withLock { available = 128_000_000_000 }
        let contended = try c.open(profile: .fourBit)
        check(contended["status"] as? String == "waiting" && contended["stage"] as? String == "modelContention" &&
              contended["workerPID"] == nil, "show truthful waiting without the resident worker identity")
        check(try c.submit("early", id: "blocked")["errorCode"] as? String == "model_waiting",
              "a waiter cannot render through the resident profile")
        check(try c.call("close")["status"] as? String == "closed", "waiting lease is cancellable")
        check(try c.status()["errorCode"] as? String == "stale_session", "cancelled wait cannot be promoted")
        let fourBit = try c.open(profile: .fourBit)
        let backToEight = try d.open(profile: .eightBit)
        check(backToEight["stage"] as? String == "modelContention", "new warm join respects earlier FIFO waiter")

        _ = try a.submit("amber", id: "a")
        _ = try b.submit("blue", id: "b")
        try drain(a, id: "a", marker: Character("a").asciiValue!)
        _ = try a.call("close")
        check(try c.status()["stage"] as? String == "modelContention", "first reader's close keeps other active")
        try drain(b, id: "b", marker: Character("b").asciiValue!)
        _ = try b.call("close")
        let switched = try ready(c)
        check(switched["generation"] as? String == fourBit["generation"] as? String &&
              switched["sessionId"] as? String == fourBit["sessionId"] as? String,
              "promotion keeps the acknowledged pending lease")
        check(switched["loadCount"] as? Int == 2 && exited(oldWorker), "old 8-bit worker exited before 4-bit started")
        check(try d.status()["stage"] as? String == "modelContention", "later 8-bit waits for 4-bit")
        _ = try c.submit("cyan", id: "c")
        try drain(c, id: "c", marker: Character("c").asciiValue!)
        _ = try c.call("close")
        let returned = try ready(d)
        check(returned["generation"] as? String == backToEight["generation"] as? String &&
              returned["loadCount"] as? Int == 3 && exited(switched["workerPID"] as! Int),
              "switch back starts one 8-bit worker after 4-bit unload")

        lock.withLock { available = 30_000_000_000 }
        _ = try c.open(profile: .fourBit)
        let refusedLease = c.lease
        check(try c.status()["stage"] as? String == "modelContention", "cold admission waits for previous worker")
        _ = try d.call("close")
        _ = try wait { try c.status() } where: { $0["errorCode"] as? String == "memory_refused" }
        check(lock.withLock { resolved == [.eightBit, .fourBit, .eightBit] },
              "refusal happens before a fourth resolver or worker starts")
        lock.withLock { available = 128_000_000_000 }
        _ = try c.open(profile: .fourBit)
        let recovered = try ready(c)
        let oldReply = try c.call("status", refusedLease)
        check(recovered["loadCount"] as? Int == 4 && oldReply["errorCode"] as? String == "stale_session",
              "recovery loads once and fences old failures")
        _ = try d.open(profile: .eightBit)
        _ = try wait { try d.status() } where: { $0["errorCode"] as? String == "contention_timeout" }
        check(try c.status()["workerPID"] as? Int == recovered["workerPID"] as? Int,
              "contention timeout preserves the resident owner")
        _ = try c.call("close")
        _ = try wait { ["exited": exited(recovered["workerPID"] as! Int)] } where: { $0["exited"] as? Bool == true }

        let events = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
            $0.split(separator: " ").prefix(2).joined(separator: " ")
        }
        let expected = [FishProfile.eightBit, .fourBit, .eightBit, .fourBit].flatMap {
            ["load \($0.rawValue)", "unload \($0.rawValue)"]
        }
        check(events == expected, "each exact worker load has one ordered unload")
        _ = try c.open(profile: .qwenBase)
        let verification = try wait { try c.status() } where: { $0["stage"] as? String == "modelVerification" }
        check(verification["completedUnits"] as? Int == 12 && verification["totalUnits"] as? Int == 24 &&
              verification["unit"] as? String == "bytes", "surface actual byte progress from the Qwen worker")
        let qwen = try ready(c)
        _ = try c.call("close")
        _ = try wait { ["exited": exited(qwen["workerPID"] as! Int)] } where: { $0["exited"] as? Bool == true }
        _ = try c.open(profile: .qwenCustomVoice)
        let customVoice = try ready(c)
        check(customVoice["modelIdentity"] as? String != qwen["modelIdentity"] as? String,
              "Qwen Base and CustomVoice have distinct lease identities")
        let preset = ["requestId": "preset", "revision": 1, "text": "voices", "priority": "playback",
                      "voiceId": "Vivian"] as [String: Any]
        let unsupported = preset.merging(["voiceId": "library_ava"]) { _, new in new }
        check(try c.call("submit", unsupported)["errorCode"] as? String == "invalid_request",
              "CustomVoice rejects a reference-library ID")
        let withReference = preset.merging(["referenceText": "unexpected"]) { _, new in new }
        check(try c.call("submit", withReference)["errorCode"] as? String == "invalid_request",
              "CustomVoice rejects reference input")
        check(try c.call("submit", preset)["status"] as? String == "queued", "accept a known preset without reference input")
        try drain(c, id: "preset", marker: Character("v").asciiValue!)
        _ = try c.call("close")
        _ = try wait { ["exited": exited(customVoice["workerPID"] as! Int)] } where: { $0["exited"] as? Bool == true }

        let voxtralLease = try c.open(profile: .voxtralFull)
        check(voxtralLease["modelIdentity"] as? String ==
              "fish-service-v1/native/voxtral_4b@\(VoxtralFullNativeProfile.revision)",
              "Voxtral full lease pins the exact preset profile")
        let voxtral = try ready(c)
        let voxtralPreset: [String: Any] = ["requestId": "preset", "revision": 1, "text": "Voxtral full",
                                           "voiceId": "casual_male", "priority": "playback"]
        check(try c.call("submit", voxtralPreset.merging(["voiceId": "unknown"]) { _, new in new })["errorCode"] as? String ==
              "invalid_request", "Voxtral full rejects unknown presets")
        check(try c.call("submit", voxtralPreset.merging(["referenceText": "reference"]) { _, new in new })["errorCode"] as? String ==
              "invalid_request", "Voxtral full rejects reference conditioning")
        check(try c.call("submit", voxtralPreset)["status"] as? String == "queued", "Voxtral full accepts preset-only render")
        try drain(c, id: "preset", marker: Character("V").asciiValue!)
        let fastLease = try d.open(profile: .voxtralFast)
        check(fastLease["modelIdentity"] as? String ==
              "fish-service-v1/native/voxtral_4b_fast@\(VoxtralFullNativeProfile.revision)",
              "Voxtral Fast has a distinct lease for the same checkpoint")
        _ = try wait { try d.status() } where: { $0["stage"] as? String == "modelContention" }
        _ = try c.call("close")
        _ = try wait { ["exited": exited(voxtral["workerPID"] as! Int)] } where: { $0["exited"] as? Bool == true }
        let converting = try wait { try d.status() } where: { $0["stage"] as? String == "modelQuantization" }
        check(converting["completedUnits"] as? Int == 16 && converting["totalUnits"] as? Int == 208 &&
              converting["unit"] as? String == "layers", "Voxtral Fast reports evaluated 4-bit layers")
        let fast = try ready(d)
        let fastPreset = voxtralPreset.merging(["text": "Fast preset route"]) { _, new in new }
        check(try d.call("submit", fastPreset)["status"] as? String == "queued", "Voxtral Fast accepts preset-only render")
        try drain(d, id: "preset", marker: Character("F").asciiValue!)
        _ = try d.call("close")
        _ = try wait { ["exited": exited(fast["workerPID"] as! Int)] } where: { $0["exited"] as? Bool == true }
        lock.withLock { wrongFastPrecision = true }
        _ = try d.open(profile: .voxtralFast)
        let wrongPrecision = try wait { try d.status() } where: { $0["errorCode"] as? String == "model_unavailable" }
        check((wrongPrecision["message"] as? String)?.contains("Voxtral Fast quantization") == true,
              "Voxtral Fast refuses a worker that successfully reports full precision")
        print("Fish profile fixtures: exact pins, warm join, FIFO switching, wait cancellation, refusal, recovery, Qwen and Voxtral preset routing passed.")
    }

    private static func ready(_ client: Client) throws -> [String: Any] {
        try wait { try client.status() } where: { $0["status"] as? String == "ready" }
    }

    private static func exited(_ pid: Int) -> Bool {
        kill(pid_t(pid), 0) == -1 && errno == ESRCH
    }

    static func wait(_ sample: () throws -> [String: Any], where ready: ([String: Any]) -> Bool) throws -> [String: Any] {
        let end = Date().addingTimeInterval(8)
        var last: [String: Any] = [:]
        repeat {
            let value = try sample()
            last = value
            if ready(value) { return value }
            Thread.sleep(forTimeInterval: 0.015)
        } while Date() < end
        check(false, "timed out waiting for service state: \(last)")
        return [:]
    }

    private static func drain(_ client: Client, id: String, marker: UInt8) throws {
        var packets = 0
        var bytes = 0
        _ = try wait { try client.pull(id) } where: { response in
            if let status = response["status"] as? String {
                if status == "pcm" {
                    check(response["packetIndex"] as? Int == packets, "ordered packet index")
                    let data = response["pcm"] as! Data
                    check(data.count <= 2000 && data.allSatisfy { $0 == marker }, "PCM credit and channel isolation")
                    packets += 1
                    bytes += data.count
                }
                if status == "eof" {
                    check(response["packetIndex"] as? Int == packets && bytes == 16384, "matched complete fixture EOF")
                    return true
                }
            } else {
                check(false, "unexpected render response \(response)")
            }
            return false
        }
    }
}
