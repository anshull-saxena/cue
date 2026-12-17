import Foundation
import Providers

public struct LiveOptions: Sendable {
    public var model = "gpt-6.1-terra"
    public var effort = "low"
    public var tier = "fast"
    public var baseURL = "https://api.openai.com/v1"
    /// Wait after the last input before taking the next frame.
    public var settle = 120.0
    /// How many requests one task may take. Nil, the default, is no limit.
    public var maxTurns: Int?
    /// With a limit, a turn that writes a note gives the task one more, up to here: reading a long page takes a turn per screen.
    public var maxTurnsWithNotes = 80
    /// How recent a check of the screen must be after a wait, as checks a second.
    /// Slower than the capture on purpose: `LiveScreen` takes up to 30 pictures a second for the look after a click.
    public var fps = 10.0
    public var maxCommandsPerTurn = 6

    public init(model: String? = nil) {
        if let model, !model.isEmpty { self.model = model }
    }

    public init(config: ProviderConfig) {
        self.init(model: config.model)
        effort = config.executeSpeed.effort
    }
}

/// One URLSession for every request, so they share its open HTTP/2 connection. It refuses redirects:
/// a task's picture and words go to the configured host or nowhere.
enum LiveAPI {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration, delegate: RedirectBlocker(), delegateQueue: nil)
    }()

    static func body(options: LiveOptions, history: [[String: Any]], words: [String: Any]?, frame: LiveFrame,
                     focus: String = "", detail: FrameDetail? = nil, notes: String? = nil, earlier: [EarlierScreen] = []) -> [String: Any] {
        let size = frame.geometry.pixels
        var content: [[String: Any]] = [
            ["type": "input_text", "text": "Current screen, \(Int(size.width)) x \(Int(size.height)) pixels:" + focus],
            ["type": "input_image", "image_url": frame.dataURL, "detail": "high"]]
        if let detail {
            let region = detail.region
            content += [["type": "input_text", "text": "The part \(Int(region.minX)) \(Int(region.minY)) \(Int(region.width)) \(Int(region.height)) "
                            + "of that screen in full resolution, to read only. Coordinates in commands stay those of the whole screen:"],
                        ["type": "input_image", "image_url": detail.dataURL, "detail": "high"]]
        }
        let screen: [String: Any] = ["role": "user", "content": content]
        // First, right after the fixed instructions: it only grows, so most of it stays in the prompt cache.
        var memory: [[String: Any]] = notes.map { [["role": "user", "content": $0]] } ?? []
        if !earlier.isEmpty {
            memory.append(["role": "user", "content": earlier.enumerated().flatMap { index, screen -> [[String: Any]] in
                [["type": "input_text", "text": "Earlier screen \(index + 1) of \(earlier.count), oldest first"
                    + (screen.app.map { ", with \($0) in front" } ?? "") + ". Only to read: it is not the current screen."],
                 ["type": "input_image", "image_url": screen.dataURL, "detail": "high"]]
            }])
        }
        var body: [String: Any] = ["model": options.model, "stream": true, "store": false, "instructions": LivePrompt.instructions,
                                   "input": memory + history + [words, screen].compactMap { $0 }, "reasoning": ["effort": options.effort]]
        // Check Model has already found out whether this host takes the tier for this model.
        if !TierMemory.isUnsupported(TierMemory.key(host: URL(string: options.baseURL)?.host, model: options.model)) {
            body["service_tier"] = options.tier
        }
        return body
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
    static func stream(_ request: URLRequest, session: URLSession = session) async throws -> (URLSession.AsyncBytes, URLResponse) {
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
    static func read(_ request: URLRequest, log: LiveRunLog?, session: URLSession = session, onFirst: @escaping @Sendable () -> Void,
                     onLine: (String) -> Void) async throws {
        log?.write("request_sent", ["transport": "http", "chained": false, "body_bytes": request.httpBody?.count ?? 0])
        let (bytes, response) = try await stream(request, session: session)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var body = Data()
            do {
                for try await byte in bytes {
                    body.append(byte)
                    if body.count >= 65_536 { break }
                }
            } catch {} // the status alone says enough
            try Task.checkCancellation()
            throw ProviderError.from(status: status, headers: headers(response), body: body)
        }
        var reply = LiveReply()
        for try await line in bytes.lines where line.hasPrefix("data:") {
            guard let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] else { continue }
            if try reply.take(event, log: log, onFirst: onFirst, onLine: onLine) { return }
        }
        throw ProviderError.streamEnded
    }

    private static func headers(_ response: URLResponse) -> [String: String] {
        let retry = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "retry-after")
        return retry.map { ["retry-after": $0] } ?? [:]
    }
}

/// Follows the events of one reply, whichever connection brings them.
struct LiveReply {
    private var assembler = LiveLineAssembler()
    /// Some of the text is here, so the request must not be sent again.
    private(set) var hasOutput = false
    private(set) var lines = 0
    private(set) var id: String?
    /// The message and the part of it that the latest text belongs to, and whether the server called it complete.
    private var source: (item: String?, part: Int?), isWhole = false

    /// True when the reply is complete. Throws when it failed or was cut off.
    mutating func take(_ event: [String: Any], log: LiveRunLog?, onFirst: () -> Void, onLine: (String) -> Void) throws -> Bool {
        let response = event["response"] as? [String: Any]
        func hand(_ complete: [String]) {
            lines += complete.count
            complete.forEach(onLine)
        }
        switch event["type"] as? String {
        case "response.created": log?.write("request_accepted")
        case "response.output_text.delta":
            let next = (item: event["item_id"] as? String, part: event["content_index"] as? Int)
            if next != source {
                // The rest of a line never comes from another message: half a command must not be completed by accident.
                let rest = assembler.flush()
                guard rest.isEmpty || isWhole else { throw ProviderError.invalidResponse("text") }
                hand(rest)
            }
            (source, isWhole) = (next, false)
            if !hasOutput {
                log?.write("first_output")
                onFirst()
                hasOutput = true
            }
            hand(assembler.push(event["delta"] as? String ?? ""))
        case "response.output_item.done":
            guard let item = event["item"] as? [String: Any], item["type"] as? String == "message" else { break }
            if item["status"] as? String == "incomplete" { throw ProviderError.streamEnded }
            isWhole = item["status"] as? String == "completed" && item["id"] as? String == source.item
        case "response.completed":
            hand(assembler.flush())
            id = response?["id"] as? String
            var fields = tokenFields(response)
            fields["tier"] = response?["service_tier"] as? String
            fields["effort"] = (response?["reasoning"] as? [String: Any])?["effort"] as? String
            log?.write("response_done", fields)
            return true
        case "response.failed", "response.incomplete", "error":
            let error = (response?["error"] ?? event["error"]) as? [String: Any]
            throw OpenAIResponsesClient.failure(
                code: error?["code"] as? String ?? error?["type"] as? String ?? event["code"] as? String)
        default: break
        }
        return false
    }
}
