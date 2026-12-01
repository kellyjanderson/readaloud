import CryptoKit
import Foundation

struct FishStoreManifest {
  struct Entry: Decodable {
    enum Algorithm: String, Decodable {
      case sha256
      case gitSHA1 = "git-sha1"
    }
    let size: Int64
    let algorithm: Algorithm
    let digest: String
  }

  private struct Descriptor: Decodable {
    let repo: String
    let revision: String
    let requiredFiles: [String]
  }

  private struct Integrity: Decodable {
    let repo: String
    let revision: String
    let files: [String: Entry]
  }

  private struct Catalog: Decodable {
    let schemaVersion: Int
    let variants: [String: Integrity]
  }

  let modelID: String
  let repo: String
  let revision: String
  let files: [String: Entry]
  // Keep the entire bundled object, including the source field, in N01's
  // receipt and approval identities.
  let raw: [String: Any]
  var repositoryFolder: String { "models--" + repo.replacingOccurrences(of: "/", with: "--") }
  var pinnedIdentity: String { "\(repo)@\(revision)" }

  init(modelID: String, models: Data, checksums: Data) throws {
    let decoder = JSONDecoder()
    guard let descriptor = try decoder.decode([String: Descriptor].self, from: models)[modelID],
          let object = try JSONSerialization.jsonObject(with: checksums) as? [String: Any] else {
      throw FishStoreError.invalidCatalog
    }
    let integrity: Integrity
    if object["schemaVersion"] == nil, modelID == "fish_drama3" {
      integrity = try decoder.decode(Integrity.self, from: checksums)
      raw = object
    } else {
      let catalog = try decoder.decode(Catalog.self, from: checksums)
      guard catalog.schemaVersion == 2, let variant = catalog.variants[modelID],
            let variants = object["variants"] as? [String: [String: Any]],
            let manifest = variants[modelID] else {
        throw FishStoreError.invalidCatalog
      }
      integrity = variant
      raw = manifest
    }
    let repoParts = integrity.repo.split(separator: "/", omittingEmptySubsequences: false)
    guard integrity.repo == descriptor.repo, integrity.revision == descriptor.revision,
          Self.isHex(integrity.revision, bytes: 40), repoParts.count == 2,
          repoParts.allSatisfy({ part in
            part != "." && part != ".." && !part.isEmpty && part.utf8.allSatisfy(Self.isRepoByte)
          }),
          !integrity.files.isEmpty, !descriptor.requiredFiles.isEmpty,
          Set(descriptor.requiredFiles).isSubset(of: integrity.files.keys) else {
      throw FishStoreError.invalidCatalog
    }
    var byteCount: Int64 = 0
    for (name, entry) in integrity.files {
      let parts = name.split(separator: "/", omittingEmptySubsequences: false)
      let (sum, overflow) = byteCount.addingReportingOverflow(entry.size)
      guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
            !name.contains("\\"), !name.utf8.contains(0), entry.size > 0, !overflow,
            Self.isHex(entry.digest, bytes: entry.algorithm == .sha256 ? 64 : 40) else {
        throw FishStoreError.invalidCatalog
      }
      byteCount = sum
    }
    self.modelID = modelID
    repo = integrity.repo
    revision = integrity.revision
    files = integrity.files
  }

  static func isHex(_ string: String, bytes: Int) -> Bool {
    string.utf8.count == bytes && string.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  private static func isRepoByte(_ value: UInt8) -> Bool {
    (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
      || [45, 46, 95].contains(value)
  }
}

// N01 uses hashlib.sha256(json.dumps(value, sort_keys=True).encode()).
// Match its spaces and ASCII escaping exactly, including user folder paths.
enum FishStoreIdentity {
  static func of(_ value: Any) throws -> String {
    hex(SHA256.hash(data: Data(try canonicalJSON(value).utf8)))
  }

  static func hex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
  }

  private static func canonicalJSON(_ value: Any) throws -> String {
    switch value {
    case let string as String:
      var encoded = "\""
      for unit in string.utf16 {
        switch unit {
        case 34: encoded += "\\\""
        case 92: encoded += "\\\\"
        case 8: encoded += "\\b"
        case 9: encoded += "\\t"
        case 10: encoded += "\\n"
        case 12: encoded += "\\f"
        case 13: encoded += "\\r"
        case 32...126: encoded.unicodeScalars.append(UnicodeScalar(unit)!)
        default: encoded += String(format: "\\u%04x", unit)
        }
      }
      return encoded + "\""
    case let number as NSNumber:
      return number.stringValue
    case let array as [Any]:
      return "[" + (try array.map(canonicalJSON)).joined(separator: ", ") + "]"
    case let object as [String: Any]:
      let keys = object.keys.sorted {
        $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars)
      }
      return "{" + (try keys.map {
        try canonicalJSON($0) + ": " + canonicalJSON(object[$0]!)
      }).joined(separator: ", ") + "}"
    case is NSNull:
      return "null"
    default:
      throw FishStoreError.invalidCatalog
    }
  }
}
