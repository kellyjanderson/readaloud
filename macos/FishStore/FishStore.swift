import CryptoKit
import Darwin
import Foundation

enum FishStoreError: LocalizedError {
  case invalidCatalog
  case unsafePath(String)
  case unavailable(Int64)
  case lowSpace(required: Int64, available: Int64)
  case unexpectedWeights
  case corrupt(String)
  case lockTimedOut
  case transfer(String)

  var errorDescription: String? {
    switch self {
    case .invalidCatalog:
      return "The Fish checkpoint catalog is invalid. Update the application."
    case .unsafePath(let path):
      return "The Fish store contains an unsupported file or redirected path: \(path). Choose a supported store."
    case .unavailable(let bytes):
      return "The exact Fish checkpoint is unavailable offline (\(bytes) missing or invalid bytes). Prepare it in the reader or import the pinned snapshot."
    case .lowSpace(let required, let available):
      return "The Fish store volume has \(available) available bytes. Free space for the \(required) additional bytes and retry."
    case .unexpectedWeights:
      return "The Fish snapshot has unexpected weights. Choose a clean store or import the exact checkpoint."
    case .corrupt(let name):
      return "\(name) failed its pinned checksum. Retry to repair the file."
    case .lockTimedOut:
      return "Another reader is still preparing the checkpoint. Retry after it finishes."
    case .transfer(let text):
      return text
    }
  }
}

final class FishStoreCancellation: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false

  var isCancelled: Bool { lock.withLock { cancelled } }
  func cancel() { lock.withLock { cancelled = true } }
  func check() throws {
    if isCancelled { throw CancellationError() }
  }
}

struct FishStoreProgress: Sendable {
  let stage: String
  let message: String
  var completed: Int64? = nil
  var total: Int64? = nil
}

struct FishStoreSnapshot {
  let url: URL
  let modelID: String
  let repo: String
  let revision: String
  var pinnedIdentity: String { "\(repo)@\(revision)" }
}

struct FishStoreDownloadChoice {
  let repo: String
  let revision: String
  let remainingBytes: Int64
  let ticket: String
}

enum FishStoreDisposition {
  case verified(FishStoreSnapshot)
  case downloadRequired(FishStoreDownloadChoice)
}

struct FishStore {
  private typealias Entry = FishStoreManifest.Entry
  private typealias Records = [String: [Int64]]

  struct Locations {
    let store: URL
    let receipts: URL
    var snapshots: [URL] = []
    var legacyCaches: [URL] = []
  }

  // Production always uses HTTPS. Test construction permits only an explicit
  // loopback endpoint, including after redirects.
  struct TransferPolicy {
    let origin: URL
    let permits: (URL) -> Bool

    static var production: Self {
      .init(origin: URL(string: "https://huggingface.co")!) { url in
        url.scheme == "https" && url.host != nil && url.user == nil && url.password == nil
      }
    }

    static func loopback(port: Int) -> Self {
      .init(origin: URL(string: "http://127.0.0.1:\(port)")!) { url in
        url.scheme == "http" && url.host == "127.0.0.1" && url.port == port
          && url.user == nil && url.password == nil
      }
    }
  }

  private let manifest: FishStoreManifest
  private let locations: Locations
  private let policy: TransferPolicy
  private let availableBytes: (URL) throws -> Int64
  private let cancellation: FishStoreCancellation
  private let progress: (FishStoreProgress) -> Void

  private var store: URL { locations.store }
  private var repository: URL { store.appendingPathComponent(manifest.repositoryFolder) }
  private var pin: URL { repository.appendingPathComponent("snapshots").appendingPathComponent(manifest.revision) }
  private var blobs: URL { repository.appendingPathComponent("blobs") }
  private var staging: URL { repository.appendingPathComponent(".staging").appendingPathComponent(manifest.revision) }
  private var lockURL: URL {
    store.appendingPathComponent(".locks").appendingPathComponent(manifest.repositoryFolder)
      .appendingPathComponent(manifest.revision + ".pin.lock")
  }
  private var snapshot: FishStoreSnapshot {
    .init(url: pin, modelID: manifest.modelID, repo: manifest.repo, revision: manifest.revision)
  }

  // Run from the caller's bounded utility lane. All store writes and verification
  // for a pin are serialized across processes by the same flock as N01.
  static func resolve(manifest: FishStoreManifest, locations: Locations, approval: String? = nil,
                      offline: Bool = false, cancellation: FishStoreCancellation = .init(),
                      progress: @escaping (FishStoreProgress) -> Void = { _ in },
                      policy: TransferPolicy = .production,
                      availableBytes: @escaping (URL) throws -> Int64 = FishStore.volumeAvailableBytes
  ) throws -> FishStoreDisposition {
    let engine = Self(manifest: manifest, locations: locations, policy: policy,
                      availableBytes: availableBytes, cancellation: cancellation, progress: progress)
    return try engine.withPinLock {
      try engine.resolveLocked(approval: approval, offline: offline)
    }
  }

  // Service-side admission only accepts an exact verified checkpoint from its
  // trusted root. The service owns this receipt directory and has no transfer path.
  static func openVerified(manifest: FishStoreManifest, store: URL, receipts: URL,
                           cancellation: FishStoreCancellation = .init(),
                           progress: @escaping (FishStoreProgress) -> Void = { _ in }
  ) throws -> FishStoreSnapshot {
    let engine = Self(manifest: manifest, locations: .init(store: store, receipts: receipts),
                      policy: .production, availableBytes: volumeAvailableBytes,
                      cancellation: cancellation, progress: progress)
    return try engine.withPinLock(create: false) {
      let records = try engine.verifyExisting()
      let remaining = manifest.files.reduce(Int64(0)) {
        $0 + (records[$1.key] == nil ? $1.value.size : 0)
      }
      guard remaining == 0 else { throw FishStoreError.unavailable(remaining) }
      try engine.publishReceipt(records)
      return engine.snapshot
    }
  }

  private init(manifest: FishStoreManifest, locations: Locations, policy: TransferPolicy,
               availableBytes: @escaping (URL) throws -> Int64, cancellation: FishStoreCancellation,
               progress: @escaping (FishStoreProgress) -> Void) {
    self.manifest = manifest
    self.locations = .init(store: Self.canonical(locations.store), receipts: locations.receipts,
                           snapshots: locations.snapshots.map(Self.canonical),
                           legacyCaches: locations.legacyCaches.map(Self.canonical))
    self.policy = policy
    self.availableBytes = availableBytes
    self.cancellation = cancellation
    self.progress = progress
  }

  static func canonical(_ url: URL) -> URL {
    if let resolved = realpath(url.path, nil) {
      defer { free(resolved) }
      return URL(fileURLWithPath: String(cString: resolved))
    }
    if url.path == "/" { return url }
    return canonical(url.deletingLastPathComponent()).appendingPathComponent(url.lastPathComponent)
  }

  static func volumeAvailableBytes(_ url: URL) throws -> Int64 {
    let attributes = try FileManager.default.attributesOfFileSystem(forPath: url.path)
    guard let value = attributes[.systemFreeSize] as? NSNumber else {
      throw CocoaError(.fileReadUnknown)
    }
    return value.int64Value
  }

  private func requireAvailable(_ bytes: Int64) throws {
    let available = try availableBytes(store)
    guard available >= bytes else { throw FishStoreError.lowSpace(required: bytes, available: available) }
  }

  private func withPinLock<T>(create: Bool = true, _ body: () throws -> T) throws -> T {
    try cancellation.check()
    for url in [pin, blobs, staging, lockURL, repository.appendingPathComponent("refs"),
                store.appendingPathComponent("blobs")] {
      try Self.checkPath(url, within: store)
    }
    progress(.init(stage: "modelCache", message: "Waiting for checkpoint access…"))
    if create {
      try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(),
                                              withIntermediateDirectories: true)
    }
    // N01's Hugging Face WeakFileLock uses flock on this same inode on macOS.
    // Keep the lock file in place across release. Unsupported filesystems fail
    // instead of running without cross-process exclusion.
    let flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (create ? O_CREAT : 0)
    let fd = open(lockURL.path, flags, 0o664)
    if fd < 0 {
      if !create && errno == ENOENT {
        throw FishStoreError.unavailable(manifest.files.values.reduce(0) { $0 + $1.size })
      }
      throw Self.posixError()
    }
    defer { _ = close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, Self.type(info) == S_IFREG, info.st_nlink == 1 else {
      throw FishStoreError.unsafePath(lockURL.path)
    }
    let start = ContinuousClock.now
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
      if errno == EINTR { continue }
      guard errno == EWOULDBLOCK else { throw Self.posixError() }
      try cancellation.check()
      guard start.duration(to: .now) < .seconds(12 * 60 * 60) else { throw FishStoreError.lockTimedOut }
      Thread.sleep(forTimeInterval: 0.05)
    }
    defer { _ = flock(fd, LOCK_UN) }
    try cancellation.check()
    return try body()
  }

  private func resolveLocked(approval: String?, offline: Bool) throws -> FishStoreDisposition {
    var records = try verifyExisting()
    if records.count == manifest.files.count {
      try publishReceipt(records)
      return .verified(snapshot)
    }
    for directory in [blobs, staging] {
      try Self.checkPath(directory, within: store)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let missingFiles = manifest.files.keys.sorted().filter { records[$0] == nil }
    let recoveryTotal = missingFiles.reduce(Int64(0)) { $0 + manifest.files[$1]!.size }
    var recovered: Int64 = 0
    var missing: [String: Int64] = [:]
    for name in missingFiles {
      try cancellation.check()
      let entry = manifest.files[name]!
      let blob = blobURL(entry)
      try Self.checkPath(blob, within: store)
      if let local = try matches(blob, entry) ?? tryImport(name: name, entry: entry, blob: blob,
                                                           recovered: recovered, total: recoveryTotal) {
        records[name] = try publishPointer(name: name, entry: entry, verified: local)
        recovered += entry.size
        progress(.init(stage: "modelImport", message: "Recovered verified local files",
                       completed: recovered, total: recoveryTotal))
        continue
      }
      let partial = partialURL(entry)
      let offset = try stagedSize(partial)
      if offset >= entry.size {
        if let verified = try matches(partial, entry) {
          let published = try publishBlob(partial, to: blob, entry: entry, verified: verified)
          records[name] = try publishPointer(name: name, entry: entry, verified: published)
          continue
        }
        try FileManager.default.removeItem(at: partial)
      }
      missing[name] = offset < entry.size ? offset : 0
    }
    if !missing.isEmpty {
      let remaining = missing.reduce(Int64(0)) { $0 + manifest.files[$1.key]!.size - $1.value }
      if offline { throw FishStoreError.unavailable(remaining) }
      let ticket = try FishStoreIdentity.of([store.path, manifest.raw, missing] as [Any])
      guard approval == ticket else {
        return .downloadRequired(.init(repo: manifest.repo, revision: manifest.revision,
                                       remainingBytes: remaining, ticket: ticket))
      }
      try requireAvailable(remaining)
      var completed: Int64 = 0
      for name in missing.keys.sorted() {
        let entry = manifest.files[name]!
        let offset = missing[name]!
        let verified = try download(name: name, entry: entry, offset: offset, completed: completed, total: remaining)
        records[name] = try publishPointer(name: name, entry: entry, verified: verified)
        completed += entry.size - offset
      }
    }
    try publishReceipt(records)
    return .verified(snapshot)
  }

  private func blobURL(_ entry: Entry) -> URL { blobs.appendingPathComponent(entry.digest) }
  private func partialURL(_ entry: Entry) -> URL { staging.appendingPathComponent(entry.digest + ".partial") }

  private func verifyExisting() throws -> Records {
    let before = try pinRecords()
    let total = before.values.reduce(Int64(0)) { $0 + $1[2] }
    if before.count == manifest.files.count, try hasReceipt(before), try before == pinRecords() {
      progress(.init(stage: "modelVerification", message: "Using verified local checkpoint",
                     completed: total, total: total))
      return before
    }
    var verified: Records = [:]
    var completed: Int64 = 0
    for name in before.keys.sorted() {
      try cancellation.check()
      let entry = manifest.files[name]!
      guard let target = try pinnedFile(name: name, entry: entry) else { continue }
      progress(.init(stage: "modelVerification", message: "Verifying \(name)…",
                     completed: completed, total: total))
      let actual = try matches(target, entry, report: byteProgress(
        stage: "modelVerification", message: "Verifying \(name)…", completed: completed, total: total))
      if actual == before[name] { verified[name] = actual }
      completed += entry.size
    }
    return verified
  }

  private func pinRecords() throws -> Records {
    try cancellation.check()
    try Self.checkPath(pin, within: store)
    if let info = try Self.info(pin) {
      guard Self.type(info) == S_IFDIR else { throw FishStoreError.unsafePath(pin.path) }
      let occupants = try FileManager.default.contentsOfDirectory(atPath: pin.path)
      guard !occupants.contains(where: { $0.hasSuffix(".safetensors") && manifest.files[$0] == nil }) else {
        throw FishStoreError.unexpectedWeights
      }
    }
    var records: Records = [:]
    for (name, entry) in manifest.files {
      if let target = try pinnedFile(name: name, entry: entry),
         let info = try Self.info(target), info.st_size == entry.size {
        records[name] = Self.record(info)
      }
    }
    return records
  }

  private func pinnedFile(name: String, entry: Entry) throws -> URL? {
    let pointer = pin.appendingPathComponent(name)
    try Self.checkPath(pointer, within: store, allowLeafLink: true)
    guard let info = try Self.info(pointer) else { return nil }
    if Self.type(info) == S_IFREG { return pointer }
    let target = blobURL(entry)
    guard Self.type(info) == S_IFLNK else { throw FishStoreError.unsafePath(pointer.path) }
    let rawLink = try FileManager.default.destinationOfSymbolicLink(atPath: pointer.path)
    let plainAbsolute = rawLink.hasPrefix("/") && !rawLink.split(separator: "/").contains {
      $0 == "." || $0 == ".."
    }
    guard rawLink == relativeBlobTarget(name: name, entry: entry) ||
          (plainAbsolute && Self.comparable(URL(fileURLWithPath: rawLink)) == target.path) else {
      throw FishStoreError.unsafePath(pointer.path)
    }
    try Self.checkPath(target, within: store)
    return try Self.isRegularOrMissing(target)
  }

  private func hasReceipt(_ records: Records) throws -> Bool {
    let identity = try receiptIdentity(records)
    let url = locations.receipts.appendingPathComponent(identity + ".json")
    guard let data = try? Data(contentsOf: url),
          let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
    return body["verifiedIdentity"] as? String == identity
  }

  private func receiptIdentity(_ records: Records) throws -> String {
    try FishStoreIdentity.of([pin.path, manifest.raw, records] as [Any])
  }

  private func publishReceipt(_ records: Records) throws {
    guard records.count == manifest.files.count, try records == pinRecords() else {
      throw FishStoreError.transfer("The Fish checkpoint changed during verification. Retry to refresh the saved evidence.")
    }
    if try !hasReceipt(records) {
      try FileManager.default.createDirectory(at: locations.receipts, withIntermediateDirectories: true)
      let identity = try receiptIdentity(records)
      let body = try JSONSerialization.data(withJSONObject: [
        "verifiedIdentity": identity, "revision": manifest.revision, "files": records,
      ])
      try body.write(to: locations.receipts.appendingPathComponent(identity + ".json"), options: .atomic)
    }
    guard try records == pinRecords() else {
      throw FishStoreError.transfer("The Fish checkpoint changed before use. Retry verification.")
    }
    let total = manifest.files.values.reduce(Int64(0)) { $0 + $1.size }
    progress(.init(stage: "modelVerification", message: "Pinned speech model verified",
                   completed: total, total: total))
  }

  private func tryImport(name: String, entry: Entry, blob: URL, recovered: Int64, total: Int64) throws -> [Int64]? {
    let copy = staging.appendingPathComponent(entry.digest + ".import")
    if try stagedSize(copy) > 0, let verified = try matches(copy, entry) {
      return try publishBlob(copy, to: blob, entry: entry, verified: verified)
    }
    if try Self.info(copy) != nil { try FileManager.default.removeItem(at: copy) }

    let sources = locations.snapshots + locations.legacyCaches.filter { $0.path != store.path }.map {
      $0.appendingPathComponent(manifest.repositoryFolder).appendingPathComponent("snapshots")
        .appendingPathComponent(manifest.revision)
    }
    for source in sources {
      try cancellation.check()
      let candidate: URL?
      do {
        candidate = try importCandidate(from: source, name: name, entry: entry)
      } catch let error as FishStoreError {
        if case .unsafePath = error { continue }
        throw error
      }
      guard let candidate else { continue }
      progress(.init(stage: "modelImport", message: "Importing and verifying \(name)…",
                     completed: recovered, total: total))
      defer { try? FileManager.default.removeItem(at: copy) }
      if clonefile(candidate.path, copy.path, UInt32(CLONE_NOFOLLOW)) != 0 {
        let code = errno
        guard [ENOTSUP, EXDEV, EINVAL, EPERM].contains(code) else { throw Self.posixError(code) }
        try requireAvailable(entry.size)
        try copyFile(candidate, to: copy, size: entry.size, report: byteProgress(
          stage: "modelImport", message: "Copying \(name)…", completed: recovered, total: total))
      }
      guard let verified = try matches(copy, entry, report: byteProgress(
        stage: "modelVerification", message: "Verifying imported \(name)…", completed: 0, total: entry.size)
      ) else { continue }
      return try publishBlob(copy, to: blob, entry: entry, verified: verified)
    }
    return nil
  }

  private func importCandidate(from source: URL, name: String, entry: Entry) throws -> URL? {
    let pointer = source.appendingPathComponent(name)
    let suffix = "/\(manifest.repositoryFolder)/snapshots/\(manifest.revision)"
    guard source.path.hasSuffix(suffix) else {
      try Self.checkPath(pointer, within: source)
      return try Self.info(pointer).flatMap { Self.type($0) == S_IFREG && $0.st_size == entry.size ? pointer : nil }
    }
    let repo = source.deletingLastPathComponent().deletingLastPathComponent()
    let cache = repo.deletingLastPathComponent()
    try Self.checkPath(pointer, within: cache, allowLeafLink: true)
    guard let pointerInfo = try Self.info(pointer) else { return nil }
    if Self.type(pointerInfo) == S_IFREG { return pointerInfo.st_size == entry.size ? pointer : nil }
    guard Self.type(pointerInfo) == S_IFLNK else { return nil }
    let blob = repo.appendingPathComponent("blobs").appendingPathComponent(entry.digest)
    let target = try Self.linkTarget(pointer)
    guard Self.comparable(target) == blob.path else { return nil }
    try Self.checkPath(blob, within: cache, allowLeafLink: true)
    guard let blobInfo = try Self.info(blob) else { return nil }
    if Self.type(blobInfo) == S_IFREG { return blobInfo.st_size == entry.size ? blob : nil }
    guard Self.type(blobInfo) == S_IFLNK else { return nil }
    let shared = cache.appendingPathComponent("blobs")
    let sharedPath = try Self.linkTarget(blob)
    let normalized = URL(fileURLWithPath: Self.comparable(sharedPath))
    let digest = normalized.lastPathComponent
    let prefix = normalized.deletingLastPathComponent()
    let marker = shared.appendingPathComponent(".huggingface-shared-blobs")
    guard prefix.deletingLastPathComponent().path == shared.path,
          digest.prefix(2) == prefix.lastPathComponent,
          FishStoreManifest.isHex(digest, bytes: 64) else { return nil }
    try Self.checkPath(normalized, within: cache)
    try Self.checkPath(marker, within: cache)
    guard let markerInfo = try Self.info(marker), Self.type(markerInfo) == S_IFREG, markerInfo.st_size == 2,
          try Data(contentsOf: marker) == Data("1\n".utf8),
          let info = try Self.info(normalized), Self.type(info) == S_IFREG,
          info.st_size == entry.size else { return nil }
    return normalized
  }

  private func copyFile(_ source: URL, to destination: URL, size: Int64, report: (Int64) -> Void) throws {
    let input = try Self.readHandle(source)
    defer { try? input.close() }
    let output = try writeHandle(destination, exclusive: true)
    defer { try? output.close() }
    var remaining = size
    while remaining > 0 {
      try cancellation.check()
      let copied = try autoreleasepool {
        guard let data = try input.read(upToCount: Int(min(4 * 1024 * 1024, remaining))), !data.isEmpty else {
          throw FishStoreError.transfer("The import source changed during copying. Reconnect the source and retry.")
        }
        try output.write(contentsOf: data)
        return Int64(data.count)
      }
      remaining -= copied
      report(size - remaining)
    }
    try output.synchronize()
  }

  private func stagedSize(_ url: URL) throws -> Int64 {
    try Self.checkPath(url, within: store)
    guard let info = try Self.info(url) else { return 0 }
    guard Self.type(info) == S_IFREG, info.st_nlink == 1 else {
      throw FishStoreError.unsafePath(url.path)
    }
    return info.st_size
  }

  private func download(name: String, entry: Entry, offset: Int64, completed: Int64, total: Int64) throws -> [Int64] {
    try cancellation.check()
    let partial = partialURL(entry)
    let output = try writeHandle(partial, exclusive: false)
    defer { try? output.close() }
    guard try output.seekToEnd() == UInt64(offset) else {
      throw FishStoreError.transfer("The saved partial changed before transfer. Review the Fish store and retry.")
    }
    let message = "Downloading \(name)…"
    progress(.init(stage: "modelDownload", message: message, completed: completed, total: total))
    let components = manifest.repo.split(separator: "/").map(String.init) + ["resolve", manifest.revision]
      + name.split(separator: "/").map(String.init)
    let url = components.reduce(policy.origin) { $0.appendingPathComponent($1) }
    let transfer = FishStoreTransfer(output: output, offset: offset, size: entry.size, permits: policy.permits) { bytes in
      progress(.init(stage: "modelDownload", message: message, completed: completed + bytes, total: total))
    }
    try transfer.download(url, cancellation: cancellation)
    progress(.init(stage: "modelVerification", message: "Verifying downloaded \(name)…",
                   completed: 0, total: entry.size))
    guard let verified = try matches(partial, entry, report: byteProgress(
      stage: "modelVerification", message: "Verifying downloaded \(name)…", completed: 0, total: entry.size)
    ) else {
      try FileManager.default.removeItem(at: partial)
      throw FishStoreError.corrupt(name)
    }
    return try publishBlob(partial, to: blobURL(entry), entry: entry, verified: verified)
  }

  private func publishBlob(_ staged: URL, to blob: URL, entry: Entry, verified: [Int64]) throws -> [Int64] {
    try cancellation.check()
    guard let stagedInfo = try Self.info(staged), Self.record(stagedInfo) == verified else {
      throw FishStoreError.corrupt(staged.lastPathComponent)
    }
    try Self.rename(staged, blob)
    guard let publishedInfo = try Self.info(blob) else { throw FishStoreError.corrupt(blob.lastPathComponent) }
    let published = Self.record(publishedInfo)
    if published == verified { return published }
    // Some filesystems change ctime during rename. Rehash if any stat evidence
    // changed; only the content verified at its final name can receive a receipt.
    guard let checked = try matches(blob, entry) else { throw FishStoreError.corrupt(blob.lastPathComponent) }
    return checked
  }

  private func publishPointer(name: String, entry: Entry, verified: [Int64]) throws -> [Int64] {
    try cancellation.check()
    let pointer = pin.appendingPathComponent(name)
    let blob = blobURL(entry)
    try Self.checkPath(pointer, within: store, allowLeafLink: true)
    try Self.checkPath(blob, within: store)
    guard let info = try Self.info(blob), Self.type(info) == S_IFREG, Self.record(info) == verified else {
      throw FishStoreError.corrupt(name)
    }
    let parent = pointer.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let temporary = parent.appendingPathComponent(".fish-pointer-\(UUID().uuidString)")
    let target = relativeBlobTarget(name: name, entry: entry)
    guard symlink(target, temporary.path) == 0 else { throw Self.posixError() }
    defer { try? FileManager.default.removeItem(at: temporary) }
    try Self.rename(temporary, pointer)
    return verified
  }

  private func relativeBlobTarget(name: String, entry: Entry) -> String {
    String(repeating: "../", count: name.split(separator: "/").count + 1) + "blobs/" + entry.digest
  }

  private func byteProgress(stage: String, message: String, completed: Int64, total: Int64) -> (Int64) -> Void {
    var lastReport = ContinuousClock.now
    return { bytes in
      guard completed + bytes < total, lastReport.duration(to: .now) >= .milliseconds(200) else { return }
      lastReport = .now
      progress(.init(stage: stage, message: message, completed: completed + bytes, total: total))
    }
  }

  private func matches(_ url: URL, _ entry: Entry, report: (Int64) -> Void = { _ in }) throws -> [Int64]? {
    try cancellation.check()
    guard let first = try Self.info(url), Self.type(first) == S_IFREG, first.st_size == entry.size else {
      return nil
    }
    let before = Self.record(first)
    let stream = try Self.readHandle(url)
    defer { try? stream.close() }
    var info = stat()
    guard fstat(stream.fileDescriptor, &info) == 0 else { throw Self.posixError() }
    guard Self.record(info) == before else { return nil }
    var sha256 = SHA256()
    var sha1 = Insecure.SHA1()
    if entry.algorithm == .gitSHA1 { sha1.update(data: Data("blob \(entry.size)\0".utf8)) }
    var read: Int64 = 0
    // FileHandle may return autoreleased buffers. Drain each one on the
    // long-lived service queue, including during the first multi-GB hash.
    while true {
      try cancellation.check()
      let count = try autoreleasepool { () throws -> Int in
        guard let data = try stream.read(upToCount: 4 * 1024 * 1024), !data.isEmpty else { return 0 }
        switch entry.algorithm {
        case .sha256: sha256.update(data: data)
        case .gitSHA1: sha1.update(data: data)
        }
        return data.count
      }
      if count == 0 { break }
      read += Int64(count)
      guard read <= entry.size else { return nil }
      report(read)
    }
    let digest = entry.algorithm == .sha256 ? FishStoreIdentity.hex(sha256.finalize()) :
      FishStoreIdentity.hex(sha1.finalize())
    guard let after = try Self.info(url), Self.record(after) == before, read == entry.size,
          digest == entry.digest else { return nil }
    return before
  }

  private static func readHandle(_ url: URL) throws -> FileHandle {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { throw posixError() }
    var info = stat()
    guard fstat(fd, &info) == 0, type(info) == S_IFREG else {
      _ = close(fd)
      throw FishStoreError.unsafePath(url.path)
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  private func writeHandle(_ url: URL, exclusive: Bool) throws -> FileHandle {
    _ = try stagedSize(url)
    let fd = open(url.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
      | (exclusive ? O_EXCL : O_APPEND), 0o644)
    guard fd >= 0 else { throw Self.posixError() }
    var info = stat()
    guard fstat(fd, &info) == 0, Self.type(info) == S_IFREG, info.st_nlink == 1 else {
      _ = close(fd)
      throw FishStoreError.unsafePath(url.path)
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  private static func type(_ info: stat) -> mode_t { info.st_mode & S_IFMT }

  private static func info(_ url: URL) throws -> stat? {
    var result = stat()
    if lstat(url.path, &result) == 0 { return result }
    if errno == ENOENT { return nil }
    throw posixError()
  }

  private static func isRegularOrMissing(_ url: URL) throws -> URL? {
    guard let info = try info(url) else { return nil }
    guard type(info) == S_IFREG else { throw FishStoreError.unsafePath(url.path) }
    return url
  }

  private static func record(_ info: stat) -> [Int64] {
    [Int64(info.st_dev), Int64(info.st_ino), info.st_size,
     Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec),
     Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec)]
  }

  private static func checkPath(_ url: URL, within root: URL, allowLeafLink: Bool = false) throws {
    let base = root.pathComponents
    let parts = url.pathComponents
    guard parts.starts(with: base) else { throw FishStoreError.unsafePath(url.path) }
    var current = root
    for (index, part) in parts.dropFirst(base.count).enumerated() {
      current.appendPathComponent(part)
      if let info = try info(current) {
        let isLeaf = index == parts.count - base.count - 1
        if isLeaf && allowLeafLink { continue }
        guard type(info) == (isLeaf ? S_IFREG : S_IFDIR) || (isLeaf && type(info) == S_IFDIR) else {
          throw FishStoreError.unsafePath(current.path)
        }
      }
    }
  }

  private static func linkTarget(_ url: URL) throws -> URL {
    let target = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    let path = target.hasPrefix("/") ? target : url.deletingLastPathComponent().path + "/" + target
    var parts: [Substring] = []
    for component in path.split(separator: "/") {
      switch component {
      case ".": break
      case "..": _ = parts.popLast()
      default: parts.append(component)
      }
    }
    return URL(fileURLWithPath: "/" + parts.joined(separator: "/"))
  }

  // Standardize well-known Darwin aliases without resolving an arbitrary
  // store pointer through another symlink.
  private static func comparable(_ url: URL) -> String {
    let path = url.path
    if ["/var/", "/tmp/", "/etc/"].contains(where: { path.hasPrefix($0) }) { return "/private" + path }
    return path
  }

  private static func rename(_ from: URL, _ to: URL) throws {
    guard Darwin.rename(from.path, to.path) == 0 else { throw posixError() }
  }

  private static func posixError(_ code: Int32 = errno) -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
  }
}
