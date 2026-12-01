import Foundation

enum FishBackend: String, Hashable {
    case native, python
}

struct FishModel: Equatable {
    static let id = "fish_drama3_4bit"
    static let revision = "2b0c8028998533972e77359cce56b8bf1c5d6d4a"
    let backend: FishBackend

    var identity: String { "fish-service-v1/\(backend.rawValue)/\(Self.id)@\(Self.revision)" }
}

struct FishServiceConfiguration {
    let workers: [FishBackend: FishWorkerCommand]
    let scratch: URL
    let coldBytes: UInt64
    let reservePerLease: UInt64
    var idleSeconds: Double = 8
    var loadSeconds: Double = 180
    var renderSeconds: Double = 120
    let measure: (Set<pid_t>) throws -> FishMemorySample
    let resolveModel: (FishModel, FishLoadCancellation, @escaping ([String: Any]) -> Void) throws -> URL
}

/// The resolver installs its own cancellation operation without sharing its
/// storage or adding a dependency from the service queue to the store module.
final class FishLoadCancellation {
    private let lock = NSLock()
    private var cancelled = false
    private var cancelResolver: (() -> Void)?

    func install(_ action: @escaping () -> Void) {
        let run = lock.withLock {
            if cancelled { return true }
            cancelResolver = action
            return false
        }
        if run { action() }
    }

    func cancel() {
        let action = lock.withLock {
            cancelled = true
            let action = cancelResolver
            cancelResolver = nil
            return action
        }
        action?()
    }
}

private final class FishLease {
    let id = UUID().uuidString
    let connection: UUID
    let pid: pid_t
    var requests: [String: FishRender] = [:]
    var queue: [FishRender] = []
    var seenRequests: [String: Int] = [:]
    var requestOrder: [String] = []
    var failure: FishServiceFailure?

    init(connection: UUID, pid: pid_t) {
        self.connection = connection
        self.pid = pid
    }

    func remember(_ id: String, revision: Int) {
        guard seenRequests[id] == nil else { return }
        seenRequests[id] = revision
        requestOrder.append(id)
        if requestOrder.count > 128 {
            seenRequests.removeValue(forKey: requestOrder.removeFirst())
        }
    }
}

private final class FishRender {
    static let maxBufferedBytes = 8 * 1024 * 1024
    let id: String
    let revision: Int
    let leaseID: UUID
    let token = UUID().uuidString
    let text: String
    let voice: String
    let referenceAudio: Data
    let referenceText: String
    let referenceExtension: String
    var packets: [FishPCM] = []
    var offset = 0
    var bufferedBytes = 0
    var sampleRate = 0
    var channels = 0
    var packetIndex = 0
    var receivedAudio = false
    var finished = false
    var sent = false
    var cancelled = false
    var failure: FishServiceFailure?

    init(fields: [String: Any], id: String, revision: Int, leaseID: UUID) throws {
        guard let text = FishServiceWire.boundedString(fields["text"], bytes: 8192),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let voice = FishServiceWire.boundedString(fields["voiceId"], bytes: 256),
              let transcript = FishServiceWire.boundedString(fields["referenceText"], bytes: 8192),
              let audio = fields["referenceAudio"] as? Data, (4...2_097_152).contains(audio.count),
              let priority = fields["priority"] as? String, ["playback", "export"].contains(priority) else {
            throw FishServiceFailure("invalid_request", "Fish needs bounded text and a compatible reference recording and transcript.")
        }
        let magic = Array(audio.prefix(12))
        if magic.starts(with: [82, 73, 70, 70]), magic.suffix(4).elementsEqual([87, 65, 86, 69]) {
            referenceExtension = "wav"
        } else if magic.starts(with: [73, 68, 51]) || (magic[0] == 0xff && magic[1] & 0xe0 == 0xe0) {
            referenceExtension = "mp3"
        } else {
            throw FishServiceFailure("invalid_request", "The Fish reference recording must be WAV or MP3.")
        }
        self.id = id
        self.revision = revision
        self.leaseID = leaseID
        self.text = text
        self.voice = voice
        self.referenceAudio = audio
        self.referenceText = transcript
    }
}

/// Authentication binds a connection to one peer PID. This endpoint carries
/// no client-selected executable path, output path or model store authority.
final class FishServicePeer: NSObject, FishServiceProtocol {
    let id = UUID()
    let pid: pid_t
    private let owner: FishService
    private let lock = NSLock()
    private var retired = false

    init(pid: pid_t, owner: FishService) {
        self.pid = pid
        self.owner = owner
    }

    var isRetired: Bool { lock.withLock { retired } }

    func retire() { lock.withLock { retired = true } }

    func exchange(_ request: Data, reply: @escaping (Data) -> Void) {
        owner.exchange(request, peer: self, reply: reply)
    }
}

/// Single serial state lane owns leases, request identities, PCM credit and
/// generation. Only one worker load/render/shutdown can occupy the blocking
/// I/O lane. The native worker can also receive a token-scoped control frame.
final class FishService: NSObject, NSXPCListenerDelegate {
    private let configuration: FishServiceConfiguration
    private let state = DispatchQueue(label: "readaloud.fish.state", qos: .userInitiated)
    private let io = DispatchQueue(label: "readaloud.fish.worker", qos: .userInitiated)
    private let control = DispatchQueue(label: "readaloud.fish.control", qos: .userInitiated)
    private let peerLock = NSLock()
    private var peerCount = 0
    private var leases: [UUID: FishLease] = [:]
    private var readyClients: [UUID] = []
    private var generation = UUID().uuidString
    private var model: FishModel?
    private var worker: FishServiceWorker?
    private var workerID: UUID?
    private var ready = false
    private var stopping = false
    private var loadCount = 0
    private var loadCancellation: FishLoadCancellation?
    private var active: FishRender?
    private var monitor: DispatchSourceTimer?
    private var deadline: DispatchWorkItem?
    private var idle: DispatchWorkItem?
    private var loadDetail: [String: Any] = ["stage": "modelLoading"]
    private var admission: FishMemorySample?
    private var activePeerCalls: [UUID: Int] = [:]
    private var leaseFailures: [UUID: FishServiceFailure] = [:]
    private var lastServed: UUID?
    private var unavailableMemorySamples = 0

    init(configuration: FishServiceConfiguration) {
        self.configuration = configuration
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == getuid(), connection.processIdentifier > 0 else { return false }
        guard peerLock.withLock({
            guard peerCount < 8 else { return false }
            peerCount += 1
            return true
        }) else { return false }

        let peer = FishServicePeer(pid: connection.processIdentifier, owner: self)
        connection.exportedInterface = NSXPCInterface(with: FishServiceProtocol.self)
        connection.exportedObject = peer
        connection.interruptionHandler = { [weak self, weak connection] in
            peer.retire()
            self?.disconnect(peer.id)
            connection?.invalidate()
        }
        connection.invalidationHandler = { [weak self] in
            peer.retire()
            self?.releasePeer(peer.id)
        }
        connection.resume()
        return true
    }

    private func disconnect(_ id: UUID) {
        state.async { self.retire(id); self.leaseFailures.removeValue(forKey: id) }
    }

    private func releasePeer(_ id: UUID) {
        peerLock.withLock { peerCount -= 1 }
        disconnect(id)
    }

    func exchange(_ data: Data, peer: FishServicePeer, reply: @escaping (Data) -> Void) {
        // Limit queued callbacks even when a signed peer floods the service.
        guard data.count <= FishServiceWire.maximumMessageBytes,
              peerLock.withLock({
                  let count = activePeerCalls[peer.id, default: 0]
                  guard count < 8 else { return false }
                  activePeerCalls[peer.id] = count + 1
                  return true
              }) else {
            reply(FishServiceWire.error(FishServiceFailure("queue_full",
                "A Fish request from this connection is already being handled.")))
            return
        }
        state.async {
            let result: Data
            do {
                guard !peer.isRetired else { throw self.staleLease }
                let fields = try FishServiceWire.decode(data)
                result = try FishServiceWire.encode(try self.handle(fields, peer: peer))
            } catch let failure as FishServiceFailure {
                result = FishServiceWire.error(failure)
            } catch {
                result = FishServiceWire.error(FishServiceFailure("invalid_request", "Could not decode the Fish request."))
            }
            self.peerLock.withLock {
                let count = self.activePeerCalls[peer.id, default: 1]
                self.activePeerCalls[peer.id] = count > 1 ? count - 1 : nil
            }
            reply(result)
        }
    }

    private func handle(_ fields: [String: Any], peer: FishServicePeer) throws -> [String: Any] {
        guard let method = fields["method"] as? String else { throw invalid }
        if method == "open" {
            let response = try open(fields, peer: peer)
            leaseFailures.removeValue(forKey: peer.id)
            return response
        }
        if let failure = leaseFailures[peer.id] { throw failure }
        guard let lease = leases[peer.id], lease.id == fields["sessionId"] as? String,
              let model, model.identity == fields["modelIdentity"] as? String,
              generation == fields["generation"] as? String else { throw staleLease }
        let identity = sessionFields(lease, model: model)
        if method == "close" {
            retire(peer.id)
            return identity.merging(["status": "closed"]) { _, new in new }
        }
        if let failure = lease.failure { throw failure }
        if method == "status" { return status(lease, model: model) }
        guard let id = FishServiceWire.boundedString(fields["requestId"], bytes: 128),
              let revision = fields["revision"] as? Int, revision >= 0 else { throw invalid }
        let envelope = identity.merging(["requestId": id, "revision": revision]) { _, new in new }
        switch method {
        case "submit":
            if let existing = lease.requests[id], existing.revision == revision {
                return envelope.merging(["status": "queued"]) { _, new in new }
            }
            guard lease.seenRequests[id] == nil else { throw staleRequest }
            guard lease.requests.count < 2 else {
                throw FishServiceFailure("queue_full", "This reader already has two pending Fish renders.")
            }
            let render = try FishRender(fields: fields, id: id, revision: revision, leaseID: peer.id)
            lease.requests[id] = render
            lease.remember(id, revision: revision)
            lease.queue.append(render)
            enqueue(peer.id)
            startNext()
            return envelope.merging(["status": "queued"]) { _, new in new }
        case "pull":
            guard let render = lease.requests[id], render.revision == revision else { throw staleRequest }
            guard let frames = fields["maxFrames"] as? Int, (1...4096).contains(frames) else { throw invalid }
            return try envelope.merging(pull(render, lease: lease, frames: frames)) { _, new in new }
        case "cancel":
            // A bridge can cancel before the matching submit has reached XPC.
            lease.remember(id, revision: revision)
            if let render = lease.requests[id], render.revision == revision {
                cancel(render, lease: lease)
            }
            return envelope.merging(["status": "cancelled"]) { _, new in new }
        default:
            throw invalid
        }
    }

    private func open(_ fields: [String: Any], peer: FishServicePeer) throws -> [String: Any] {
        guard fields["protocolVersion"] as? Int == FishServiceWire.version else {
            throw FishServiceFailure("protocol_mismatch", "This Fish service supports protocol 1. Install matching reader and service versions.")
        }
        guard fields["modelId"] as? String == FishModel.id, fields["checkpoint"] as? String == FishModel.revision else {
            throw FishServiceFailure("unsupported_model", "This Fish service supports the pinned Drama 3 4-bit checkpoint.")
        }
        guard let name = fields["backend"] as? String, let backend = FishBackend(rawValue: name),
              configuration.workers[backend] != nil else {
            throw FishServiceFailure("unsupported_backend", "The requested Fish backend is unavailable on this installation.")
        }
        if backend == .native {
            guard #available(macOS 15, *) else {
                throw FishServiceFailure("unsupported_backend", "Native Fish requires macOS 15 or later.")
            }
        }
        let requested = FishModel(backend: backend)
        guard !stopping, model == nil || model == requested else {
            throw FishServiceFailure("model_busy", "Another Fish identity is resident. Wait for its readers to finish and retry.")
        }
        if let lease = leases[peer.id] {
            if let failure = lease.failure { throw failure }
            return status(lease, model: requested)
        }
        guard leases.count < 4 else {
            throw FishServiceFailure("queue_full", "The Fish service already has four open reader leases.")
        }
        // Preflight counts each reader tree and the owner tree exactly once.
        // A warm join is measured with its actual reader already present.
        let sample = try configuration.measure(roots(including: peer.pid))
        let leaseReserve = configuration.reservePerLease * UInt64(leases.count + 1)
        let loadedFootprint = worker.flatMap { sample.processFootprints[$0.process.processIdentifier] } ?? 0
        let cold = ready ? 0 : configuration.coldBytes - min(configuration.coldBytes, loadedFootprint)
        guard try sample.budget() >= cold + leaseReserve else {
            throw FishServiceFailure("memory_refused",
                "The Fish model and participating readers exceed measured headroom. Close a reader or try a smaller model.")
        }
        guard !leases.values.contains(where: { $0.failure != nil }) else { throw staleLease }
        admission = sample
        idle?.cancel()
        idle = nil
        let lease = FishLease(connection: peer.id, pid: peer.pid)
        leases[peer.id] = lease
        if model == nil { start(requested) }
        return status(lease, model: requested)
    }

    private func sessionFields(_ lease: FishLease, model: FishModel) -> [String: Any] {
        ["sessionId": lease.id, "generation": generation, "modelIdentity": model.identity]
    }

    private func status(_ lease: FishLease, model: FishModel) -> [String: Any] {
        var fields = sessionFields(lease, model: model)
        fields["status"] = ready ? "ready" : "waiting"
        fields["ownerPID"] = Int(getpid())
        fields["loadCount"] = loadCount
        fields["protocolVersion"] = FishServiceWire.version
        fields["backend"] = model.backend.rawValue
        fields["modelId"] = FishModel.id
        fields["checkpoint"] = FishModel.revision
        if let worker { fields["workerPID"] = Int(worker.process.processIdentifier) }
        if !ready { fields.merge(loadDetail) { _, new in new } }
        if let admission { fields["memory"] = admission.fields }
        return fields
    }

    private func roots(including pid: pid_t? = nil) -> Set<pid_t> {
        var roots = Set(leases.values.map(\.pid))
        roots.insert(getpid())
        if let pid { roots.insert(pid) }
        return roots
    }

    private func start(_ requested: FishModel) {
        guard let command = configuration.workers[requested.backend] else { return }
        model = requested
        let id = UUID()
        workerID = id
        let cancellation = FishLoadCancellation()
        loadCancellation = cancellation
        loadDetail = ["stage": "modelCache"]
        armDeadline(seconds: configuration.loadSeconds, id: id, phase: "preparation")
        io.async { [self] in
            var startupFailure = FishServiceFailure("model_unavailable",
                "The exact Fish checkpoint is missing or cannot be verified. Prepare the pinned model and retry.")
            do {
                let directory = try self.configuration.resolveModel(requested, cancellation) { detail in
                    self.state.sync { if self.workerID == id, !self.stopping { self.loadDetail = detail } }
                }
                startupFailure = FishServiceFailure("backend_restarted", "The Fish worker could not start. Repair the installation and retry.")
                let limit = try self.state.sync {
                    guard self.workerID == id, !self.stopping else { throw self.staleLease }
                    let measured = try self.configuration.measure(self.roots())
                    let budget = try measured.budget()
                    let reserves = self.configuration.reservePerLease * UInt64(self.leases.count)
                    guard budget >= self.configuration.coldBytes + reserves else {
                        throw FishServiceFailure("memory_refused", "Memory headroom changed before the Fish model could load. Retry preparation.")
                    }
                    self.admission = measured
                    return budget - reserves
                }
                let worker = try self.state.sync {
                    guard self.workerID == id, !self.stopping else { throw self.staleLease }
                    let worker = try FishServiceWorker(command, scratch: self.configuration.scratch) { [weak self] in
                        guard let self else { return }
                        self.state.async { self.workerExited(id) }
                    }
                    self.worker = worker
                    self.loadDetail = ["stage": "modelLoading"]
                    self.startMonitoring()
                    self.loadCount += 1
                    return worker
                }
                try worker.exchange(["op": "load", "modelId": FishModel.id, "checkpoint": FishModel.revision,
                    "modelDirectory": directory.path, "memoryLimitBytes": limit])
                self.state.async {
                    guard self.workerID == id, !self.stopping else { return }
                    self.clearDeadline()
                    self.ready = true
                    self.loadCancellation = nil
                    self.startNext()
                    self.scheduleIdle()
                }
            } catch {
                let failure = error as? FishServiceFailure ?? startupFailure
                self.state.async {
                    guard self.workerID == id, !self.stopping else { return }
                    let info = failure.code == "worker_refused"
                        ? FishServiceFailure("model_unavailable", failure.message) : failure
                    self.fail(info)
                }
            }
        }
    }

    private func enqueue(_ peer: UUID) {
        if !readyClients.contains(peer) { readyClients.append(peer) }
    }

    private func startNext() {
        guard active == nil, ready, let worker, let workerID, let model, !stopping else { return }
        guard let first = readyClients.first else { return }
        let index = first == lastServed && readyClients.count > 1 ? 1 : 0
        guard let lease = leases[readyClients.remove(at: index)], !lease.queue.isEmpty else { return }
        lastServed = lease.connection
        let render = lease.queue.removeFirst()
        if !lease.queue.isEmpty { enqueue(lease.connection) }
        active = render
        armDeadline(seconds: configuration.renderSeconds, id: workerID, phase: "render")
        io.async {
            let result = Result<Void, Error> {
                let directory = self.configuration.scratch.appendingPathComponent(render.token, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: directory) }
                let reference = directory.appendingPathComponent("reference.\(render.referenceExtension)")
                try render.referenceAudio.write(to: reference, options: .withoutOverwriting)
                try worker.exchange(["op": "synthesize", "renderToken": render.token,
                    "text": render.text, "voiceId": render.voice, "referenceAudioPath": reference.path,
                    "referenceText": render.referenceText], sent: {
                    self.state.sync {
                        guard self.workerID == workerID, self.active === render else { return }
                        render.sent = true
                        if render.cancelled, model.backend == .native { self.interrupt(render) }
                    }
                }, receive: { fields in
                    guard fields["type"] as? String == "pcm" else {
                        throw FishServiceFailure("backend_restarted", "The Fish backend sent an unknown audio response.")
                    }
                    let packet = try FishPCM(fields)
                    try self.state.sync {
                        guard self.workerID == workerID, self.active === render,
                              !self.stopping, !render.cancelled, render.failure == nil else { return }
                        try self.append(packet, to: render)
                    }
                })
            }
            self.state.async { self.finished(render, with: result, workerID: workerID) }
        }
    }

    private func append(_ packet: FishPCM, to render: FishRender) throws {
        if render.receivedAudio {
            guard packet.rate == render.sampleRate, packet.channels == render.channels else {
                throw FishServiceFailure("backend_restarted", "The Fish backend changed audio format within a render.")
            }
        }
        render.receivedAudio = true
        render.sampleRate = packet.rate
        render.channels = packet.channels
        guard render.bufferedBytes + packet.data.count <= FishRender.maxBufferedBytes,
              render.packets.count < 2048 else {
            render.packets.removeAll()
            render.bufferedBytes = 0
            render.failure = FishServiceFailure("render_failed",
                "The reader did not consume audio within the render buffer limit. Retry the passage.")
            if model?.backend == .native { interrupt(render) }
            return
        }
        render.packets.append(packet)
        render.bufferedBytes += packet.data.count
    }

    private func pull(_ render: FishRender, lease: FishLease, frames: Int) throws -> [String: Any] {
        if let failure = render.failure {
            lease.requests.removeValue(forKey: render.id)
            throw failure
        }
        var packetFields: [String: Any] = ["packetIndex": render.packetIndex]
        if let packet = render.packets.first {
            let end = min(render.offset + frames * packet.channels * 2, packet.data.count)
            let pcm = packet.data.subdata(in: render.offset..<end)
            render.bufferedBytes -= pcm.count
            render.packetIndex += 1
            render.offset = end
            if end == packet.data.count {
                render.packets.removeFirst()
                render.offset = 0
            }
            packetFields.merge(["status": "pcm", "pcm": pcm, "sampleRate": packet.rate, "channels": packet.channels]) { _, new in new }
        } else if render.finished {
            lease.requests.removeValue(forKey: render.id)
            packetFields.merge(["status": "eof", "sampleRate": render.sampleRate, "channels": render.channels]) { _, new in new }
        } else {
            let detail = ready ? ["stage": active === render ? "synthesis" : "queue"] : loadDetail
            packetFields["status"] = "waiting"
            packetFields.merge(detail) { _, new in new }
        }
        return packetFields
    }

    private func finished(_ render: FishRender, with result: Result<Void, Error>, workerID id: UUID) {
        guard workerID == id, active === render, !stopping else { return }
        active = nil
        clearDeadline()
        if case .failure(let error) = result {
            let failure = error as? FishServiceFailure
            if failure?.code != "worker_refused" {
                fail(FishServiceFailure("backend_restarted", "The Fish worker connection broke. Reopen the model and retry."))
                return
            }
            if !render.cancelled, render.failure == nil {
                render.failure = FishServiceFailure("render_failed", failure?.message ?? "The Fish worker could not render this passage.")
                render.packets.removeAll()
                render.bufferedBytes = 0
            }
        } else if !render.receivedAudio, !render.cancelled {
            render.failure = FishServiceFailure("render_failed", "The Fish worker finished without audio.")
        }
        render.finished = true
        startNext()
        scheduleIdle()
    }

    private func cancel(_ render: FishRender, lease: FishLease) {
        let peer = lease.connection
        lease.requests.removeValue(forKey: render.id)
        lease.queue.removeAll { $0 === render }
        if lease.queue.isEmpty { readyClients.removeAll { $0 == peer } }
        render.packets.removeAll()
        render.bufferedBytes = 0
        render.cancelled = true
        if active === render, render.sent, model?.backend == .native { interrupt(render) }
    }

    private func interrupt(_ render: FishRender) {
        guard let worker else { return }
        let token = render.token
        control.async { try? worker.write(["op": "cancel", "renderToken": token]) }
    }

    private func retire(_ peer: UUID) {
        guard let lease = leases.removeValue(forKey: peer) else { return }
        for render in Array(lease.requests.values) { cancel(render, lease: lease) }
        scheduleIdle()
    }

    private func scheduleIdle() {
        guard leases.isEmpty, model != nil, idle == nil, !stopping else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.idle = nil
            guard self.leases.isEmpty else { return }
            guard self.active == nil, self.ready, let worker = self.worker, let id = self.workerID else {
                self.fail(FishServiceFailure("stale_session", "The last Fish reader closed."))
                return
            }
            self.stopping = true
            self.armDeadline(seconds: 4, id: id, phase: "shutdown")
            self.io.async { try? worker.exchange(["op": "shutdown"]) }
        }
        idle = item
        state.asyncAfter(deadline: .now() + configuration.idleSeconds, execute: item)
    }

    private func armDeadline(seconds: Double, id: UUID, phase: String) {
        clearDeadline()
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.workerID == id else { return }
            let failure = FishServiceFailure("backend_restarted",
                "Fish \(phase) exceeded its deadline. Reopen the model and retry.")
            self.fail(failure)
        }
        deadline = timer
        state.asyncAfter(deadline: .now() + seconds, execute: timer)
    }

    private func clearDeadline() {
        deadline?.cancel()
        deadline = nil
    }

    private func startMonitoring() {
        let timer = DispatchSource.makeTimerSource(queue: state)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopping else { return }
            for lease in Array(self.leases.values) where kill(lease.pid, 0) == -1 && errno == ESRCH {
                self.retire(lease.connection)
            }
            do {
                let sample = try self.configuration.measure(self.roots())
                _ = try sample.budget()
                self.admission = sample
                self.unavailableMemorySamples = 0
            } catch {
                let failure = error as? FishServiceFailure ?? self.staleLease
                if failure.code == "memory_unavailable" {
                    // Peer exit can race process enumeration and XPC disconnect.
                    self.unavailableMemorySamples += 1
                    if self.unavailableMemorySamples < 3 { return }
                }
                self.fail(failure)
            }
        }
        monitor = timer
        timer.resume()
    }

    private func fail(_ failure: FishServiceFailure) {
        loadCancellation?.cancel()
        loadCancellation = nil
        leases.values.forEach { $0.failure = failure }
        readyClients.removeAll()
        ready = false
        stopping = true
        clearDeadline()
        monitor?.cancel()
        monitor = nil
        guard let worker, let id = workerID else {
            // A timed-out resolver may still be leaving its pin lock. Put the
            // reset behind that operation before admitting a replacement load.
            let failedID = workerID
            io.async {
                self.state.async {
                    guard self.stopping, self.workerID == failedID else { return }
                    self.reset()
                }
            }
            return
        }
        if worker.process.isRunning { worker.process.terminate() }
        state.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard self?.workerID == id, worker.process.isRunning else { return }
            kill(worker.process.processIdentifier, SIGKILL)
        }
    }

    private func workerExited(_ id: UUID) {
        guard workerID == id else { return }
        if !stopping {
            let failure = FishServiceFailure("backend_restarted", "The Fish worker exited. Reopen the model to continue.")
            leases.values.forEach { $0.failure = failure }
        }
        reset()
    }

    private func reset() {
        clearDeadline()
        monitor?.cancel()
        monitor = nil
        idle?.cancel()
        idle = nil
        for (peer, lease) in leases {
            if let failure = lease.failure { leaseFailures[peer] = failure }
        }
        leases.removeAll()
        readyClients.removeAll()
        lastServed = nil
        active = nil
        ready = false
        stopping = false
        admission = nil
        unavailableMemorySamples = 0
        worker = nil
        workerID = nil
        loadCancellation = nil
        model = nil
        generation = UUID().uuidString
    }

    private var invalid: FishServiceFailure { FishServiceFailure("invalid_request", "Invalid Fish service request.") }
    private var staleRequest: FishServiceFailure { FishServiceFailure("stale_request", "This Fish request has already retired.") }
    private var staleLease: FishServiceFailure { FishServiceFailure("stale_session", "This Fish session has ended. Reopen the model and retry.") }
}
