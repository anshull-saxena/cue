import Foundation
import Security

/// What a stored key is used for. Model and transcription keys are kept apart even for the same provider.
public enum KeyPurpose: String, Sendable, CaseIterable {
    case model, transcription
}

/// Identity of one stored key: provider, normalized origin and purpose. A custom address never
/// inherits another provider's key because the origin is part of the identity.
public struct KeyIdentity: Sendable, Equatable, Hashable {
    public let kind: ProviderKind
    public let origin: String
    public let purpose: KeyPurpose

    public init(kind: ProviderKind, origin: String, purpose: KeyPurpose) {
        self.kind = kind
        self.origin = origin
        self.purpose = purpose
    }

    /// Identity for a configuration; the origin is `scheme://host[:port]` in lowercase.
    public init(config: ProviderConfig, purpose: KeyPurpose = .model) throws {
        let url = try config.resolvedBaseURL()
        self.init(kind: config.kind, origin: Self.origin(of: url), purpose: purpose)
    }

    public static func origin(of url: URL) -> String {
        let scheme = (url.scheme ?? "https").lowercased()
        let host = (url.host ?? "").lowercased()
        let defaultPort = scheme == "https" ? 443 : 80
        if let port = url.port, port != defaultPort { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    public var account: String { "\(kind.rawValue)|\(origin)|\(purpose.rawValue)" }
}

/// Minimal storage interface so the app can swap in an in-memory store for tests.
public protocol KeyStore: Sendable {
    func save(_ key: String, for identity: KeyIdentity) throws
    func load(_ identity: KeyIdentity) throws -> String?
    func delete(_ identity: KeyIdentity) throws
}

public struct KeyStoreError: Error, Equatable, Sendable, LocalizedError {
    public let status: Int32
    public var errorDescription: String? { "The Keychain operation failed (\(status))." }
}

/// Stores keys as generic passwords in the login Keychain, only when the user chose "remember".
/// Items are device-only and readable only while the Mac is unlocked.
public struct KeychainKeyStore: KeyStore {
    public let service: String

    public init(service: String = "dev.skysteer.api-key") { self.service = service }

    private func query(_ identity: KeyIdentity) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: identity.account]
    }

    public func save(_ key: String, for identity: KeyIdentity) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try delete(identity) }
        let data = Data(trimmed.utf8)
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(query(identity) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(identity)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            add[kSecAttrLabel as String] = "SkySteer \(identity.kind.displayName) key"
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeyStoreError(status: status) }
    }

    public func load(_ identity: KeyIdentity) throws -> String? {
        var q = query(identity)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw KeyStoreError(status: status) }
        return String(data: data, encoding: .utf8)
    }

    public func delete(_ identity: KeyIdentity) throws {
        let status = SecItemDelete(query(identity) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyStoreError(status: status) }
    }
}

/// Process-local store, for "use for this session only" and for tests.
public final class MemoryKeyStore: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [KeyIdentity: String] = [:]

    public init() {}

    public func save(_ key: String, for identity: KeyIdentity) throws {
        lock.lock(); defer { lock.unlock() }
        items[identity] = key
    }

    public func load(_ identity: KeyIdentity) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return items[identity]
    }

    public func delete(_ identity: KeyIdentity) throws {
        lock.lock(); defer { lock.unlock() }
        items[identity] = nil
    }
}

extension ProviderConfig {
    /// Returns a copy that uses `apiKey`.
    public func with(apiKey: String?) -> ProviderConfig {
        ProviderConfig(kind: kind, model: model, baseURL: baseURL, apiKey: apiKey, timeout: timeout)
    }

    /// Fills the key from `store` for this exact provider, origin and purpose, if one is saved.
    public func withStoredKey(from store: any KeyStore, purpose: KeyPurpose = .model) throws -> ProviderConfig {
        guard apiKey == nil else { return self }
        return with(apiKey: try store.load(KeyIdentity(config: self, purpose: purpose)))
    }
}
