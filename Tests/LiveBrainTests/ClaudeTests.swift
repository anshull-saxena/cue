import Foundation
import Providers
import SkySteerCore
import XCTest
@testable import LiveBrain

/// Answers Messages requests from a script, without a network.
private final class ClaudeServer: HTTPTransport, @unchecked Sendable {
    struct Answer {
        var status = 200, body = "", stays = false
    }
    private let lock = NSLock()
    private var answers: [Answer], taken: [URLRequest] = []
    init(_ answers: [Answer]) { self.answers = answers }

    var requests: [URLRequest] { lock.withLock { taken } }
    var bodies: [[String: Any]] {
        requests.map { ((try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data())) as? [String: Any]) ?? [:] }
    }

    func open(_ request: URLRequest) async throws -> (HTTPHead, AsyncThrowingStream<Data, Error>) {
        let answer = lock.withLock { () -> Answer in
            taken.append(request)
            return answers.isEmpty ? Answer(status: 500) : answers.removeFirst()
        }
        return (HTTPHead(status: answer.status), AsyncThrowingStream { stream in
            stream.yield(Data(answer.body.utf8))
            if !answer.stays { stream.finish() }
        })
    }

    static func event(_ fields: [String: Any]) -> String {
        "event: x\ndata: " + String(decoding: try! JSONSerialization.data(withJSONObject: fields), as: UTF8.self) + "\n\n"
    }

    static func reply(_ id: String, _ blocks: [[String]], stop: String? = "end_turn") -> Answer {
        var text = event(["type": "message_start", "message": ["id": id, "usage": ["input_tokens": 5, "cache_read_input_tokens": 20, "cache_creation_input_tokens": 3]]])
            // Thinking looks like a command here and must not run.
            + event(["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": ""]])
            + event(["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": "click 1 1\n"]])
            + event(["type": "content_block_stop", "index": 0])
        for (index, block) in blocks.enumerated() {
            text += event(["type": "content_block_start", "index": index + 1, "content_block": ["type": "text", "text": ""]])
            for delta in block { text += event(["type": "content_block_delta", "index": index + 1, "delta": ["type": "text_delta", "text": delta]]) }
            text += event(["type": "content_block_stop", "index": index + 1])
        }
        guard let stop else { return Answer(body: text) }
        return Answer(body: text + event(["type": "message_delta", "delta": ["stop_reason": stop], "usage": ["output_tokens": 7]])
            + event(["type": "message_stop"]))
    }

    static func refusal(_ status: Int, _ code: String?, message: String = "") -> Answer {
        var error: [String: Any] = ["type": "invalid_request_error", "message": message]
        if let code { error["details"] = ["error_code": code] }
        return Answer(status: status, body: String(decoding: try! JSONSerialization.data(withJSONObject: ["type": "error", "error": error]), as: UTF8.self))
    }
}

@MainActor final class ClaudeTests: XCTestCase {
    private var options: LiveOptions {
        LiveOptions(config: ProviderConfig(provider: .anthropic, model: ClaudeModel.sonnet.id, apiKey: "claude-key"))
    }
    private let history: [[String: Any]] = [["role": "user", "content": "Instruction: click it"]]

    private func request(_ history: [[String: Any]]? = nil, chain: LiveSocket.Chain? = nil, effort: String = "low") -> LiveRequest {
        var options = options
        options.effort = effort
        var request = LiveRequest(options: options, history: history ?? self.history, frame: makeFrame(id: 1), chain: chain)
        request.notes = "Notes: a"
        return request
    }

    private func thread(_ body: [String: Any]) -> [String: String]? { body["thread"] as? [String: String] }

    private func texts(_ body: [String: Any]) -> [String] {
        (body["messages"] as? [[String: Any]] ?? []).flatMap { ($0["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String } }
    }

    private func chain(_ id: String = "msg_1", from: Int = 1, pictures: Int = 1, effort: String = "low") -> LiveSocket.Chain {
        LiveSocket.Chain(responseID: id, lane: "", link: 0, pictures: pictures, from: from, lines: 1, effort: effort)
    }

    // MARK: Requests

    func testTheLogCountsTheWholePromptAndWhatWasWrittenToTheCache() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claude-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let log = try LiveRunLog(folder: folder), server = ClaudeServer([ClaudeServer.reply("msg_1", [["done"]])])
        _ = try await ClaudeThread(key: "claude-key", transport: server).respond(request(), log: log, onFirst: {}) { _ in }
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        for field in [#""input_tokens":28"#, #""cached_tokens":20"#, #""cache_write_tokens":3"#, #""output_tokens":7"#] {
            XCTAssertTrue(text.contains(field), field)
        }
    }

    func testANewThreadCarriesTheWholeContext() async throws {
        let server = ClaudeServer([ClaudeServer.reply("msg_1", [["cli", "ck 10 20\nwa", "it 100"]])])
        var lines: [String] = []
        let next = try await ClaudeThread(key: "claude-key", transport: server).respond(request(), log: nil, onFirst: {}) { lines.append($0) }
        XCTAssertEqual(lines, ["click 10 20", "wait 100"])
        XCTAssertEqual(next, chain(from: 0).with(lines: 2))

        let sent = try XCTUnwrap(server.requests.first), body = server.bodies[0]
        XCTAssertEqual(sent.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "x-api-key"), "claude-key")
        XCTAssertNil(sent.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(sent.value(forHTTPHeaderField: "anthropic-beta"), "message-threads-2026-08-12")
        XCTAssertEqual(Set(body.keys), ["model", "max_tokens", "stream", "output_config", "messages", "system", "thread", "cache_control"])
        XCTAssertEqual(body["model"] as? String, "claude-sonnet-5-6")
        XCTAssertEqual(body["output_config"] as? [String: String], ["effort": "low"])
        XCTAssertEqual(thread(body), ["type": "create"])
        XCTAssertEqual((body["system"] as? [[String: Any]])?.first?["text"] as? String, LivePrompt.instructions)
        XCTAssertEqual(texts(body), ["Notes: a", "Instruction: click it", "Current screen, 200 x 120 pixels:"])
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1, "neighbouring user turns are one")
        let image = (messages[0]["content"] as? [[String: Any]])?.last?["source"] as? [String: String]
        XCTAssertEqual(image, ["type": "base64", "media_type": "image/jpeg", "data": makeFrame(id: 1).jpeg.base64EncodedString()])
    }

    func testAContinuedThreadCarriesOnlyWhatIsNew() async throws {
        let server = ClaudeServer([ClaudeServer.reply("msg_2", [["done"]])])
        let later = history + [["role": "assistant", "content": "click 10 20"], ["role": "user", "content": "Results:\n#1 click: sent"]]
        let next = try await ClaudeThread(key: "k", transport: server).respond(request(later, chain: chain(from: 2)), log: nil, onFirst: {}) { _ in }
        let body = server.bodies[0]
        XCTAssertEqual(thread(body), ["type": "continue", "previous_message_id": "msg_1"])
        XCTAssertNil(body["system"], "a continued thread refuses it")
        XCTAssertEqual(texts(body), ["Results:\n#1 click: sent", "Current screen, 200 x 120 pixels:"])
        XCTAssertEqual(next?.pictures, 2)
    }

    /// The effort is fixed for a thread, and only so many pictures are kept in one.
    func testAChangedEffortOrTooManyPicturesStartAnotherThread() async throws {
        for (held, effort) in [(chain(), "medium"), (chain(pictures: LiveSocket.maxPictures), "low")] {
            let server = ClaudeServer([ClaudeServer.reply("msg_2", [["done"]])])
            _ = try await ClaudeThread(key: "k", transport: server).respond(request(chain: held, effort: effort), log: nil, onFirst: {}) { _ in }
            XCTAssertEqual(thread(server.bodies[0]), ["type": "create"])
            XCTAssertNotNil(server.bodies[0]["system"])
        }
    }

    /// Claude has no effort `none`, and leaving the effort out would mean `medium`.
    func testNoReasoningTurnsThinkingOffInEveryRequestOfTheThread() async throws {
        let server = ClaudeServer([ClaudeServer.reply("msg_1", [["wait 1"]]), ClaudeServer.reply("msg_2", [["done"]])])
        let thread = ClaudeThread(key: "k", transport: server)
        var next = try await thread.respond(request(effort: "none"), log: nil, onFirst: {}) { _ in }
        next?.from = history.count
        _ = try await thread.respond(request(chain: next, effort: "none"), log: nil, onFirst: {}) { _ in }
        XCTAssertEqual(server.bodies.map { self.thread($0)?["type"] }, ["create", "continue"])
        for body in server.bodies {
            XCTAssertEqual(body["thinking"] as? [String: String], ["type": "disabled"])
            XCTAssertEqual(body["output_config"] as? [String: String], ["effort": "low"])
        }
    }

    /// `none` and `low` send the same effort but not the same thinking, which is fixed for a thread.
    func testTurningThinkingOnStartsAnotherThread() async throws {
        let server = ClaudeServer([ClaudeServer.reply("msg_2", [["done"]])])
        _ = try await ClaudeThread(key: "k", transport: server).respond(request(chain: chain(effort: "none")), log: nil, onFirst: {}) { _ in }
        XCTAssertEqual(thread(server.bodies[0]), ["type": "create"])
        XCTAssertNil(server.bodies[0]["thinking"])
    }

    func testARefusedContinueSendsTheWholeContextOnce() async throws {
        for (status, code) in [(404, "thread_not_found"), (400, "thread_already_continued"), (400, "thread_continue_in_flight")] {
            let server = ClaudeServer([ClaudeServer.refusal(status, code), ClaudeServer.reply("msg_9", [["done"]])])
            var lines: [String] = []
            let next = try await ClaudeThread(key: "k", transport: server).respond(request(chain: chain()), log: nil, onFirst: {}) { lines.append($0) }
            XCTAssertEqual(server.bodies.map { thread($0)?["type"] }, ["continue", "create"], code)
            XCTAssertEqual(lines, ["done"], code)
            XCTAssertEqual(next?.responseID, "msg_9", code)
        }
    }

    func testWithoutThreadsTheRequestIsLeftToPlainOnes() async throws {
        let server = ClaudeServer([ClaudeServer.refusal(400, "thread_unsupported_request")])
        do {
            _ = try await ClaudeThread(key: "k", transport: server).respond(request(), log: nil, onFirst: {}) { _ in }
            XCTFail("Expected Unavailable")
        } catch let error as LiveSocket.Unavailable { XCTAssertEqual(error.reason, "not_supported") }
        let plain = try request().http(key: "k"), body = try XCTUnwrap(JSONSerialization.jsonObject(with: plain.httpBody!) as? [String: Any])
        XCTAssertNil(body["thread"])
        XCTAssertNil(body["cache_control"], "the current picture is not read again without a thread")
        XCTAssertNil(plain.value(forHTTPHeaderField: "anthropic-beta"))
    }

    func testOtherErrorsAreNotTriedAgain() async {
        let cases: [(ClaudeServer.Answer, ProviderError)] = [
            (ClaudeServer.refusal(401, nil), .unauthorized), (ClaudeServer.refusal(402, nil), .quotaExceeded),
            (ClaudeServer.refusal(400, nil, message: "Your credit balance is too low"), .quotaExceeded),
            (ClaudeServer.refusal(529, nil), .server(status: 529)),
        ]
        for (answer, expected) in cases {
            let server = ClaudeServer([answer])
            do {
                _ = try await ClaudeThread(key: "k", transport: server).respond(request(chain: chain()), log: nil, onFirst: {}) { _ in }
                XCTFail("Expected \(expected)")
            } catch { XCTAssertEqual(error as? ProviderError, expected) }
            XCTAssertEqual(server.requests.count, 1)
        }
    }

    // MARK: Replies

    /// The last line of a reply that did not end by itself may be half a command.
    func testTheLastLineOfACutOffReplyDoesNotRun() async {
        let cases: [(String?, ProviderError)] = [("max_tokens", .invalidResponse("The reply was cut off.")),
                                                 ("refusal", .refused("it declined the request")), (nil, .streamEnded)]
        for (stop, expected) in cases {
            let server = ClaudeServer([ClaudeServer.reply("msg_1", [["click 10 20\nclick 1"]], stop: stop)])
            var lines: [String] = []
            do {
                _ = try await ClaudeThread(key: "k", transport: server).respond(request(), log: nil, onFirst: {}) { lines.append($0) }
                XCTFail("Expected \(expected)")
            } catch { XCTAssertEqual(error as? ProviderError, expected) }
            XCTAssertEqual(lines, ["click 10 20"])
        }
    }

    func testALineNeverGoesOnInAnotherBlock() async throws {
        let server = ClaudeServer([ClaudeServer.reply("msg_1", [["wait 100"], ["done"]])])
        var lines: [String] = []
        _ = try await ClaudeThread(key: "k", transport: server).respond(request(), log: nil, onFirst: {}) { lines.append($0) }
        XCTAssertEqual(lines, ["wait 100", "done"])
    }

    func testTheFirstTurnIsTheUsersAndEmptyTextIsLeftOut() {
        let turns = ClaudeAPI.messages([["role": "assistant", "content": "done"], ["role": "user", "content": " "],
                                        ["role": "user", "content": "Instruction: b"], ["role": "assistant", "content": "wait 1"]])
        XCTAssertEqual(turns.map { $0["role"] as? String }, ["user", "assistant"])
    }

    // MARK: Turns

    private func brain(_ server: ClaudeServer) -> (LiveBrain, Collector, RecordingSink) {
        let events = Collector(), sink = RecordingSink()
        var options = options
        options.settle = 0
        let brain = LiveBrain(options: options, key: "k", frames: FakeFrames(makeFrame(id: 1)), desktop: FakeDesktop(), sink: sink,
                              log: nil, onEvent: events.add, transport: server)
        brain.start()
        return (brain, events, sink)
    }

    func testATaskGoesOnInItsThread() async {
        let server = ClaudeServer([ClaudeServer.reply("msg_1", [["click 10 20"]]), ClaudeServer.reply("msg_2", [["done"]])])
        let (brain, events, _) = brain(server)
        brain.submit("click it")
        let ended = await waitUntil { server.requests.count >= 2 && events.kinds().contains { [.finished, .finishedUnverified, .failed].contains($0) } || server.requests.count > 2 }
        XCTAssertTrue(ended)
        XCTAssertEqual(server.bodies.prefix(2).map { thread($0)?["type"] }, ["create", "continue"])
        XCTAssertEqual(thread(server.bodies[1])?["previous_message_id"], "msg_1")
        brain.shutdown()
    }

    /// A reply cut off here has used up the one before it, so new words start another thread with the whole context.
    func testNewWordsDuringAReplyStartAnotherThread() async {
        var hanging = ClaudeServer.reply("msg_1", [["wait 1"]], stop: nil)
        hanging.stays = true
        let server = ClaudeServer([hanging, ClaudeServer.reply("msg_2", [["done"]])])
        let (brain, _, _) = brain(server)
        brain.submit("first")
        let first = await waitUntil { server.requests.count == 1 }
        XCTAssertTrue(first)
        brain.submit("second")
        let second = await waitUntil { server.requests.count >= 2 }
        XCTAssertTrue(second)
        XCTAssertEqual(thread(server.bodies[1]), ["type": "create"])
        XCTAssertTrue(texts(server.bodies[1]).contains { $0.contains("first") })
        XCTAssertTrue(texts(server.bodies[1]).contains { $0.contains("second") })
        brain.shutdown()
    }

    // MARK: Check Model

    func testCheckModelTakesOnlyAClickInPixels() async throws {
        let config = ProviderConfig(provider: .anthropic, model: ClaudeModel.sonnet.id, apiKey: "k", effort: .high)
        let marker = VisionMarker(center: CGPoint(x: 400, y: 300))
        let hit = ClaudeServer([ClaudeServer.reply("m", [["click 402 298"]])])
        let space = try await LiveBrain.checkVision(config: config, marker: marker, transport: hit)
        XCTAssertEqual(space, .pixels)
        XCTAssertEqual(hit.bodies[0]["output_config"] as? [String: String], ["effort": "low"])
        XCTAssertNil(thread(hit.bodies[0]))
        // The same point counted from 0 to 1000.
        for (reply, why) in [("click 625 750", "the click missed the marker"), ("I see a square", "the reply was not a valid command")] {
            do {
                _ = try await LiveBrain.checkVision(config: config, marker: marker, transport: ClaudeServer([ClaudeServer.reply("m", [[reply]])]))
                XCTFail("Expected a failed check")
            } catch { XCTAssertEqual(error as? ProviderError, .visionCheckFailed(why)) }
        }
    }
}

private extension LiveSocket.Chain {
    func with(lines: Int) -> Self { Self(responseID: responseID, lane: lane, link: link, pictures: pictures, from: from, lines: lines, effort: effort) }
}
