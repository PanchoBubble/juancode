import Foundation
import Security

// `Pairing` (the `juancode://pair` link) lives in JuancodeWire so the Mac's host
// switcher parses it the same way (juancode-5gf0). `swiftc` builds of the checks
// compile that file into this module instead.
#if canImport(JuancodeWire)
import JuancodeWire
#endif

/// The pairing lives in the Keychain: it holds the bearer token.
enum PairingStore {
    private static var query: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.juanone.juancode.pairing",
        kSecAttrAccount as String: "default",
    ] }

    /// Most recently selected Mac first. Decode the original single-Mac format too.
    static func decode(_ data: Data) throws -> [Pairing] {
        let decoder = JSONDecoder()
        if let pairings = try? decoder.decode([Pairing].self, from: data) { return pairings }
        return [try decoder.decode(Pairing.self, from: data)]
    }

    static func load() throws -> [Pairing] {
        var q = query
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = out as? Data else { throw failure(status) }
        return try decode(data)
    }

    static func selecting(_ pairing: Pairing, in saved: [Pairing]) -> [Pairing] {
        [pairing] + saved.filter { $0.server != pairing.server }
    }

    static func save(_ pairings: [Pairing]) throws {
        let data = try JSONEncoder().encode(pairings)
        // Update in place so a failed write never deletes the existing credentials.
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw failure(status) }
    }

    private static func failure(_ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
            NSLocalizedDescriptionKey: "Could not access saved devices (Keychain \(status))."
        ])
    }
}
