import Foundation
import SkySteerCore

/// Anthropic Messages API. Whole-body: only text blocks of a reply that ended with `end_turn`
/// are released. Thinking blocks are ignored; tool use and refusals are errors.
public struct AnthropicClient: ModelClient {
    public static let apiVersion = "2023-06-01"
    static let maxBodyBytes = 4 * 1024 * 1024

    public let config: ProviderConfig
    public let maxTokens: Int
    private let endpoint: URL
    private let apiKey: String
    private let transport: any HTTPTransport

    public init(config: ProviderConfig, maxTokens: Int = 1024, transport: (any HTTPTransport)? = nil) throws {
        guard config.kind == .anthropic else { throw ProviderError.invalidConfig("This client only serves Anthropic.") }
        try config.validate()
        self.config = config
        self.maxTokens = maxTokens
        endpoint = try config.endpoint()
        apiKey = config.apiKey ?? ""
        self.transport = transport ?? URLSessionTransport.shared(timeout: config.timeout)
    }

    public func stream(_ request: TurnRequest) -> ModelStream {
        makeModelStream { [self] box in
            let body = try await openChecked(transport, try urlRequest(request))
            let data = try await collectBody(body, limit: Self.maxBodyBytes)
            for event in try Self.interpret(data) { box.yield(event) }
        }
    }

    func urlRequest(_ request: TurnRequest) throws -> URLRequest {
        var r = try jsonRequest(endpoint, body: try body(request), timeout: config.timeout)
        r.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        r.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        return r
    }

    func body(_ request: TurnRequest) throws -> [String: Any] {
        let image = try ImageEncoder.base64JPEG(request.observation.frame)
        return [
            "model": config.model,
            "max_tokens": maxTokens,
            "system": Prompt.system,
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": image]] as [String: Any],
                    ["type": "text", "text": Prompt.userText(request)],
                ],
            ] as [String: Any]],
        ]
    }

    private struct Reply: Decodable {
        struct Block: Decodable {
            let type: String
            let text: String?
        }
        let content: [Block]?
        let stop_reason: String?
    }

    static func interpret(_ data: Data) throws -> [ModelEvent] {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw ProviderError.invalidResponse("The Anthropic response could not be read.")
        }
        let blocks = reply.content ?? []
        if blocks.contains(where: { $0.type == "tool_use" || $0.type == "server_tool_use" }) {
            throw ProviderError.invalidResponse("The model tried to use a tool.")
        }
        let text = blocks.filter { $0.type == "text" }.compactMap(\.text).joined()
        switch reply.stop_reason ?? "" {
        case "end_turn":
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ProviderError.refused("empty reply") }
            return [.delta(text), .completed]
        case "max_tokens":
            return [.truncated("max_tokens")]
        case "refusal":
            throw ProviderError.refused("the model declined the request")
        case let reason:
            throw ProviderError.refused("stopped for \(reason.isEmpty ? "unknown reason" : reason)")
        }
    }
}
