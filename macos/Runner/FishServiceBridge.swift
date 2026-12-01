import FlutterMacOS
import Foundation
import Security
import ServiceManagement

/// Owns the reader's one Fish connection and all Flutter callbacks on the main
/// thread. The owner is contacted only when Flutter explicitly opens a lease.
final class FishServiceBridge {
    private let channel: FlutterMethodChannel
    private let registration = DispatchQueue(label: "readaloud.fish.registration", qos: .userInitiated)
    private var connection: NSXPCConnection?
    private var connectionID: UUID?
    private struct PendingCall {
        let result: FlutterResult
        let timer: DispatchSourceTimer
    }
    private var pending: [UUID: PendingCall] = [:]
    private var opening = false
    private var closed = false

    init(messenger: FlutterBinaryMessenger) {
        channel = FlutterMethodChannel(name: "readaloud/fish_service", binaryMessenger: messenger)
        channel.setMethodCallHandler { [weak self] call, result in
            guard let self else {
                result(FlutterError(code: "service_unavailable", message: "The Fish bridge has ended.", details: nil))
                return
            }
            self.handle(call, result: result)
        }
    }

    func close() {
        closed = true
        disconnect(message: "The reader is closing.", code: "service_unavailable")
        channel.setMethodCallHandler(nil)
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        if call.method == "capabilities" {
            #if arch(arm64)
            if #available(macOS 15, *) {
                let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")
                let installed = ["FishService", "FishNativeWorker"].allSatisfy {
                    FileManager.default.isExecutableFile(atPath: helpers.appendingPathComponent($0).path)
                }
                var models = installed ? ["fish_drama3_4bit", "fish_drama3_8bit", "fish_drama3"] : []
                if installed && FileManager.default.isExecutableFile(atPath: helpers
                    .appendingPathComponent("QwenNative.app/Contents/MacOS/QwenNativeWorker").path) {
                    models.append("qwen3_tts_base_1_7b")
                    models.append("qwen3_tts_1_7b")
                }
                if installed && FileManager.default.isExecutableFile(atPath: helpers
                    .appendingPathComponent("VoxtralNative.app/Contents/MacOS/VoxtralNativeWorker").path) {
                    models.append("voxtral_4b")
                    models.append("voxtral_4b_fast")
                }
                if installed && FileManager.default.isExecutableFile(atPath: helpers
                    .appendingPathComponent("MossNative.app/Contents/MacOS/MossNativeWorker").path) {
                    models.append("moss_tts_8b")
                }
                result(["protocolVersion": 1, "nativeModels": models, "native4Bit": installed,
                        "message": installed ? "" : "Install a reader build containing the native Fish helpers."])
                return
            }
            #endif
            result(["protocolVersion": 1, "nativeModels": [], "native4Bit": false,
                    "message": "The native speech worker requires an Apple Silicon reader on macOS 15 or later."])
            return
        }
        guard ["open", "status", "submit", "pull", "cancel", "close"].contains(call.method) else {
            result(FlutterMethodNotImplemented)
            return
        }
        guard !closed else {
            result(FlutterError(code: "service_unavailable", message: "The reader is closing.", details: nil))
            return
        }
        guard pending.count < 8 else {
            result(FlutterError(code: "queue_full", message: "The Fish bridge already has eight active calls.", details: nil))
            return
        }
        var fields = call.arguments as? [String: Any] ?? [:]
        fields["method"] = call.method
        if let bytes = fields["referenceAudio"] as? FlutterStandardTypedData {
            fields["referenceAudio"] = bytes.data
        }
        let data: Data
        do {
            data = try FishServiceWire.encode(fields)
        } catch {
            result(FlutterError(code: "invalid_request", message: "The Fish request exceeds its wire limits.", details: nil))
            return
        }

        let id = UUID()
        if connection == nil {
            guard call.method == "open", !opening else {
                result(FlutterError(code: "stale_session", message: "Open the Fish model first.", details: nil))
                return
            }
            begin(id, result: result)
            opening = true
            registration.async { [weak self] in
                let configuration = Result { try Self.configuration() }
                DispatchQueue.main.async {
                    guard let self, self.pending[id] != nil, !self.closed else { return }
                    self.opening = false
                    switch configuration {
                    case .success(let settings):
                        self.connect(settings)
                        self.send(data, method: call.method, id: id)
                    case .failure(let error):
                        self.complete(id, failure: error as? FishServiceFailure ??
                            FishServiceFailure("service_unavailable", "Could not register the Fish service. Check Login Items in System Settings."))
                    }
                }
            }
        } else {
            begin(id, result: result)
            send(data, method: call.method, id: id)
        }
    }

    private func begin(_ id: UUID, result: @escaping FlutterResult) {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 10)
        timer.setEventHandler { [weak self] in
            guard let self, self.pending[id] != nil else { return }
            self.disconnect(message: "The Fish service did not respond. Check the service in Login Items and reopen the model.",
                            code: "service_timeout")
        }
        pending[id] = PendingCall(result: result, timer: timer)
        timer.resume()
    }

    private static func configuration() throws -> (name: String, requirement: String) {
        let bundle = Bundle.main
        guard let name = bundle.object(forInfoDictionaryKey: "ReadAloudFishServiceMachName") as? String,
              FishServiceSigning.validIdentifier(name),
              let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, FishServiceSigning.machLookupEntitlement as CFString, nil)
                as? [String] == [name] else {
            throw FishServiceFailure("service_unavailable", "This reader has no registered shared Fish runtime.")
        }
        let plist = bundle.object(forInfoDictionaryKey: "ReadAloudFishServiceAgentPlist") as? String
        let pinned = bundle.object(forInfoDictionaryKey: "ReadAloudFishServiceRequirement") as? String
        let requirement: String
        if plist == nil, name.hasPrefix("com.kellyjanderson.readAloud.fish.qa"), let pinned, !pinned.isEmpty {
            requirement = pinned
        } else if plist != nil, pinned == nil, let team = FishServiceSigning.currentTeam(),
                  let derived = FishServiceSigning.requirement(identifier: "com.kellyjanderson.readAloud.FishService", team: team) {
            requirement = derived
        } else if plist != nil, pinned == nil,
                  FishServiceSigning.adHocRequirement(at: bundle.bundleURL, verifyNestedCode: true) != nil,
                  let executable = bundle.executableURL,
                  let pinned = FishServiceSigning.adHocRequirement(at: executable.deletingLastPathComponent()
                    .deletingLastPathComponent().appendingPathComponent("Helpers/FishService")) {
            requirement = pinned
        } else {
            throw FishServiceFailure("service_unavailable", "This reader cannot verify the shared Fish service signature.")
        }
        if let plist {
            let descriptor = bundle.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/" + plist)
            guard let client = bundle.bundleIdentifier,
                  FishServiceSigning.bundledName(for: client) == name,
                  plist == name + ".plist",
                  let data = try? Data(contentsOf: descriptor),
                  let settings = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  settings["Label"] as? String == name,
                  settings["BundleProgram"] as? String == "Contents/Helpers/FishService",
                  settings["ProgramArguments"] as? [String] == ["FishService", "--bundled"],
                  settings["MachServices"] as? [String: Bool] == [name: true] else {
                throw FishServiceFailure("service_unavailable", "The Fish registration does not match this reader's service.")
            }
            let service = SMAppService.agent(plistName: plist)
            if service.status == .notRegistered {
                // A second approved reader can race registration of the same
                // LaunchAgent. Recheck status before surfacing register error.
                do { try service.register() } catch {
                    guard service.status != .notRegistered else { throw error }
                }
            }
            guard service.status == .enabled else {
                throw FishServiceFailure("service_unavailable",
                    "Enable the Read Aloud Fish service in System Settings → General → Login Items, then retry.")
            }
        }
        return (name, requirement)
    }

    private func connect(_ settings: (name: String, requirement: String)) {
        let id = UUID()
        let client = NSXPCConnection(machServiceName: settings.name, options: [])
        client.remoteObjectInterface = NSXPCInterface(with: FishServiceProtocol.self)
        client.setCodeSigningRequirement(settings.requirement)
        let failed = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.connectionID == id else { return }
                self.disconnect(message: "The Fish service stopped or refused this reader. Verify registration and matching signatures, then reopen the model.",
                                code: "service_unavailable")
            }
        }
        client.interruptionHandler = failed
        client.invalidationHandler = failed
        connection = client
        connectionID = id
        client.resume()
    }

    private func send(_ data: Data, method: String, id: UUID) {
        guard let connection, let connectionID else {
            complete(id, failure: FishServiceFailure("service_unavailable", "Open the Fish model and retry."))
            return
        }
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.connectionID == connectionID else { return }
                self.disconnect(message: "The registered Fish service could not authenticate or connect. Check the reader and service installation.",
                                code: "service_unavailable")
            }
        }) as? FishServiceProtocol else {
            complete(id, failure: FishServiceFailure("service_unavailable", "The Fish service does not support this reader."))
            return
        }
        proxy.exchange(data) { [weak self] response in
            DispatchQueue.main.async {
                guard let self, self.connectionID == connectionID, self.pending[id] != nil else { return }
                do {
                    var fields = try FishServiceWire.decode(response)
                    if let code = fields["errorCode"] as? String, let message = fields["message"] as? String {
                        self.complete(id, failure: FishServiceFailure(code, message))
                        if ["stale_session", "backend_restarted"].contains(code) {
                            self.disconnect(message: message, code: code)
                        }
                        return
                    }
                    if let pcm = fields["pcm"] as? Data {
                        fields["pcm"] = FlutterStandardTypedData(bytes: pcm)
                    }
                    self.complete(id, value: fields)
                    if method == "close" {
                        self.disconnect(message: "The Fish session closed.", code: "stale_session")
                    }
                } catch {
                    self.disconnect(message: "The Fish service returned an invalid response. Reopen the model and retry.",
                                    code: "service_unavailable")
                }
            }
        }
    }

    private func complete(_ id: UUID, failure: FishServiceFailure) {
        complete(id, value: FlutterError(code: failure.code, message: failure.message, details: nil))
    }

    private func complete(_ id: UUID, value: Any) {
        guard let call = pending.removeValue(forKey: id) else { return }
        call.timer.cancel()
        call.result(value)
    }

    private func disconnect(message: String, code: String) {
        let old = connection
        connection = nil
        connectionID = nil
        opening = false
        old?.invalidate()
        let callbacks = pending.values
        pending.removeAll()
        for call in callbacks {
            call.timer.cancel()
            call.result(FlutterError(code: code, message: message, details: nil))
        }
    }
}
