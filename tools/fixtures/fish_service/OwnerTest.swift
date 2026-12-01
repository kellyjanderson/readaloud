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

    func open(version: Int = 1) throws -> [String: Any] {
        let reply = try call("open", ["protocolVersion": version, "backend": "native",
            "modelId": FishModel.id, "checkpoint": FishModel.revision])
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
        let owner = FishService(configuration: .init(
            workers: [.native: FishWorkerCommand(executable: workerURL, arguments: [])],
            scratch: scratch, coldBytes: 1024, reservePerLease: 1024,
            idleSeconds: 0.2, loadSeconds: 3, renderSeconds: 8, measure: { roots in
                let actual = try FishMemorySample.measure(roots: roots)
                if !pressure.withLock({ refused }) { return actual }
                return FishMemorySample(footprint: actual.footprint, available: actual.available,
                    physical: actual.physical, pressure: 2, processFootprints: actual.processFootprints,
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
        print("Fish service owner: coalescing, admission, credit, fair progress, cancellation, crash/reconnect and cleanup passed.")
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
