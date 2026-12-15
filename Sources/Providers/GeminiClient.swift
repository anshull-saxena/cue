import Foundation
import SkySteerCore

/// Google Generative Language API (`generateContent`). Whole-body: text is released only after
/// the single candidate finished with `STOP`; thought parts are never treated as commands.
public struct GeminiClient: ModelClient {
    static let maxBodyBytes = 4 * 1024 * 1024

    public let config: ProviderConfig
    private let endpoint: URL
    private let apiKey: String
    private let transport: any HTTPTransport

    public init(config: ProviderConfig, transport: (any HTTPTransport)? = nil) throws {
        guard config.kind == .gemini else { throw ProviderError.invalidConfig("This client only serves Gemini.") }
        try config.validate()
        self.config = config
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
        // The key goes in a header, never in the URL, so it cannot leak through logs of URLs.
        r.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return r
    }

    func body(_ request: TurnRequest) throws -> [String: Any] {
        let image = try ImageEncoder.base64JPEG(request.observation.frame)
        return [
            "systemInstruction": ["parts": [["text": Prompt.system]]],
            "contents": [[
                "role": "user",
                "parts": [
                    ["text": Prompt.userText(request)],
                    ["inlineData": ["mimeType": "image/jpeg", "data": image]],
                ],
            ] as [String: Any]],
            "generationConfig": ["temperature": 0, "maxOutputTokens": 4096, "candidateCount": 1] as [String: Any],
        ]
    }

    private struct Reply: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable {
                    let text: String?
                    let thought: Bool?
                }
                let parts: [Part]?
            }
            let content: Content?
            let finishReason: String?
        }
        struct Feedback: Decodable { let blockReason: String? }
        let candidates: [Candidate]?
        let promptFeedback: Feedback?
    }

    static func interpret(_ data: Data) throws -> [ModelEvent] {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw ProviderError.invalidResponse("The Gemini response could not be read.")
        }
        if let blocked = reply.promptFeedback?.blockReason { throw ProviderError.refused("request blocked (\(blocked.lowercased()))") }
        guard let candidates = reply.candidates, candidates.count == 1, let candidate = candidates.first else {
            throw ProviderError.refused("no single candidate")
        }
        let text = (candidate.content?.parts ?? []).filter { $0.thought != true }.compactMap(\.text).joined()
        switch candidate.finishReason ?? "" {
        case "STOP":
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ProviderError.refused("empty reply") }
            return [.delta(text), .completed]
        case "MAX_TOKENS":
            return [.truncated("max_tokens")]
        case let reason:
            throw ProviderError.refused("stopped for \(reason.isEmpty ? "unknown reason" : reason.lowercased())")
        }
    }
}
