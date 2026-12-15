import Foundation
import XCTest
@testable import Providers
import SkySteerCore

final class ProviderConfigTests: XCTestCase {
    func testDefaultEndpointsAndDisclosedHosts() throws {
        let openai = ProviderConfig(kind: .openai, model: "gpt-6.1-terra", apiKey: fakeKey)
        XCTAssertEqual(try openai.endpoint().absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(openai.destinationHost, "api.openai.com")
        XCTAssertTrue(openai.disclosure.contains("api.openai.com"))
        let gemini = ProviderConfig(kind: .gemini, model: "models/gemini-vision-x", apiKey: "g")
        XCTAssertEqual(try gemini.endpoint().absoluteString,
                       "https://generativelanguage.googleapis.com/v1beta/models/gemini-vision-x:generateContent")
        let anthropic = ProviderConfig(kind: .anthropic, model: "claude-vision", apiKey: "a")
        XCTAssertEqual(try anthropic.endpoint().absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(ProviderKind.openai.defaultModel, "gpt-6.1-terra")
        XCTAssertEqual(ProviderKind.openaiCompatible, .compatible)
    }

    func testCompatibleNeedsABaseURLAndAppendsThePathOnce() throws {
        XCTAssertThrowsError(try ProviderConfig(kind: .compatible, model: "m").endpoint())
        let local = ProviderConfig(kind: .compatible, model: "qwen-vl", baseURL: URL(string: "http://127.0.0.1:11434/v1/"))
        XCTAssertEqual(try local.endpoint().absoluteString, "http://127.0.0.1:11434/v1/chat/completions")
        XCTAssertEqual(local.destinationHost, "127.0.0.1:11434")
        XCTAssertNoThrow(try local.validate(), "a local server may have no key")
    }

    func testOnlyHTTPSOrLoopbackHTTPAndNoCredentialsInURLs() {
        func check(_ text: String) -> Bool {
            (try? ProviderConfig(kind: .compatible, model: "m", baseURL: URL(string: text)).validate()) != nil
        }
        XCTAssertTrue(check("https://openrouter.ai/api/v1"))
        XCTAssertTrue(check("http://localhost:8000/v1"))
        XCTAssertTrue(check("http://[::1]:8000/v1"))
        XCTAssertFalse(check("http://192.168.1.20:8000/v1"))
        XCTAssertFalse(check("http://example.com/v1"))
        XCTAssertFalse(check("https://user:pass@example.com/v1"))
        XCTAssertFalse(check("https://example.com/v1?key=abc"))
        XCTAssertFalse(check("ftp://example.com/v1"))
    }

    func testKeyNeverAppearsInDescriptions() {
        let config = ProviderConfig(kind: .openai, model: "gpt-6.1-terra", apiKey: fakeKey)
        var dumped = ""
        dump(config, to: &dumped)
        for text in [config.description, config.debugDescription, String(describing: config), String(reflecting: config), dumped] {
            XCTAssertFalse(text.contains(fakeKey))
            XCTAssertFalse(text.contains("secret"))
        }
    }

    func testEnvironmentReadsOnlyTheChosenProvidersVariable() throws {
        let env = ["OPENAI_API_KEY": "  \(fakeKey)\n", "ANTHROPIC_API_KEY": "anthropic-key"]
        let openai = try ProviderConfig.fromEnvironment(kind: .openai, environment: env)
        XCTAssertEqual(openai.apiKey, fakeKey)
        XCTAssertEqual(openai.model, "gpt-6.1-terra")
        let gemini = try ProviderConfig.fromEnvironment(kind: .gemini, model: "gemini-vision", environment: env)
        XCTAssertNil(gemini.apiKey, "another provider's key is never borrowed")
        XCTAssertThrowsError(try gemini.validate()) { XCTAssertEqual($0 as? ProviderError, .missingKey(.gemini)) }
        XCTAssertThrowsError(try ProviderConfig.fromEnvironment(kind: .anthropic, environment: env), "no default model")
    }

    func testProviderIsNeverGuessedFromTheKey() throws {
        // An OpenAI-looking key under an explicit Gemini choice stays Gemini and goes to Google only.
        let config = ProviderConfig(kind: .gemini, model: "gemini-vision", apiKey: fakeKey)
        let client = try ProviderFactory.make(config)
        XCTAssertTrue(client is GeminiClient)
        XCTAssertEqual(config.destinationHost, "generativelanguage.googleapis.com")
        XCTAssertTrue(try ProviderFactory.make(ProviderConfig(kind: .openai, model: "gpt-6.1-terra", apiKey: "AIza-looks-like-google")) is OpenAIResponsesClient)
        XCTAssertThrowsError(try ProviderFactory.make(ProviderConfig(kind: .openai, model: "gpt-6.1-terra"))) {
            XCTAssertEqual($0 as? ProviderError, .missingKey(.openai))
        }
    }

    func testKeysAreIsolatedByProviderOriginAndPurpose() throws {
        let store = MemoryKeyStore()
        let openai = ProviderConfig(kind: .openai, model: "gpt-6.1-terra")
        try store.save(fakeKey, for: KeyIdentity(config: openai))
        XCTAssertEqual(try openai.withStoredKey(from: store).apiKey, fakeKey)
        XCTAssertNil(try openai.withStoredKey(from: store, purpose: .transcription).apiKey)
        let proxy = ProviderConfig(kind: .openai, model: "gpt-6.1-terra", baseURL: URL(string: "https://proxy.example/v1"))
        XCTAssertNil(try proxy.withStoredKey(from: store).apiKey, "a custom address never inherits a key")
        XCTAssertEqual(try KeyIdentity(config: openai).account, "openai|https://api.openai.com|model")
        try store.delete(KeyIdentity(config: openai))
        XCTAssertNil(try openai.withStoredKey(from: store).apiKey)
    }
}

/// The three non-OpenAI formats are paused for v0.1: protocol tests only, not verified against live endpoints.
final class PausedAdapterTests: XCTestCase {
    func testGeminiRequestAndReplies() async throws {
        let config = ProviderConfig(kind: .gemini, model: "gemini-vision", apiKey: fakeKey)
        let ok = FakeTransport(json: #"{"candidates":[{"content":{"parts":[{"text":"thinking...","thought":true},{"text":"click 3 4 \"OK\""}]},"finishReason":"STOP"}]}"#)
        let (events, error) = await collect(try GeminiClient(config: config, transport: ok).stream(sampleRequest()))
        XCTAssertNil(error)
        XCTAssertEqual(events, [.delta("click 3 4 \"OK\""), .completed])
        let request = try XCTUnwrap(ok.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), fakeKey)
        XCTAssertFalse(request.url?.absoluteString.contains(fakeKey) ?? true)
        let parts = ((jsonBody(request)["contents"] as? [[String: Any]])?.first?["parts"] as? [[String: Any]]) ?? []
        XCTAssertEqual((parts.last?["inlineData"] as? [String: Any])?["mimeType"] as? String, "image/jpeg")

        let cases: [(String, Int, String)] = [
            (#"{"candidates":[{"content":{"parts":[{"text":"x"}]},"finishReason":"SAFETY"}]}"#, 200, "refused"),
            (#"{"promptFeedback":{"blockReason":"SAFETY"}}"#, 200, "refused"),
            (#"{"candidates":[]}"#, 200, "refused"),
            (#"{"error":{"status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#, 400, "unauthorized"),
        ]
        for (body, status, code) in cases {
            let (_, e) = await collect(try GeminiClient(config: config, transport: FakeTransport(json: body, status: status)).stream(sampleRequest()))
            XCTAssertEqual(e?.code, code, body)
        }
        let cut = FakeTransport(json: #"{"candidates":[{"content":{"parts":[{"text":"cli"}]},"finishReason":"MAX_TOKENS"}]}"#)
        let (cutEvents, _) = await collect(try GeminiClient(config: config, transport: cut).stream(sampleRequest()))
        XCTAssertEqual(cutEvents, [.truncated("max_tokens")])
    }

    func testAnthropicRequestAndReplies() async throws {
        let config = ProviderConfig(kind: .anthropic, model: "claude-vision", apiKey: fakeKey)
        let ok = FakeTransport(json: #"{"content":[{"type":"thinking","thinking":"hmm"},{"type":"text","text":"key return"}],"stop_reason":"end_turn"}"#)
        let (events, error) = await collect(try AnthropicClient(config: config, transport: ok).stream(sampleRequest()))
        XCTAssertNil(error)
        XCTAssertEqual(events, [.delta("key return"), .completed])
        let request = try XCTUnwrap(ok.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), fakeKey)
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = jsonBody(request)
        XCTAssertEqual(body["max_tokens"] as? Int, 1024)
        let content = ((body["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]]) ?? []
        XCTAssertEqual((content.first?["source"] as? [String: Any])?["type"] as? String, "base64")

        let cases: [(String, Int, String)] = [
            (#"{"content":[],"stop_reason":"refusal"}"#, 200, "refused"),
            (#"{"content":[{"type":"tool_use","id":"t"}],"stop_reason":"tool_use"}"#, 200, "invalid_response"),
            (#"{"type":"error","error":{"type":"overloaded_error"}}"#, 529, "server_error"),
        ]
        for (body, status, code) in cases {
            let (_, e) = await collect(try AnthropicClient(config: config, transport: FakeTransport(json: body, status: status)).stream(sampleRequest()))
            XCTAssertEqual(e?.code, code, body)
        }
    }

    func testCompatibleRequestAndReplies() async throws {
        let config = ProviderConfig(kind: .compatible, model: "qwen-vl", baseURL: URL(string: "http://127.0.0.1:11434/v1"))
        let ok = FakeTransport(json: #"{"choices":[{"message":{"content":"<think>where</think>\nclick 7 8 \"Go\""},"finish_reason":"stop"}]}"#)
        let (events, error) = await collect(try OpenAICompatibleClient(config: config, transport: ok).stream(sampleRequest()))
        XCTAssertNil(error)
        XCTAssertEqual(events, [.delta("click 7 8 \"Go\""), .completed])
        let request = try XCTUnwrap(ok.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:11434/v1/chat/completions")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "no key, no header")
        let body = jsonBody(request)
        XCTAssertEqual(body["stream"] as? Bool, false)
        let user = (body["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]] ?? []
        XCTAssertTrue(((user.last?["image_url"] as? [String: Any])?["url"] as? String ?? "").hasPrefix("data:image/jpeg;base64,"))

        let keyed = FakeTransport(json: #"{"choices":[{"message":{"content":[{"type":"text","text":"look"}]},"finish_reason":"stop"}]}"#)
        let remote = ProviderConfig(kind: .compatible, model: "deepseek-v4.1-flash", baseURL: URL(string: "https://openrouter.ai/api/v1"), apiKey: "or-key")
        let (parts, _) = await collect(try OpenAICompatibleClient(config: remote, transport: keyed).stream(sampleRequest()))
        XCTAssertEqual(parts, [.delta("look"), .completed])
        XCTAssertEqual(keyed.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer or-key")

        let length = FakeTransport(json: #"{"choices":[{"message":{"content":"cl"},"finish_reason":"length"}]}"#)
        let (cut, _) = await collect(try OpenAICompatibleClient(config: config, transport: length).stream(sampleRequest()))
        XCTAssertEqual(cut, [.truncated("length")])
        let filtered = FakeTransport(json: #"{"choices":[{"message":{"content":""},"finish_reason":"content_filter"}]}"#)
        let (_, e) = await collect(try OpenAICompatibleClient(config: config, transport: filtered).stream(sampleRequest()))
        XCTAssertEqual(e?.code, "refused")
    }
}

final class VisionCheckTests: XCTestCase {
    struct Scripted: ModelClient {
        let reply: String
        func stream(_ request: TurnRequest) -> ModelStream {
            let (events, c) = AsyncThrowingStream<ModelEvent, Error>.makeStream()
            c.yield(.delta(reply))
            c.yield(.completed)
            c.finish()
            return ModelStream(events: events, cancel: {})
        }
    }

    func testMarkerPicture() {
        let marker = VisionMarker(center: CGPoint(x: 100, y: 80))
        let frame = marker.frame()
        XCTAssertTrue(frame.isValid)
        let i = (80 * marker.width + 100) * 4
        XCTAssertEqual(Array(frame.pixels[i..<i + 4]), [0, 0, 230, 255])
        XCTAssertTrue(marker.accepts(CGPoint(x: 110, y: 70)))
        XCTAssertFalse(marker.accepts(CGPoint(x: 200, y: 80)))
    }

    func testNonCommandReplyFails() async {
        let marker = VisionMarker(center: CGPoint(x: 100, y: 80))
        do {
            try await ProviderFactory.checkVision(client: Scripted(reply: "I see a red square."), marker: marker)
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual((error as? ProviderError)?.code, "vision_check_failed")
        }
    }

    func testAccurateClickPasses() async throws {
        let parserReady = (try? CommandParser.parse("click 1 1 \"A\"").get()) != nil
        try XCTSkipUnless(parserReady, "Core CommandParser is not merged into this base yet")
        let marker = VisionMarker(center: CGPoint(x: 100, y: 80))
        try await ProviderFactory.checkVision(client: Scripted(reply: "click 101 79 \"Red square\"\n"), marker: marker)
    }
}
