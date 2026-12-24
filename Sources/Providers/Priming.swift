import Foundation
import CueCore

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

/// Remembers, per host and model, that the server refused the mark that says how far a prompt may be cached.
package enum CacheMemory {
    private static let lock = NSLock()
    private static var refused: Set<String> = []

    package static func markRefused(_ key: String) { lock.withLock { _ = refused.insert(key) } }
    package static func isRefused(_ key: String) -> Bool { lock.withLock { refused.contains(key) } }
    package static func reset() { lock.withLock { refused = [] } }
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
}

/// Remembers which local model took a request only without `reasoning_effort`, so the picture is not uploaded twice every turn.
/// Forgotten when Cue quits, as another server may be there next time.
package enum EffortMemory {
    private static let lock = NSLock()
    private static var refused: Set<String> = []

    package static func key(_ url: URL?, model: String) -> String { "\(url?.absoluteString ?? "")|\(model)" }
    package static func markRefused(_ key: String) { lock.withLock { _ = refused.insert(key) } }
    package static func isRefused(_ key: String) -> Bool { lock.withLock { refused.contains(key) } }
    package static func reset() { lock.withLock { refused = [] } }
}
