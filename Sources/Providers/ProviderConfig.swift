import Foundation

/// The `reasoning.effort` an Execute task sends: how much the model reasons before each step. Nothing else about the
/// request changes: not the picture, not the service tier, and not the model check or warm-up, which always send `low`.
public enum ReasoningEffort: String, CaseIterable, Sendable {
    case noReasoning = "none", low, medium, high, xhigh, max

    /// Every model offered here supports it, and it was the only setting before there was a choice.
    public static let standard = ReasoningEffort.low
}

/// A model setup offers by name, with the fixed efforts its OpenAI model page lists.
public struct OpenAIModel: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let efforts: [ReasoningEffort]

    /// From developers.openai.com/api/docs/models, December 2026. Sol and Astra reject `none`.
    public static let terra = OpenAIModel(id: "gpt-6.1-terra", name: "GPT-6.1 Terra", efforts: ReasoningEffort.allCases)
    public static let sol = OpenAIModel(id: "gpt-6.2-sol", name: "GPT-6.2 Sol", efforts: [.low, .medium, .high, .xhigh, .max])
    public static let astra = OpenAIModel(id: "gpt-6.3-astra", name: "GPT-6.3 Astra", efforts: [.low, .medium, .high, .xhigh, .max])
    public static let offered = [terra, sol, astra]

    /// The efforts a model may be sent. A model typed by hand gets what setup offered before it listed models:
    /// `low`, and `none` for someone who knows the model takes it.
    public static func efforts(for model: String) -> [ReasoningEffort] {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return offered.first { $0.id == name }?.efforts ?? [.noReasoning, .low]
    }
}

/// One OpenAI model connection. Lives in memory only; the key is never part of `description`,
/// `debugDescription`, mirrors, or any request other than one to `endpoint`.
public struct ProviderConfig: Sendable {
    /// Fixed, so what the app says about where pictures and keys go cannot differ from where they go.
    static let endpoint = URL(string: "https://api.openai.com/v1/responses")!

    public let model: String
    public let apiKey: String?
    public let effort: ReasoningEffort

    public init(model: String, apiKey: String? = nil, effort: ReasoningEffort = .standard) {
        self.model = model
        self.apiKey = apiKey
        self.effort = effort
    }

    /// Whether the model accepts the effort, so a task is never sent one its model page leaves out.
    public var supportsEffort: Bool { OpenAIModel.efforts(for: model).contains(effort) }

    /// Host that receives pictures and instructions.
    public var destinationHost: String { Self.endpoint.host ?? "" }

    /// Checks everything that can be checked without the network.
    public func validate() throws {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200, !name.contains(where: { $0.isNewline }) else {
            throw ProviderError.invalidConfig("The model name is empty or not valid.")
        }
        guard supportsEffort else {
            throw ProviderError.invalidConfig("\(model) does not take the reasoning effort \(effort.rawValue).")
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
