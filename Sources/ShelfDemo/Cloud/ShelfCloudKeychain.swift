import Foundation
import Security

/// The existing cloud entries use the macOS file-based keychain. Keep their
/// service/account identifiers and ACLs intact. No automatic credential migration.
@MainActor enum ShelfCloudKeychain {
    enum ReadResult {
        case data(Data)
        case missing
        case unavailable(OSStatus)
    }
    private static func perform(interactive: Bool, _ operation: () -> OSStatus) -> OSStatus {
        withInteraction(interactive: interactive, readState: {
            var previous = DarwinBoolean(false)
            let result = SecKeychainGetUserInteractionAllowed(&previous)
            return (result, previous.boolValue)
        }, setState: { SecKeychainSetUserInteractionAllowed($0) }, operation: operation)
    }
    // Injectable state operations make the scope and failure paths testable
    // without opening or altering the user's keychain.
    static func withInteraction(interactive: Bool, readState: () -> (OSStatus, Bool),
                                setState: (Bool) -> OSStatus, operation: () -> OSStatus) -> OSStatus {
        if interactive { return operation() }
        // The file-based keychain has a legacy process-wide interaction switch.
        // All cloud calls are MainActor-serialized and this scope never suspends.
        let (get, previous) = readState()
        guard get == errSecSuccess else { return get }
        let set = setState(false)
        guard set == errSecSuccess else { return set }
        let result = operation()
        let restored = setState(previous)
        return restored == errSecSuccess ? result : restored
    }
    static func read(_ query: [String: Any], interactive: Bool = false) -> ReadResult {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = perform(interactive: interactive) { SecItemCopyMatching(q as CFDictionary, &item) }
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess else { return .unavailable(status) }
        guard let data = item as? Data else { return .unavailable(errSecDecode) }
        return .data(data)
    }
    static func write(_ data: Data, query: [String: Any], interactive: Bool) -> OSStatus {
        perform(interactive: interactive) {
            let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            guard status == errSecItemNotFound else { return status }
            var add = query
            add[kSecValueData as String] = data
            // Default ACL authorizes the signed creator; never grant access to all apps.
            return SecItemAdd(add as CFDictionary, nil)
        }
    }
}
