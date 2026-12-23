import Foundation
import Providers

/// Requests to the Anthropic Messages API, made from the same pieces as those to OpenAI.
enum ClaudeAPI {
    static let version = "2023-06-01"
    /// Needed on every request of a message thread.
    static let threadsBeta = "message-threads-2026-08-12"
    /// Thinking counts toward it, so it leaves room for the higher efforts. Only what is written is billed.
    static let maxTokens = 32_000
    private static let cached = ["type": "ephemeral"]

    /// `system` is left out of a continued thread, which refuses it.
    static func body(options: LiveOptions, input: [[String: Any]], includesSystem: Bool = true) -> [String: Any] {
        // Claude has no effort `none`: thinking is turned off by a field of its own, next to an effort that allows it.
        let thinks = options.effort != ReasoningEffort.noReasoning.rawValue
        var body: [String: Any] = ["model": options.model, "max_tokens": maxTokens, "stream": true,
                                   "output_config": ["effort": thinks ? options.effort : ReasoningEffort.low.rawValue],
                                   "messages": messages(input)]
        if !thinks { body["thinking"] = ["type": "disabled"] }
        if includesSystem {
            body["system"] = [["type": "text", "text": options.profile.instructions, "cache_control": cached] as [String: Any]]
        }
        return body
    }

    /// The Responses `input` as alternating Claude turns. The first turn has to be the user's, so replies of an earlier
    /// task whose instruction is no longer in the history are dropped.
    static func messages(_ input: [[String: Any]]) -> [[String: Any]] {
        let turns: [[String: Any]] = input.compactMap { item in
            guard let role = item["role"] as? String else { return nil }
            let parts = item["content"] as? [[String: Any]] ?? [["type": "input_text", "text": item["content"] as? String ?? ""]]
            let content = parts.compactMap(part)
            return content.isEmpty ? nil : ["role": role, "content": content]
        }
        return Array(LiveAPI.mergedTurns(turns).drop { $0["role"] as? String == "assistant" })
    }

    private static func part(_ part: [String: Any]) -> [String: Any]? {
        if let text = part["text"] as? String {
            // An empty text block is refused.
            return text.allSatisfy(\.isWhitespace) ? nil : ["type": "text", "text": text]
        }
        guard let url = part["image_url"] as? String, url.hasPrefix("data:"), let comma = url.firstIndex(of: ","),
              let type = url[..<comma].dropFirst(5).split(separator: ";", maxSplits: 1).first else { return nil }
        return ["type": "image", "source": ["type": "base64", "media_type": String(type), "data": String(url[url.index(after: comma)...])]]
    }

    static func request(options: LiveOptions, key: String, body: [String: Any], isThread: Bool = false) throws -> URLRequest {
        guard let url = options.provider.endpoint else { throw ProviderError.invalidConfig("The model endpoint is not valid.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: options.provider.requestTimeout)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue(version, forHTTPHeaderField: "anthropic-version")
        if isThread { request.setValue(threadsBeta, forHTTPHeaderField: "anthropic-beta") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)
        return request
    }

    /// The server answered with an error instead of a reply. `code` is Anthropic's fixed name for it, if it gave one.
    struct Refused: Error {
        let status: Int, code: String?, error: ProviderError
    }

    /// Streams one reply and hands over each complete line as soon as its newline arrives.
    @discardableResult
    static func read(_ request: URLRequest, transport: any HTTPTransport, log: LiveRunLog?, onFirst: () -> Void,
                     onLine: (String) -> Void) async throws -> ClaudeReply {
        let (head, chunks) = try await transport.open(request)
        guard head.status == 200 else {
            var body = Data()
            do {
                for try await chunk in chunks {
                    body.append(chunk)
                    if body.count >= 65_536 { break }
                }
            } catch {} // the status alone says enough
            try Task.checkCancellation()
            let error = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["error"] as? [String: Any]
            throw Refused(status: head.status, code: (error?["details"] as? [String: Any])?["error_code"] as? String,
                          error: .from(status: head.status, headers: head.headers, body: body))
        }
        var reply = ClaudeReply(), rest = Data()
        for try await chunk in chunks {
            rest.append(chunk)
            var from = rest.startIndex
            defer { rest = Data(rest[from...]) }
            while let end = rest[from...].firstIndex(of: 0x0A) {
                let line = rest[from..<end]
                from = rest.index(after: end)
                guard line.starts(with: Data("data:".utf8)),
                      let event = (try? JSONSerialization.jsonObject(with: line.dropFirst(5))) as? [String: Any] else { continue }
                try Task.checkCancellation()
                if try reply.take(event, log: log, onFirst: onFirst, onLine: onLine) { return reply }
            }
        }
        try Task.checkCancellation()
        throw ProviderError.streamEnded
    }

    /// Warms the connection and the cached instructions. The answer is ignored. Returns how long its first text took.
    static func prime(_ request: URLRequest, transport: any HTTPTransport = URLSessionTransport.shared) async -> Double? {
        final class First: @unchecked Sendable { var at: Double? }
        let start = nowMs(), first = First()
        _ = try? await read(request, transport: transport, log: nil, onFirst: { first.at = nowMs() - start }, onLine: { _ in })
        return first.at
    }
}

/// Follows the events of one Messages reply. Thinking comes in blocks of its own and never reaches the parser.
struct ClaudeReply {
    private var assembler = LiveLineAssembler()
    private(set) var hasOutput = false
    private(set) var lines = 0
    private(set) var id: String?
    private var stopReason: String?, usage: [String: Any] = [:]

    /// True when the reply is complete. Throws when it failed, was declined or was cut off.
    mutating func take(_ event: [String: Any], log: LiveRunLog?, onFirst: () -> Void, onLine: (String) -> Void) throws -> Bool {
        func hand(_ complete: [String]) {
            lines += complete.count
            complete.forEach(onLine)
        }
        switch event["type"] as? String {
        case "message_start":
            let message = event["message"] as? [String: Any]
            id = message?["id"] as? String
            usage = message?["usage"] as? [String: Any] ?? [:]
            log?.write("request_accepted")
        case "content_block_start":
            // A line never goes on in another block, so what the last one left is whole.
            hand(assembler.flush())
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta" else { break }
            if !hasOutput {
                log?.write("first_output")
                onFirst()
                hasOutput = true
            }
            hand(assembler.push(delta["text"] as? String ?? ""))
        case "message_delta":
            stopReason = (event["delta"] as? [String: Any])?["stop_reason"] as? String
            usage.merge(event["usage"] as? [String: Any] ?? [:]) { $1 }
        case "message_stop":
            switch stopReason {
            case "refusal": throw ProviderError.refused("it declined the request")
            case "end_turn", "stop_sequence": break
            // The last line may be half a command.
            default: throw ProviderError.invalidResponse("The reply was cut off.")
            }
            hand(assembler.flush())
            func count(_ name: String) -> Int { (usage[name] as? NSNumber)?.intValue ?? 0 }
            // `input_tokens` leaves out what the cache took part in; the log counts all of it, as for OpenAI.
            let read = count("cache_read_input_tokens"), written = count("cache_creation_input_tokens")
            log?.write("response_done", ["input_tokens": count("input_tokens") + read + written, "cached_tokens": read,
                                         "cache_write_tokens": written, "output_tokens": count("output_tokens")])
            return true
        case "error":
            switch (event["error"] as? [String: Any])?["type"] as? String {
            case "overloaded_error": throw ProviderError.server(status: 529)
            case "rate_limit_error": throw ProviderError.rateLimited(retryAfter: nil)
            case "timeout_error": throw ProviderError.timeout
            default: throw ProviderError.server(status: 500)
            }
        default: break
        }
        return false
    }
}

/// Sends only what is new to Claude. The Messages API has no WebSocket; a message thread keeps the conversation on the
/// server for a few minutes instead, and each request names the reply it goes on from.
/// A reply can be gone on from once, and one that was cut off here has used up the reply before it. The next request then
/// carries the whole context and starts another thread.
final class ClaudeThread: LiveConnection {
    private let key: String, transport: any HTTPTransport

    init(key: String, transport: any HTTPTransport = URLSessionTransport.shared) {
        (self.key, self.transport) = (key, transport)
    }

    /// URLSession connects with the first request.
    func open() {}
    func close() {}

    /// Sends one request and hands over each complete line as it arrives. Returns what the next request may go on from.
    /// Sends again only when the server refused it, so before anything of a reply has come in, and only once.
    func respond(_ request: LiveRequest, log: LiveRunLog?, onFirst: () -> Void,
                 onLine: (String) -> Void) async throws -> LiveSocket.Chain? {
        var chain = request.chain
        // The effort is fixed for a whole thread.
        if let held = chain, held.effort != request.options.effort
            || held.pictures + request.pictures(chained: true) > LiveSocket.maxPictures { chain = nil }
        do { return try await exchange(request, chain, log: log, onFirst: onFirst, onLine: onLine) } catch let refused as ClaudeAPI.Refused {
            guard let code = refused.code, code.hasPrefix("thread_") else { throw refused.error }
            // A new thread that is refused as well: the task goes on without threads.
            guard chain != nil, code != "thread_unsupported_request" else { throw LiveSocket.Unavailable(reason: "not_supported") }
        }
        log?.write("request_retried", ["reason": "chain_missing"])
        do { return try await exchange(request, nil, log: log, onFirst: onFirst, onLine: onLine) } catch let refused as ClaudeAPI.Refused {
            guard refused.code?.hasPrefix("thread_") == true else { throw refused.error }
            throw LiveSocket.Unavailable(reason: "not_supported")
        }
    }

    private func exchange(_ request: LiveRequest, _ chain: LiveSocket.Chain?, log: LiveRunLog?, onFirst: () -> Void,
                          onLine: (String) -> Void) async throws -> LiveSocket.Chain? {
        let encoding = nowMs()
        let http = try request.thread(chain: chain, key: key)
        log?.write("request_sent", ["transport": "http", "host": request.options.provider.destinationHost, "chained": chain != nil,
                                    "encode_ms": nowMs() - encoding, "body_bytes": http.httpBody?.count ?? 0,
                                    "effort": request.options.effort, "earlier_screens": chain == nil ? request.earlier.count : 0])
        let reply = try await ClaudeAPI.read(http, transport: transport, log: log, onFirst: onFirst, onLine: onLine)
        let pictures = (chain?.pictures ?? 0) + request.pictures(chained: chain != nil)
        guard let id = reply.id, pictures < LiveSocket.maxPictures else { return nil }
        return LiveSocket.Chain(responseID: id, lane: "", link: 0, pictures: pictures, lines: reply.lines, effort: request.options.effort)
    }
}
