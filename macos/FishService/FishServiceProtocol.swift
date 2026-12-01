import Foundation
import Security

@objc(ReadAloudFishServiceProtocol)
protocol FishServiceProtocol {
    func exchange(_ request: Data, reply: @escaping (Data) -> Void)
}

struct FishServiceFailure: Error {
    let code: String
    let message: String

    init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
}

enum FishServiceWire {
    static let version = 1
    static let maximumMessageBytes = 2_200_000

    static func encode(_ fields: [String: Any]) throws -> Data {
        let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        guard data.count <= maximumMessageBytes else {
            throw FishServiceFailure("invalid_request", "Fish service message exceeds the size limit.")
        }
        return data
    }

    static func decode(_ data: Data) throws -> [String: Any] {
        guard data.count <= maximumMessageBytes,
              let fields = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw FishServiceFailure("invalid_request", "Invalid Fish service message.")
        }
        return fields
    }

    static func error(_ failure: FishServiceFailure) -> Data {
        (try? encode(["errorCode": failure.code, "message": String(failure.message.prefix(2048))])) ?? Data()
    }

    static func boundedString(_ value: Any?, bytes: Int) -> String? {
        guard let string = value as? String, !string.isEmpty, string.utf8.count <= bytes else { return nil }
        return string
    }
}

enum FishServiceSigning {
    static let machLookupEntitlement = "com.apple.security.temporary-exception.mach-lookup.global-name"

    static func bundledName(for client: String) -> String? {
        let name = client + ".fish"
        return validIdentifier(name) ? name : nil
    }

    static func validIdentifier(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && !value.split(separator: ".", omittingEmptySubsequences: false).contains(where: \.isEmpty) &&
            value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                (97...122).contains($0) || $0 == 45 || $0 == 46 }
    }

    static func currentTeam() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let contents = information as? [String: Any] else { return nil }
        return contents[kSecCodeInfoTeamIdentifier as String] as? String
    }

    static func satisfies(_ requirement: String, at url: URL) -> Bool {
        var code: SecStaticCode?
        var required: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &required) == errSecSuccess,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code, let required else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), required) == errSecSuccess
    }

    static func adHocRequirement(at url: URL, verifyNestedCode: Bool = false) -> String? {
        var code: SecStaticCode?
        var information: CFDictionary?
        let checks = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures |
            (verifyNestedCode ? kSecCSCheckNestedCode : 0))
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, checks, nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let fields = information as? [String: Any],
              let flags = fields[kSecCodeInfoFlags as String] as? UInt32,
              flags & 0x0002 != 0, // kSecCodeSignatureAdhoc in CSCommon.h
              let hash = fields[kSecCodeInfoUnique as String] as? Data, hash.count == 20 else { return nil }
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        return "cdhash H\"\(hex)\""
    }

    static func requirement(identifier: String, team: String) -> String? {
        guard validIdentifier(identifier), team.utf8.count == 10,
              team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else { return nil }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }
}
