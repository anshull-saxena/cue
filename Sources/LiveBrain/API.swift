import Foundation

public struct LiveOptions: Sendable {
    public var model = "gpt-6.1-terra"
    public var effort = "low"
    public var tier = "fast"
    public var baseURL = "https://api.openai.com/v1"
    /// Wait after the last command before taking the next frame.
    public var settle = 120.0
    public var maxTurns = 30
    public var fps = 10.0
    public var maxCommandsPerTurn = 6

    public init(model: String? = nil) {
        if let model, !model.isEmpty { self.model = model }
    }
}

/// One URLSession for every request, so they share its open HTTP/2 connection.
enum LiveAPI {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration)
    }()

    static func body(options: LiveOptions, history: [[String: Any]], words: [String: Any]?, frame: LiveFrame,
                     speakerStillTalking: Bool) -> [String: Any] {
        let size = frame.geometry.pixels
        let note = speakerStillTalking ? "The speaker may still be talking. Give only commands that are already certain, and do not write done. " : ""
        let screen: [String: Any] = ["role": "user", "content": [
            ["type": "input_text", "text": note + "Current screen, \(Int(size.width)) x \(Int(size.height)) pixels:"],
            ["type": "input_image", "image_url": frame.dataURL, "detail": "high"]]]
        return ["model": options.model, "stream": true, "store": false, "instructions": LivePrompt.instructions,
                "input": history + [words, screen].compactMap { $0 }, "reasoning": ["effort": options.effort],
                "service_tier": options.tier]
    }

    static func request(options: LiveOptions, key: String, body: [String: Any]) throws -> URLRequest {
        guard let url = URL(string: options.baseURL + "/responses") else { throw CommandError(message: "bad base URL") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// A kept connection can have died unnoticed. Nothing was answered then, so asking once more is safe.
    static func stream(_ request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
        do { return try await session.bytes(for: request) } catch let error as URLError where error.code == .networkConnectionLost {
            return try await session.bytes(for: request)
        }
    }

    /// The first request of a run is much slower than later ones, so a throwaway one with a synthetic image
    /// takes that cost before the user asks for anything. Its answer is ignored.
    static func prime(_ request: URLRequest) async -> Double? {
        let start = nowMs()
        guard let (bytes, response) = try? await session.bytes(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        var first: Double?
        do {
            for try await line in bytes.lines where line.hasPrefix("data:") {
                if first == nil, line.contains("response.output_text.delta") { first = nowMs() - start }
            }
        } catch {}
        return first
    }

    /// Streams one response and hands over each complete line as soon as its newline arrives.
    static func read(_ request: URLRequest, log: LiveRunLog?, onFirst: @escaping @Sendable () -> Void,
                     onLine: (String) -> Void) async throws {
        log?.write("request_sent")
        let (bytes, response) = try await stream(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var body = ""
            for try await line in bytes.lines where body.count < 2000 { body += line }
            throw CommandError(message: "HTTP \(status) \(redact(body).prefix(300))")
        }
        var assembler = LiveLineAssembler(), first = true
        for try await line in bytes.lines where line.hasPrefix("data:") {
            guard let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] else { continue }
            let response = event["response"] as? [String: Any]
            switch event["type"] as? String {
            case "response.output_text.delta":
                if first {
                    log?.write("first_output")
                    onFirst()
                    first = false
                }
                assembler.push(event["delta"] as? String ?? "").forEach(onLine)
            case "response.completed":
                assembler.flush().forEach(onLine)
                log?.write("response_done", tokenFields(response))
                return
            case "response.failed", "response.incomplete", "error":
                let error = (response?["error"] ?? event["error"]) as? [String: Any]
                throw CommandError(message: redact(error?["message"] as? String ?? event["message"] as? String
                                                   ?? "response did not complete"))
            default: break
            }
        }
        throw CommandError(message: "the stream ended early")
    }
}
