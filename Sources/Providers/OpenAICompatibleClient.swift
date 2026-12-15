import Foundation
import SkySteerCore

/// OpenAI Chat Completions format for local or third-party servers (Ollama, vLLM,
/// DeepSeek-V4.1-Flash deployments, OpenRouter). Non-streaming; only one message that finished
/// with `stop` is released. The model must accept images; text-only endpoints fail the vision check.
public struct OpenAICompatibleClient: ModelClient {
    static let maxBodyBytes = 4 * 1024 * 1024

    public let config: ProviderConfig
    public let maxTokens: Int
    private let endpoint: URL
    private let apiKey: String?
    private let transport: any HTTPTransport

    public init(config: ProviderConfig, maxTokens: Int = 1024, transport: (any HTTPTransport)? = nil) throws {
        guard config.kind == .compatible else { throw ProviderError.invalidConfig("This client only serves OpenAI-compatible servers.") }
        try config.validate()
        self.config = config
        self.maxTokens = maxTokens
        endpoint = try config.endpoint()
        apiKey = (config.apiKey ?? "").isEmpty ? nil : config.apiKey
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
        if let apiKey { r.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        return r
    }

    func body(_ request: TurnRequest) throws -> [String: Any] {
        let image = try ImageEncoder.base64JPEG(request.observation.frame)
        return [
            "model": config.model,
            "stream": false,
            "temperature": 0,
            "max_tokens": maxTokens,
            "messages": [
                ["role": "system", "content": Prompt.system],
                ["role": "user", "content": [
                    ["type": "text", "text": Prompt.userText(request)],
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + image]] as [String: Any],
                ]] as [String: Any],
            ],
        ]
    }

    private struct Reply: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: Content?
                let tool_calls: [ToolCall]?
                let refusal: String?
            }
            struct ToolCall: Decodable { let id: String? }
            let message: Message?
            let finish_reason: String?
        }
        let choices: [Choice]?
    }

    /// `content` is a string on most servers and an array of typed parts on some.
    private enum Content: Decodable {
        case text(String)
        case parts([Part])

        struct Part: Decodable {
            let type: String?
            let text: String?
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let s = try? container.decode(String.self) { self = .text(s); return }
            self = .parts(try container.decode([Part].self))
        }

        var text: String {
            switch self {
            case .text(let s): return s
            case .parts(let parts): return parts.filter { ($0.type ?? "text") == "text" }.compactMap(\.text).joined()
            }
        }
    }

    static func interpret(_ data: Data) throws -> [ModelEvent] {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw ProviderError.invalidResponse("The server response could not be read.")
        }
        guard let choice = reply.choices?.first, let message = choice.message else {
            throw ProviderError.refused("no message")
        }
        if let calls = message.tool_calls, !calls.isEmpty { throw ProviderError.invalidResponse("The model tried to use a tool.") }
        if let refusal = message.refusal, !refusal.isEmpty { throw ProviderError.refused("the model declined the request") }
        let text = stripThinking(message.content?.text ?? "")
        switch choice.finish_reason ?? "" {
        case "stop":
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ProviderError.refused("empty reply") }
            return [.delta(text), .completed]
        case "length":
            return [.truncated("length")]
        case "content_filter":
            throw ProviderError.refused("content filter")
        case let reason:
            throw ProviderError.refused("stopped for \(reason.isEmpty ? "unknown reason" : reason)")
        }
    }

    /// Some local reasoning models inline their reasoning in `<think>` tags; it is never a command.
    static func stripThinking(_ text: String) -> String {
        var out = text
        while let open = out.range(of: "<think>") {
            guard let close = out.range(of: "</think>", range: open.upperBound..<out.endIndex) else {
                out.removeSubrange(open.lowerBound..<out.endIndex)
                break
            }
            out.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
