import AssistantCore
import Foundation
import Security

/// API keys and ChatGPT tokens live in the user's login Keychain, never in preferences or logs.
struct KeychainStore: SecretStore {
    private static let service = "local.desktop-assistant"

    private func query(_ name: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service, kSecAttrAccount: name]
    }

    func read(_ name: String) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query(name).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        return result as? Data
    }

    /// Checks for an item without reading its secret, which could prompt the user.
    func contains(_ name: String) -> Bool {
        SecItemCopyMatching(query(name).merging([kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    func write(_ data: Data?, name: String) throws {
        guard let data else {
            let status = SecItemDelete(query(name) as CFDictionary)
            return status == errSecItemNotFound ? () : try check(status)
        }
        let status = SecItemUpdate(query(name) as CFDictionary, [kSecValueData: data] as CFDictionary)
        guard status == errSecItemNotFound else { return try check(status) }
        try check(SecItemAdd(query(name).merging([kSecValueData: data, kSecAttrLabel: "Desktop Assistant – \(name)"]) { $1 } as CFDictionary, nil))
    }

    private func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        throw ProviderError(code: "keychain", message: "The Keychain couldn’t be used: \(reason)")
    }
}
