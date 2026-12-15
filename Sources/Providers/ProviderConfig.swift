import Foundation

/// One OpenAI model connection. Lives in memory only; the key is never part of `description`,
/// `debugDescription`, mirrors, or any request other than one to `endpoint`.
public struct ProviderConfig: Sendable {
    /// Fixed, so what the app says about where pictures and keys go cannot differ from where they go.
    static let endpoint = URL(string: "https://api.openai.com/v1/responses")!

    public let model: String
    public let apiKey: String?

    public init(model: String, apiKey: String? = nil) {
        self.model = model
        self.apiKey = apiKey
    }

    /// Host that receives pictures and instructions.
    public var destinationHost: String { Self.endpoint.host ?? "" }

    /// Checks everything that can be checked without the network.
    public func validate() throws {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200, !name.contains(where: { $0.isNewline }) else {
            throw ProviderError.invalidConfig("The model name is empty or not valid.")
        }
        if (apiKey ?? "").isEmpty { throw ProviderError.missingKey }
    }
}

extension ProviderConfig: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "ProviderConfig(model: \(model), host: \(destinationHost), key: \(apiKey == nil ? "none" : "set"))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["model": model, "host": destinationHost, "key": apiKey == nil ? "none" : "redacted"])
    }
}
