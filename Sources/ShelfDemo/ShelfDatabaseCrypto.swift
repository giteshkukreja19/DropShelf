import Foundation
import CryptoKit
import Security

/// Local authenticated metadata encryption. No network, synchronizable Keychain
/// entry, external dependency or plaintext fallback. The domain is authenticated
/// so a valid favourites envelope cannot be substituted for a shelf envelope.
@MainActor enum ShelfDatabaseCrypto {
    enum Domain: String, CaseIterable { case shelves, favourites }
    enum Failure: LocalizedError {
        case missingKey, invalidKey, invalidEnvelope, keychain(OSStatus)
        var errorDescription: String? {
            switch self {
            case .missingKey: return "The local database encryption key is missing. Restore the original Keychain item; encrypted data has been preserved."
            case .invalidKey: return "The local database encryption key is invalid. No replacement key was generated."
            case .invalidEnvelope: return "The encrypted database format is invalid or unsupported."
            case .keychain(let status): return "The local Keychain is unavailable (\(status)). Unlock it or authorize DropShelf, then reopen the app."
            }
        }
    }
    private static let header = Data("DropShelf.Sealed.v1\n".utf8)
    private static var keys: [Domain: SymmetricKey] = [:]
    private static func query(_ domain: Domain) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.boski.dropshelf.local-database.v1",
         kSecAttrAccount as String: domain.rawValue]
    }
    private static func decodeKey(_ data: Data) throws -> SymmetricKey {
        guard data.count == 32 else { throw Failure.invalidKey }
        return SymmetricKey(data: data)
    }
    private static func key(_ domain: Domain, allowCreate: Bool) throws -> SymmetricKey {
        if let key = keys[domain] { return key }
        let q = query(domain)
        // First access may need the macOS Keychain authorization dialog after
        // signing changes. Cache only in memory for the running process.
        switch ShelfCloudKeychain.read(q, interactive: true) {
        case .data(let data):
            let key = try decodeKey(data); keys[domain] = key; return key
        case .unavailable(let status): throw Failure.keychain(status)
        case .missing:
            guard allowCreate else { throw Failure.missingKey }
        }
        let generated = SymmetricKey(size: .bits256)
        let bytes = generated.withUnsafeBytes { Data($0) }
        var add = q
        add[kSecValueData as String] = bytes
        add[kSecAttrLabel as String] = "DropShelf local database (\(domain.rawValue))"
        // Create only; never SecItemUpdate or delete an existing encryption key.
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else { throw Failure.keychain(status) }
        switch ShelfCloudKeychain.read(q, interactive: true) {
        case .data(let data):
            if status == errSecSuccess && data != bytes { throw Failure.invalidKey }
            let key = try decodeKey(data); keys[domain] = key; return key
        case .missing: throw Failure.missingKey
        case .unavailable(let status): throw Failure.keychain(status)
        }
    }
    private static func aad(_ domain: Domain) -> Data { header + Data(domain.rawValue.utf8) }
    static func seal(_ plaintext: Data, using key: SymmetricKey, domain: Domain) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: aad(domain))
        guard let combined = box.combined else { throw Failure.invalidEnvelope }
        return header + combined
    }
    static func open(_ envelope: Data, using key: SymmetricKey, domain: Domain) throws -> Data {
        guard envelope.starts(with: header), envelope.count >= header.count + 28 else { throw Failure.invalidEnvelope }
        let box = try AES.GCM.SealedBox(combined: Data(envelope.dropFirst(header.count)))
        return try AES.GCM.open(box, using: key, authenticating: aad(domain))
    }
    static func store(at legacyURL: URL, domain: Domain) -> ShelfProtectedStore {
        ShelfProtectedStore(legacyURL: legacyURL, seal: { data, allowCreate in
            try seal(data, using: key(domain, allowCreate: allowCreate), domain: domain)
        }, open: { data in
            try open(data, using: key(domain, allowCreate: false), domain: domain)
        })
    }
    static func prepareNewStore(_ domain: Domain) throws { _ = try key(domain, allowCreate: true) }
}
