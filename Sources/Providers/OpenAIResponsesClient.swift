import Foundation
import SkySteerCore

/// OpenAI Responses API with SSE streaming. Text deltas are forwarded as they arrive so the
/// session can act on the first complete command line and cancel the rest.
public struct OpenAIResponsesClient: ModelClient {
    public static let defaultModel = "gpt-6.1-terra"
    /// Upper bound on streamed text per reply; anything larger is treated as a protocol error.
    static let maxOutputBytes = 256 * 1024

    public let config: ProviderConfig
    public let effort: String?
    private let endpoint: URL
    private let apiKey: String
    private let transport: any HTTPTransport

    public init(config: ProviderConfig, effort: String? = "low", transport: (any HTTPTransport)? = nil) throws {
        guard config.kind == .openai else { throw ProviderError.invalidConfig("This client only serves OpenAI.") }
        try config.validate()
        self.config = config
        self.effort = effort
        endpoint = try config.endpoint()
        apiKey = config.apiKey ?? ""
        self.transport = transport ?? URLSessionTransport(timeout: config.timeout)
    }

    public func stream(_ request: TurnRequest) -> ModelStream {
        makeModelStream { [self] box in
            let urlRequest = try self.urlRequest(request)
            let body = try await openChecked(transport, urlRequest)
            var parser = SSEParser()
            var total = 0
            for try await chunk in body {
                for event in try parser.feed(chunk) {
                    guard let output = try Self.interpret(event.data) else { continue }
                    if case .delta(let text) = output {
                        total += text.utf8.count
                        guard total <= Self.maxOutputBytes else {
                            throw ProviderError.invalidResponse("The reply was too long.")
                        }
                        box.yield(output)
                        continue
                    }
                    box.yield(output)
                    return
                }
            }
            try Task.checkCancellation()
            throw ProviderError.streamEnded
        }
    }

    func urlRequest(_ request: TurnRequest) throws -> URLRequest {
        var r = try jsonRequest(endpoint, body: try body(request), timeout: config.timeout, stream: true)
        r.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return r
    }

    func body(_ request: TurnRequest) throws -> [String: Any] {
        let image = try ImageEncoder.base64JPEG(request.observation.frame)
        var body: [String: Any] = [
            "model": config.model,
            "stream": true,
            "store": false,
            "max_output_tokens": 4000,
            "instructions": Prompt.system,
            "input": [[
                "role": "user",
                "content": [
                    ["type": "input_text", "text": Prompt.userText(request)],
                    ["type": "input_image", "detail": "high", "image_url": "data:image/jpeg;base64," + image],
                ],
            ] as [String: Any]],
        ]
        if let effort { body["reasoning"] = ["effort": effort] }
        return body
    }

    private struct ServerEvent: Decodable {
        struct Failure: Decodable {
            let code: String?
            let type: String?
        }
        struct Response: Decodable {
            struct Incomplete: Decodable { let reason: String? }
            let incomplete_details: Incomplete?
            let error: Failure?
        }
        let type: String
        let delta: String?
        let response: Response?
        let error: Failure?
        let code: String?
    }

    /// Maps one SSE `data` payload. Returns nil for events that carry nothing for the session.
    static func interpret(_ data: String) throws -> ModelEvent? {
        if data == "[DONE]" { return nil }
        guard let event = try? JSONDecoder().decode(ServerEvent.self, from: Data(data.utf8)) else {
            throw ProviderError.invalidResponse("The stream contained an unreadable event.")
        }
        switch event.type {
        case "response.output_text.delta":
            return event.delta.flatMap { $0.isEmpty ? nil : ModelEvent.delta($0) }
        case "response.completed":
            return .completed
        case "response.incomplete":
            return .truncated(event.response?.incomplete_details?.reason ?? "incomplete")
        case "response.refusal.delta", "response.refusal.done":
            throw ProviderError.refused("the model declined the request")
        case "response.failed":
            throw failure(event.response?.error)
        case "error":
            throw failure(event.error ?? ServerEvent.Failure(code: event.code, type: nil))
        default:
            return nil
        }
    }

    private static func failure(_ f: ServerEvent.Failure?) -> ProviderError {
        let code = (f?.code ?? f?.type ?? "").lowercased()
        if code.contains("insufficient_quota") { return .quotaExceeded }
        if code.contains("rate_limit") { return .rateLimited(retryAfter: nil) }
        if code.contains("invalid_api_key") { return .unauthorized }
        if code.contains("server_error") || code.contains("overloaded") { return .server(status: 500) }
        if code.contains("image") { return .badRequest(status: 400) }
        return .invalidResponse("The provider reported a failure while answering.")
    }
}
