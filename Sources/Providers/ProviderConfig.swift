import Foundation
import SkySteerCore

/// The four request formats SkySteer can speak. The user always picks one explicitly;
/// SkySteer never guesses a provider from the shape of an API key.
public enum ProviderKind: String, Sendable, CaseIterable {
    case openai, gemini, anthropic, compatible

    /// Alias for `.compatible`: any server implementing OpenAI Chat Completions
    /// (Ollama, vLLM, DeepSeek-V4.1-Flash deployments, OpenRouter, ...).
    public static var openaiCompatible: ProviderKind { .compatible }

    public var displayName: String {
        switch self {
        case .openai: return "OpenAI"
        case .gemini: return "Google Gemini"
        case .anthropic: return "Anthropic Claude"
        case .compatible: return "OpenAI-compatible server"
        }
    }

    /// Model used when the user does not pick one. Only OpenAI has a vetted default.
    public var defaultModel: String? {
        switch self {
        case .openai: return "gpt-6.1-terra"
        case .gemini, .anthropic, .compatible: return nil
        }
    }

    /// The single environment variable the CLI reads for this provider.
    public var environmentVariable: String {
        switch self {
        case .openai: return "OPENAI_API_KEY"
        case .gemini: return "GEMINI_API_KEY"
        case .anthropic: return "ANTHROPIC_API_KEY"
        case .compatible: return "COMPATIBLE_API_KEY"
        }
    }

    /// API root used when the configuration does not name one.
    public var defaultBaseURL: URL? {
        switch self {
        case .openai: return URL(string: "https://api.openai.com/v1")
        case .gemini: return URL(string: "https://generativelanguage.googleapis.com/v1beta")
        case .anthropic: return URL(string: "https://api.anthropic.com/v1")
        case .compatible: return nil
        }
    }

    /// Whether requests without a key are allowed (local servers often have no auth).
    public var keyIsOptional: Bool { self == .compatible }
}

/// Runtime configuration for one model connection. Lives in memory only; the key is never
/// part of `description`, `debugDescription`, mirrors, or any request other than its own provider.
public struct ProviderConfig: Sendable {
    public let kind: ProviderKind
    public let model: String
    public let baseURL: URL?
    public let apiKey: String?
    /// Idle timeout for one request, in seconds.
    public let timeout: TimeInterval

    public init(kind: ProviderKind, model: String, baseURL: URL? = nil, apiKey: String? = nil,
                timeout: TimeInterval = 60) {
        self.kind = kind
        self.model = model
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.timeout = timeout
    }

    /// Reads only the environment variable that belongs to `kind`.
    public static func fromEnvironment(kind: ProviderKind, model: String? = nil, baseURL: URL? = nil,
                                       environment: [String: String] = ProcessInfo.processInfo.environment,
                                       timeout: TimeInterval = 60) throws -> ProviderConfig {
        guard let model = (model ?? kind.defaultModel).flatMap(Self.cleanModel) else {
            throw ProviderError.invalidConfig("Choose a model for \(kind.displayName).")
        }
        let key = environment[kind.environmentVariable].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return ProviderConfig(kind: kind, model: model, baseURL: baseURL,
                              apiKey: (key?.isEmpty ?? true) ? nil : key, timeout: timeout)
    }

    /// The API root after validation: HTTPS for remote hosts, plain HTTP only for explicit loopback,
    /// no credentials, query or fragment inside the URL.
    public func resolvedBaseURL() throws -> URL {
        guard let url = baseURL ?? kind.defaultBaseURL else {
            throw ProviderError.invalidConfig("An OpenAI-compatible provider needs a base URL such as http://127.0.0.1:11434/v1.")
        }
        try Self.validate(url)
        return url
    }

    /// The exact URL a model request is sent to.
    public func endpoint() throws -> URL {
        let root = try resolvedBaseURL()
        switch kind {
        case .openai: return Self.appending(root, "responses")
        case .anthropic: return Self.appending(root, "messages")
        case .compatible: return Self.appending(root, "chat/completions")
        case .gemini:
            guard let name = Self.cleanModel(model) else { throw ProviderError.invalidConfig("The model name is empty.") }
            let id = name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
            guard id.unicodeScalars.allSatisfy(allowed.contains) else {
                throw ProviderError.invalidConfig("The Gemini model name has unsupported characters.")
            }
            return Self.appending(root, "models/\(id):generateContent")
        }
    }

    /// Host that will receive screenshots and instructions, for display before connecting.
    public var destinationHost: String {
        guard let url = baseURL ?? kind.defaultBaseURL, let host = url.host else { return "not configured" }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }

    /// One English sentence telling the user where data goes.
    public var disclosure: String {
        "Screenshots and task text will be sent to \(destinationHost) (\(kind.displayName), model \(model))."
    }

    /// Checks everything that can be checked without the network.
    public func validate() throws {
        guard Self.cleanModel(model) != nil else { throw ProviderError.invalidConfig("The model name is empty.") }
        _ = try endpoint()
        if !kind.keyIsOptional, (apiKey ?? "").isEmpty { throw ProviderError.missingKey(kind) }
        guard timeout.isFinite, timeout > 0 else { throw ProviderError.invalidConfig("The timeout must be positive.") }
    }

    static func cleanModel(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200, !trimmed.contains(where: { $0.isNewline }) else { return nil }
        return trimmed
    }

    static func validate(_ url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), let host = components.host, !host.isEmpty else {
            throw ProviderError.invalidConfig("The base URL is not valid.")
        }
        guard components.user == nil, components.password == nil else {
            throw ProviderError.invalidConfig("The base URL must not contain credentials.")
        }
        guard components.query == nil, components.fragment == nil else {
            throw ProviderError.invalidConfig("The base URL must not contain a query or fragment.")
        }
        switch scheme {
        case "https": return
        case "http" where isLoopback(host): return
        case "http": throw ProviderError.invalidConfig("Plain HTTP is only allowed for loopback addresses; use HTTPS.")
        default: throw ProviderError.invalidConfig("The base URL must use HTTPS.")
        }
    }

    static func isLoopback(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h == "::1" { return true }
        let parts = h.split(separator: ".")
        return parts.count == 4 && parts.first == "127" && parts.allSatisfy { UInt8($0) != nil }
    }

    static func appending(_ root: URL, _ path: String) -> URL {
        var text = root.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return URL(string: text + "/" + path) ?? root
    }
}

extension ProviderConfig: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "ProviderConfig(kind: \(kind.rawValue), model: \(model), host: \(destinationHost), key: \(apiKey == nil ? "none" : "set"))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["kind": kind, "model": model, "host": destinationHost,
                                "key": apiKey == nil ? "none" : "redacted"])
    }
}
