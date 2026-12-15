import Foundation
import SkySteerCore

/// Remembers, per host and model, that the server refused `service_tier`, so later requests skip it
/// instead of paying for a rejected round trip every turn.
package enum TierMemory {
    private static let lock = NSLock()
    private static var unsupported: Set<String> = []

    package static func key(host: String?, model: String) -> String { "\(host ?? "")|\(model)" }

    package static func markUnsupported(_ key: String) {
        lock.lock()
        unsupported.insert(key)
        lock.unlock()
    }

    package static func isUnsupported(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return unsupported.contains(key)
    }

    package static func reset() {
        lock.lock()
        unsupported = []
        lock.unlock()
    }
}

/// Keeps priming to one request per host and model within `minInterval`.
package enum PrimeThrottle {
    private static let lock = NSLock()
    private static var last: [String: TimeInterval] = [:]

    package static func claim(_ key: String, minInterval: TimeInterval, now: TimeInterval = labNow()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let previous = last[key], now - previous < minInterval { return false }
        last[key] = now
        return true
    }

    static func reset() {
        lock.lock()
        last = [:]
        lock.unlock()
    }
}

extension ProviderFactory {
    /// Warms the connection and the server path for this configuration with a synthetic picture.
    /// Call it when the user opens "Type a task" or "Talk", or right after a successful model check.
    /// Only OpenAI is primed; other providers and configurations without a key are skipped.
    /// Returns the priming time, or nil when skipped or failed. Never throws and never runs a command.
    @discardableResult
    public static func prime(_ config: ProviderConfig, minInterval: TimeInterval = 20,
                             transport: (any HTTPTransport)? = nil) async -> TimeInterval? {
        guard config.kind == .openai, !(config.apiKey ?? "").isEmpty,
              let client = try? OpenAIResponsesClient(config: config, transport: transport) else { return nil }
        let key = "\(config.destinationHost)|\(config.model)"
        guard PrimeThrottle.claim(key, minInterval: minInterval) else { return nil }
        return try? await client.prime()
    }
}
