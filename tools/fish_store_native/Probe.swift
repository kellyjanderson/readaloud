import Foundation

@main
struct Probe {
  struct Arguments: Decodable {
    let action: String
    let modelID: String
    let models: String
    let checksums: String
    let store: String
    let receipts: String
    let snapshots: [String]
    let legacyCaches: [String]
    let approval: String?
    let offline: Bool
    let port: Int?
    let available: Int64?
    let cancelAfterMilliseconds: Int?
  }

  static func main() throws {
    let configuration = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    let arguments = try JSONDecoder().decode(Arguments.self, from: configuration)
    let token = FishStoreCancellation()
    if let cancel = arguments.cancelAfterMilliseconds {
      DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(cancel)) { token.cancel() }
    }
    let manifest = try FishStoreManifest(
      modelID: arguments.modelID,
      models: Data(contentsOf: URL(fileURLWithPath: arguments.models)),
      checksums: Data(contentsOf: URL(fileURLWithPath: arguments.checksums))
    )
    func write(_ value: [String: Any], to output: FileHandle = .standardOutput) throws {
      let data = try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
      try output.write(contentsOf: data + Data("\n".utf8))
    }
    func progress(_ event: FishStoreProgress) {
      var body: [String: Any] = ["stage": event.stage, "message": event.message]
      body["completed"] = event.completed
      body["total"] = event.total
      try? write(body, to: .standardError)
    }
    func url(_ path: String) -> URL { URL(fileURLWithPath: path) }
    let store = url(arguments.store)
    let receipts = url(arguments.receipts)
    do {
      let result: FishStoreDisposition
      if arguments.action == "open" {
        result = .verified(try FishStore.openVerified(manifest: manifest, store: store, receipts: receipts,
                                                      cancellation: token, progress: progress))
      } else {
        let locations = FishStore.Locations(store: store, receipts: receipts,
                                            snapshots: arguments.snapshots.map(url),
                                            legacyCaches: arguments.legacyCaches.map(url))
        if !arguments.offline && arguments.port == nil { throw FishStoreError.invalidCatalog }
        result = try FishStore.resolve(
          manifest: manifest, locations: locations, approval: arguments.approval, offline: arguments.offline,
          cancellation: token, progress: progress,
          policy: .loopback(port: arguments.port ?? 1),
          availableBytes: { root in try arguments.available ?? FishStore.volumeAvailableBytes(root) }
        )
      }
      switch result {
      case .verified(let snapshot):
        try write(["pin": snapshot.url.path, "verifiedIdentity": snapshot.pinnedIdentity])
      case .downloadRequired(let choice):
        try write(["repo": choice.repo, "revision": choice.revision,
                   "remainingBytes": choice.remainingBytes, "ticket": choice.ticket])
      }
    } catch is CancellationError {
      try write(["error": "cancelled"])
    } catch {
      try write(["error": error.localizedDescription])
    }
  }
}
