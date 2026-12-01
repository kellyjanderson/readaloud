import Darwin
import FlutterMacOS
import Foundation

// Flutter owns request identity and presentation. This bridge's admission and
// completion state are main-thread owned. One utility lane performs filesystem
// and network work, with at most one replacement waiting for the old lock to drain.
final class FishStoreBridge {
  private struct Identity: Equatable {
    let requestID: String
    let revision: String
  }

  private struct Request {
    let identity: Identity
    let modelID: String
    let approval: String?
    let offline: Bool
    let locations: FishStore.Locations
    let grantedHub: URL?
    let expectedStore: URL
    let assets: URL
    let channel: FlutterMethodChannel
    let reply: FlutterResult
    let cancellation = FishStoreCancellation()
  }

  private let work = DispatchQueue(label: "read_aloud.fish_store", qos: .utility)
  private var active: Request?
  private var waiting: Request?
  private var closed = false
  private var onDrain: (() -> Void)?

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult, channel: FlutterMethodChannel,
              locations: () throws -> [String: String]) -> Bool {
    guard ["resolveFishSnapshot", "cancelFishSnapshot"].contains(call.method) else { return false }
    guard let arguments = call.arguments as? [String: Any],
          let requestID = arguments["requestId"] as? String, !requestID.isEmpty,
          let revision = arguments["revision"] as? String, !revision.isEmpty else {
      result(FlutterError(code: "invalid_fish_request", message: "The model request did not include an identity.", details: nil))
      return true
    }
    let identity = Identity(requestID: requestID, revision: revision)
    if call.method == "cancelFishSnapshot" {
      if active?.identity == identity { active?.cancellation.cancel() }
      if waiting?.identity == identity {
        let request = waiting
        waiting = nil
        request?.reply(Self.cancelled)
      }
      result(nil)
      return true
    }
    guard !closed else {
      result(Self.cancelled)
      return true
    }
    guard let modelID = arguments["modelId"] as? String, !modelID.isEmpty,
          arguments["approval"] == nil || arguments["approval"] is String,
          arguments["offline"] == nil || arguments["offline"] is Bool else {
      result(FlutterError(code: "invalid_fish_request", message: "The model request did not identify a supported checkpoint.", details: nil))
      return true
    }

    do {
      let selected = try locations()
      let support = try Self.supportLocations()
      let store = selected["store"].map { URL(fileURLWithPath: $0) } ??
        support.current.appendingPathComponent("fish-store/hub", isDirectory: true)
      let privateCache = support.current.appendingPathComponent("runtime-cache", isDirectory: true)
      let receipts = privateCache.appendingPathComponent("model-qualification", isDirectory: true)
      let legacyCaches = [privateCache.appendingPathComponent("hub"),
                          support.current.appendingPathComponent("models"),
                          support.current.appendingPathComponent("hub"),
                          support.legacy.appendingPathComponent("models"),
                          support.legacy.appendingPathComponent("runtime-cache/hub"),
                          support.legacy.appendingPathComponent("hub")]
      var imports = [support.current.appendingPathComponent(modelID, isDirectory: true),
                     support.legacy.appendingPathComponent(modelID, isDirectory: true)]
      if let explicit = selected["snapshot"] { imports.insert(URL(fileURLWithPath: explicit), at: 0) }
      // Model IDs coming from the caller may identify only a trusted asset
      // catalog entry. Prohibit path delimiters even in the private candidate.
      guard modelID.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) || $0 == 95 }) else {
        throw FishStoreError.invalidCatalog
      }
      guard let assets = Bundle.main.privateFrameworksURL?
        .appendingPathComponent("App.framework/Resources/flutter_assets/assets", isDirectory: true) else {
        throw FishStoreError.invalidCatalog
      }
      let environment = ProcessInfo.processInfo.environment
      let alwaysOffline = ["1", "ON", "YES", "TRUE"].contains(environment["HF_HUB_OFFLINE"]?.uppercased() ?? "")
      let request = Request(identity: identity, modelID: modelID, approval: arguments["approval"] as? String,
                            offline: alwaysOffline || (arguments["offline"] as? Bool == true),
                            locations: .init(store: store, receipts: receipts, snapshots: imports, legacyCaches: legacyCaches),
                            grantedHub: selected["storeGrant"].map { URL(fileURLWithPath: $0) },
                            expectedStore: try Self.expectedStore(), assets: assets, channel: channel, reply: result)
      if let active {
        active.cancellation.cancel()
        let oldWaiting = waiting
        waiting = request
        oldWaiting?.reply(Self.cancelled)
      } else {
        start(request)
      }
    } catch {
      result(Self.flutterError(error))
    }
    return true
  }

  func cancelAll(onDrained: (() -> Void)? = nil) {
    closed = true
    active?.cancellation.cancel()
    let request = waiting
    waiting = nil
    request?.reply(Self.cancelled)
    if active == nil {
      onDrained?()
    } else if let onDrained {
      onDrain = onDrained
    }
  }

  private func start(_ request: Request) {
    active = request
    work.async { [weak self] in
      let outcome = Result {
        try request.cancellation.check()
        let expected = FishStore.canonical(request.expectedStore)
        // The regular N01 picker grants a parent and derives its dedicated
        // hub. A second signed reader can also grant the configured hub itself.
        let candidates = [Optional(request.locations.store), request.grantedHub].compactMap { $0 }
        guard let selected = candidates.first(where: { FishStore.canonical($0).path == expected.path }) else {
          throw FishStoreBridgeError.wrongStore(request.expectedStore.path)
        }
        let manifest = try FishStoreManifest(
          modelID: request.modelID,
          models: Data(contentsOf: request.assets.appendingPathComponent("fish_drama_models.json")),
          checksums: Data(contentsOf: request.assets.appendingPathComponent("fish_drama_model_checksums.json"))
        )
        let locations = FishStore.Locations(store: selected, receipts: request.locations.receipts,
                                            snapshots: request.locations.snapshots,
                                            legacyCaches: request.locations.legacyCaches)
        return try FishStore.resolve(manifest: manifest, locations: locations, approval: request.approval,
                                     offline: request.offline, cancellation: request.cancellation) { event in
          DispatchQueue.main.async { [weak self] in
            guard let current = self?.active, current.cancellation === request.cancellation,
                  !request.cancellation.isCancelled else { return }
            var payload: [String: Any] = [
              "requestId": request.identity.requestID, "revision": request.identity.revision,
              "stage": event.stage, "message": event.message, "unit": "bytes",
            ]
            payload["completed"] = event.completed
            payload["total"] = event.total
            request.channel.invokeMethod("fishStoreProgress", arguments: payload)
          }
        }
      }
      DispatchQueue.main.async { [weak self] in self?.finish(request, with: outcome) }
    }
  }

  private func finish(_ request: Request, with outcome: Result<FishStoreDisposition, Error>) {
    guard active?.cancellation === request.cancellation else { return }
    active = nil
    if let waiting {
      self.waiting = nil
      start(waiting)
    }
    if request.cancellation.isCancelled {
      request.reply(Self.cancelled)
      if active == nil {
        let finishDrain = onDrain
        onDrain = nil
        finishDrain?()
      }
      return
    }
    var payload: [String: Any] = [
      "requestId": request.identity.requestID, "revision": request.identity.revision,
      "modelId": request.modelID,
    ]
    switch outcome {
    case .success(.verified(let snapshot)):
      payload["disposition"] = "verified"
      payload["repo"] = snapshot.repo
      payload["modelRevision"] = snapshot.revision
      payload["verifiedModelIdentity"] = snapshot.pinnedIdentity
    case .success(.downloadRequired(let choice)):
      payload["disposition"] = "downloadRequired"
      payload["repo"] = choice.repo
      payload["modelRevision"] = choice.revision
      payload["remainingBytes"] = choice.remainingBytes
      payload["ticket"] = choice.ticket
    case .failure(let error):
      request.reply(Self.flutterError(error))
      return
    }
    request.reply(payload)
  }

  private static var cancelled: FlutterError {
    FlutterError(code: "fish_store_cancelled", message: "The model request was cancelled.", details: nil)
  }

  private static func flutterError(_ error: Error) -> FlutterError {
    if error is CancellationError { return cancelled }
    if case FishStoreError.lowSpace(let required, let available) = error {
      return FlutterError(code: "fish_store_low_space", message: error.localizedDescription,
                          details: ["requiredBytes": required, "availableBytes": available])
    }
    return FlutterError(code: "fish_store_unavailable", message: error.localizedDescription, details: nil)
  }

  private static func supportLocations() throws -> (current: URL, legacy: URL) {
    guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
          let bundleID = Bundle.main.bundleIdentifier else { throw CocoaError(.fileNoSuchFile) }
    return (base.appendingPathComponent(bundleID).appendingPathComponent("read_aloud/mlx-tts"),
            base.appendingPathComponent("read_aloud/mlx-tts"))
  }

  private static func expectedStore() throws -> URL {
    if let override = Bundle.main.object(forInfoDictionaryKey: "ReadAloudFishServiceStore") as? String,
       !override.isEmpty {
      guard override.hasPrefix("/") else { throw FishStoreBridgeError.invalidStoreConfiguration }
      return URL(fileURLWithPath: override, isDirectory: true)
    }
    // A bundled service belongs to its signed reader. Explicit diagnostic
    // endpoints can still declare an absolute fixture store above.
    let reader = Bundle.main.object(forInfoDictionaryKey: "ReadAloudFishServiceAgentPlist") == nil
      ? "com.kellyjanderson.readAloud" : Bundle.main.bundleIdentifier
    guard let reader, let home = getpwuid(getuid())?.pointee.pw_dir else {
      throw FishStoreBridgeError.invalidStoreConfiguration
    }
    return URL(fileURLWithPath: String(cString: home), isDirectory: true)
      .appendingPathComponent("Library/Containers/\(reader)/Data/Library/Application Support/\(reader)/read_aloud/mlx-tts/fish-store/hub")
  }
}

private enum FishStoreBridgeError: LocalizedError {
  case wrongStore(String)
  case invalidStoreConfiguration

  var errorDescription: String? {
    switch self {
    case .wrongStore(let store):
      return "This reader and the shared Fish service have different checkpoint folders. Configure both to use \(store), then relaunch."
    case .invalidStoreConfiguration:
      return "The shared Fish service checkpoint folder is invalid. Check the reader and service configuration."
    }
  }
}
