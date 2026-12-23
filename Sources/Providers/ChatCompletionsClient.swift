import Foundation
import SkySteerCore

/// Token counts reported by a Chat Completions stream when the server includes `usage`.
public struct ChatTokenUsage: Sendable, Equatable {
    public let inputTokens: Int?
    public let outputTokens: Int?
}

/// Incremental SSE parser for OpenAI-compatible Chat Completions streams (`POST /v1/chat/completions`).
/// Handles chunks split at any byte boundary (including inside UTF-8 sequences or CRLF), SSE comment lines
/// starting with `:`, `delta.reasoning_content` (ignored), `finish_reason`, and `data: [DONE]`.
public struct ChatCompletionsParser: Sendable {
    public enum Event: Sendable, Equatable {
        case delta(String)
        case finished(reason: String)
        case usage(ChatTokenUsage)
        case done
    }

    /// Token cap for local Chat Completions turns: room for a short thought and one command line, while bounding runaway replies.
    public static let maxTokens = 1000

    public let maxLineBytes: Int
    private var pending = Data()
    private var sawCR = false

    public init(maxLineBytes: Int = 1 << 20) { self.maxLineBytes = maxLineBytes }

    public mutating func feed(_ chunk: Data) throws -> [Event] {
        var events: [Event] = []
        for byte in chunk {
            if sawCR {
                sawCR = false
                if byte == 0x0A { continue }
            }
            if byte == 0x0A || byte == 0x0D {
                sawCR = byte == 0x0D
                events += try parseLine(pending)
                pending.removeAll(keepingCapacity: true)
                continue
            }
            pending.append(byte)
            if pending.count > maxLineBytes {
                throw ProviderError.invalidResponse("A stream line was too long.")
            }
        }
        return events
    }

    /// Parses any trailing non-empty line left in the buffer when the stream reaches EOF without a final newline.
    public mutating func finish() throws -> [Event] {
        guard !pending.isEmpty else { return [] }
        let tail = pending
        pending.removeAll(keepingCapacity: true)
        return try parseLine(tail)
    }

    private func parseLine(_ raw: Data) throws -> [Event] {
        guard !raw.isEmpty else { return [] }
        let text = String(decoding: raw, as: UTF8.self)
        // SSE comment lines (e.g. ": keep-alive") are ignored.
        if text.hasPrefix(":") { return [] }
        guard text.hasPrefix("data:") else { return [] }
        var payload = text.dropFirst(5)
        if payload.hasPrefix(" ") { payload = payload.dropFirst() }
        let trimmed = payload.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        if trimmed == "[DONE]" { return [.done] }

        guard let chunk = try? JSONDecoder().decode(StreamChunk.self, from: Data(trimmed.utf8)) else {
            throw ProviderError.invalidResponse("The stream contained an unreadable event.")
        }
        if let error = chunk.error {
            throw OpenAIResponsesClient.failure(code: error.code ?? error.type)
        }
        var out: [Event] = []
        if let choice = chunk.choices?.first {
            // `delta.reasoning_content` is intentionally ignored; only `delta.content` carries commands.
            if let content = choice.delta?.content, !content.isEmpty {
                out.append(.delta(content))
            }
            if let reason = choice.finish_reason, !reason.isEmpty {
                out.append(.finished(reason: reason))
            }
        }
        if let usage = chunk.usage, usage.prompt_tokens != nil || usage.completion_tokens != nil {
            out.append(.usage(ChatTokenUsage(inputTokens: usage.prompt_tokens, outputTokens: usage.completion_tokens)))
        }
        return out
    }

    private struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: String?
            }
            let delta: Delta?
            let finish_reason: String?
        }
        struct Failure: Decodable {
            let code: String?
            let type: String?
        }
        struct Usage: Decodable {
            let prompt_tokens: Int?
            let completion_tokens: Int?
        }
        let choices: [Choice]?
        let error: Failure?
        let usage: Usage?
    }
}
