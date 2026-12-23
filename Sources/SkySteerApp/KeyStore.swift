import Foundation
import Security

/// The pasted keys in the login Keychain, one item for each provider, so they outlive a restart. Readable only while the Mac is unlocked and
/// never synced to other devices. Only Forget Key removes one. Never logged.
enum KeyStore {
    private static let service = "io.github.withalignai.skysteer"

    private static func account(_ owner: KeyOwner) -> String {
        switch owner {
        case .openAI: return "OpenAI API key"
        case .anthropic: return "Anthropic API key"
        }
    }

    private static func query(_ owner: KeyOwner) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account(owner)]
    }

    static func load(_ owner: KeyOwner) -> String? {
        var item: CFTypeRef?
        var search = query(owner)
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        guard SecItemCopyMatching(search as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    /// Replaces any saved key. False when the Keychain refused it.
    @discardableResult
    static func save(_ key: String, for owner: KeyOwner) -> Bool {
        let data = Data(key.utf8)
        let update = SecItemUpdate(query(owner) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var item = query(owner)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrLabel as String] = "Open Voice Cursor " + account(owner)
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ owner: KeyOwner) {
        SecItemDelete(query(owner) as CFDictionary)
    }
}
