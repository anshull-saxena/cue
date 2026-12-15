import Foundation
import SkySteerCore

/// OpenAI Responses API with SSE streaming. Text deltas are forwarded as they arrive so the
/// session can act on the first complete command line and cancel the rest.
public struct OpenAIResponsesClient: ModelClient {
    public static let defaultModel = "gpt-6.1-terra"
    /// Upper bound on streamed text per reply; anything larger is treated as a protocol error.
    static let maxOutputBytes = 256 * 1024

    public static let defaultServiceTier = "fast"

    public let config: ProviderConfig
    public let effort: String?
    /// Requested processing tier; nil sends no `service_tier`. If the server refuses the field,
    /// the request is sent once more without it and the tier is skipped for this host and model.
    public let serviceTier: String?
    private let endpoint: URL
    private let apiKey: String
    private let transport: any HTTPTransport

    public init(config: ProviderConfig, effort: String? = "low", serviceTier: String? = OpenAIResponsesClient.defaultServiceTier,
                transport: (any HTTPTransport)? = nil) throws {
        guard config.kind == .openai else { throw ProviderError.invalidConfig("This client only serves OpenAI.") }
        try config.validate()
        self.config = config
        self.effort = effort
        self.serviceTier = serviceTier
        endpoint = try config.endpoint()
        apiKey = config.apiKey ?? ""
        self.transport = transport ?? URLSessionTransport.shared(timeout: config.timeout)
    }

    private var tierKey: String { TierMemory.key(host: endpoint.host, model: config.model) }

    public func stream(_ request: TurnRequest) -> ModelStream {
        makeModelStream { [self] box in
            let body = try await self.open(request)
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

    /// Opens the stream, falling back once to no `service_tier` when the server rejects that field.
    private func open(_ request: TurnRequest) async throws -> AsyncThrowingStream<Data, Error> {
        var payload = try body(request)
        let (head, stream) = try await transport.open(try urlRequest(payload))
        if head.status == 200 { return stream }
        let data = (try? await collectBody(stream, limit: 65_536)) ?? Data()
        guard head.status == 400, payload["service_tier"] != nil,
              String(decoding: data, as: UTF8.self).contains("service_tier") else {
            throw ProviderError.from(status: head.status, headers: head.headers, body: data)
        }
        TierMemory.markUnsupported(tierKey)
        payload["service_tier"] = nil
        return try await openChecked(transport, try urlRequest(payload))
    }

    func urlRequest(_ request: TurnRequest) throws -> URLRequest { try urlRequest(try body(request)) }

    private func urlRequest(_ payload: [String: Any]) throws -> URLRequest {
        var r = try jsonRequest(endpoint, body: payload, timeout: config.timeout, stream: true)
        r.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return r
    }

    /// Request shape: stream, no storage, low effort, fast tier,
    /// one screenshot at frame size with `detail: high`.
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
        if let serviceTier, !TierMemory.isUnsupported(tierKey) { body["service_tier"] = serviceTier }
        return body
    }

    /// Instruction for a priming request; the answer is thrown away.
    public static let primeInstruction = "Instruction: none yet. Write done."

    /// A synthetic screen-sized picture. Priming never uses a real screenshot, so nothing from other
    /// windows leaves the Mac in the background.
    static func primeRequest() -> TurnRequest {
        let marker = VisionMarker(width: 1280, height: 800, center: CGPoint(x: 640, y: 400))
        let scene = DesktopScene(windows: [], focus: Focus(app: "dev.skysteer.prime", windowID: nil))
        return TurnRequest(turn: 0, instructions: [primeInstruction], results: [],
                           observation: Observation(frame: marker.frame(id: 0), scene: scene))
    }

    /// Sends one throwaway request with the same model, tier and effort as real turns, so the TLS /
    /// HTTP/2 connection in the shared URLSession and the server's path are warm before the user's
    /// first task. Returns the time to the end of the reply. Runs no command.
    @discardableResult
    public func prime() async throws -> TimeInterval {
        let started = labNow()
        let stream = stream(Self.primeRequest())
        for try await event in stream.events {
            if case .delta = event { continue }
            break
        }
        return labNow() - started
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

    private static func failure(_ f: ServerEvent.Failure?) -> ProviderError { failure(code: f?.code ?? f?.type) }

    /// Only the server's reason code is looked at, never its message.
    package static func failure(code: String?) -> ProviderError {
        let code = (code ?? "").lowercased()
        if code.contains("insufficient_quota") { return .quotaExceeded }
        if code.contains("rate_limit") { return .rateLimited(retryAfter: nil) }
        if code.contains("invalid_api_key") { return .unauthorized }
        if code.contains("server_error") || code.contains("overloaded") { return .server(status: 500) }
        if code.contains("image") { return .badRequest(status: 400) }
        return .invalidResponse("The provider reported a failure while answering.")
    }
}
