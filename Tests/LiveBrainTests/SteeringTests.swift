import Providers
import XCTest
@testable import LiveBrain

/// Corrections into a running reply, against a made-up server in this process. Nothing here opens a socket or needs a key.
@MainActor final class SteeringTests: XCTestCase {
    private var server: SteerServer!
    private var lines: Lines!

    override func setUp() async throws {
        TierMemory.reset()
        fresh()
    }

    private func fresh() { (server, lines) = (SteerServer(), Lines()) }

    private func socket(steers: Bool = true, silence: Double = 10_000) -> LiveSocket {
        var timeouts = LiveSocket.Timeouts()
        (timeouts.firstEvent, timeouts.gap) = (silence, silence)
        let server = server!
        return LiveSocket(timeouts: timeouts, steers: steers) { server.connect() }
    }

    private func request(_ chain: LiveSocket.Chain? = nil) -> LiveRequest {
        LiveRequest(options: LiveOptions(), history: [["role": "user", "content": "Instruction: x"]], frame: makeFrame(id: 1),
                    speakerStillTalking: false, chain: chain)
    }

    private typealias Running = Task<LiveSocket.Chain?, Error>

    private func start(_ socket: LiveSocket, _ steering: LiveSteering?, chain: LiveSocket.Chain? = nil) -> Running {
        let (request, lines) = (request(chain), lines!)
        return Task.detached {
            try await socket.respond(request, steering: steering, log: nil, onFirst: {}, onLine: { lines.add($0, steering?.revision ?? 0) })
        }
    }

    private func sent(_ count: Int, line: UInt = #line) async {
        let ok = await waitUntil { self.server.sent.count >= count }
        XCTAssertTrue(ok, "nothing was sent", line: line)
    }

    private func pause() async { try? await Task.sleep(nanoseconds: 60_000_000) }

    /// A reply `r1` that has handed over "one" and got a correction the server has seen.
    private func steered(_ socket: LiveSocket) async throws -> (LiveSteering, Running) {
        let steering = try XCTUnwrap(socket.steering()), running = start(socket, steering)
        await sent(1)
        server.created("r1")
        server.say("one\ntw", "m1")
        let ok = await waitUntil { self.lines.all == ["0 one"] }
        XCTAssertTrue(ok)
        XCTAssertTrue(steering.steer("No, the other one"))
        await sent(2)
        return (steering, running)
    }

    private func error(of running: Running) async -> Error? {
        do { _ = try await running.value; return nil } catch { return error }
    }

    // MARK: Off, or not used

    func testOffThereIsNothingToSteerWithAndTheRequestIsTheSame() async throws {
        XCTAssertNil(LiveSocket { throw ProviderError.network }.steering())
        for steers in [false, true] {
            fresh()
            let socket = socket(steers: steers), running = start(socket, socket.steering())
            await sent(1)
            server.created("r1")
            server.say("one\ntwo", "m1")
            server.end("r1")
            let chain = try await running.value
            XCTAssertEqual(chain, LiveSocket.Chain(responseID: "r1", lane: "lane-1", link: 1, pictures: 1, lines: 2))
            let plain = try JSONSerialization.jsonObject(with: request().message(chain: nil, lane: "lane-1")) as? NSDictionary
            XCTAssertEqual(server.sent.map { $0 as NSDictionary }, [plain])
            XCTAssertEqual(lines.all, ["0 one", "0 two"])
        }
    }

    // MARK: A correction that is taken in

    func testTheSuccessorAnswersTheSameRequestAndTheNextOneGoesOnFromIt() async throws {
        let socket = socket(), (_, running) = try await steered(socket)
        let steer = server.sent[1]
        XCTAssertEqual(Set(steer.keys), ["type", "previous_response_id", "input"])
        XCTAssertEqual(steer["type"] as? String, "response.steer")
        XCTAssertEqual(steer["previous_response_id"] as? String, "r1")
        XCTAssertEqual(steer["input"] as? [[String: String]], [["role": "user", "content": "No, the other one"]])

        server.accept("r1")
        server.say("o\nthree\nfo", "m1")
        server.endText("incomplete", "m1")
        server.end("r1", reason: "steered")
        await pause()
        XCTAssertEqual(lines.all, ["0 one"], "nothing of the old reply, whole line or half")
        server.created("r2")
        server.say("ur\nfive", "m2")
        server.end("r2")
        let chain = try await running.value
        XCTAssertEqual(lines.all, ["0 one", "1 ur", "1 five"])
        XCTAssertEqual(chain, LiveSocket.Chain(responseID: "r2", lane: "lane-1", link: 1, pictures: 1, lines: 2))
        XCTAssertEqual(server.sent.count, 2, "the server starts the successor by itself")

        let next = start(socket, socket.steering(), chain: chain)
        await sent(3)
        XCTAssertEqual(server.sent[2]["previous_response_id"] as? String, "r2")
        XCTAssertEqual(server.sent[2]["stream_id"] as? String, "lane-1")
        server.created("r3")
        server.say("done", "m3")
        server.end("r3")
        let last = try await next.value
        XCTAssertEqual(last?.pictures, 2)
        XCTAssertEqual(server.opened, 1)
    }

    func testACompletedOriginalIsNoAnswerAndKeepsItsLane() async throws {
        let socket = socket(), (_, running) = try await steered(socket)
        server.accept("r1")
        server.say("o\n", "m1")
        server.end("r1")
        await pause()
        let other = start(socket, nil)
        await sent(3)
        XCTAssertEqual(server.sent[2]["stream_id"] as? String, "lane-2")
        other.cancel()
        server.created("r2")
        server.say("new\n", "m2")
        server.end("r2")
        let chain = try await running.value
        XCTAssertEqual(chain?.responseID, "r2")
        XCTAssertEqual(lines.all, ["0 one", "1 new"])
    }

    func testLateEventsOfTheOriginalAreDroppedAfterTheSuccessorBegan() async throws {
        let (_, running) = try await steered(socket())
        server.accept("r1")
        server.created("r2")
        server.say("ne", "m2")
        server.say("o\nold\n", "m1")
        server.endText("incomplete", "m1")
        server.end("r1", reason: "steered")
        server.end("r1")
        server.say("w\n", "m2")
        server.end("r2")
        let chain = try await running.value
        XCTAssertEqual(chain?.responseID, "r2")
        XCTAssertEqual(lines.all, ["0 one", "1 new"])
    }

    func testASteerFromWithinALineStopsTheOnesBehindIt() async throws {
        let socket = socket(), steering = try XCTUnwrap(socket.steering()), (request, lines) = (request(), lines!)
        let running = Task.detached {
            try await socket.respond(request, steering: steering, log: nil, onFirst: {}, onLine: {
                lines.add($0, steering.revision)
                if $0 == "one" { _ = steering.steer("Stop that") }
            })
        }
        await sent(1)
        server.created("r1")
        server.say("one\ntwo\nthree\n", "m1")
        await sent(2)
        server.created("r2")
        server.end("r2")
        _ = try await running.value
        XCTAssertEqual(lines.all, ["0 one"])
    }

    func testBeforeTheReplyHasAnIdTheCorrectionWaits() async throws {
        let socket = socket(), steering = try XCTUnwrap(socket.steering()), running = start(socket, steering)
        await sent(1)
        XCTAssertTrue(steering.steer("Wait"))
        await pause()
        XCTAssertEqual(server.sent.count, 1)
        // Nothing was sent for it yet, so the request may still be sent again, and the correction follows it.
        server.drop()
        await sent(2)
        XCTAssertEqual(server.sent[1]["type"] as? String, "response.create")
        server.created("r1")
        await sent(3)
        XCTAssertEqual(server.sent[2]["previous_response_id"] as? String, "r1")
        server.say("old\n", "m1")
        server.end("r1", reason: "steered")
        server.created("r2")
        server.say("new\n", "m2")
        server.end("r2")
        let chain = try await running.value
        XCTAssertEqual(chain?.responseID, "r2")
        XCTAssertEqual(lines.all, ["1 new"])
    }

    func testTwoInARowAreSentOneAfterTheOther() async throws {
        let (steering, running) = try await steered(socket())
        XCTAssertTrue(steering.steer("Second"))
        XCTAssertTrue(steering.steer("Third"))
        server.accept("r1")
        server.end("r1", reason: "steered")
        await pause()
        XCTAssertEqual(server.sent.count, 2, "only the next reply can take them")
        server.created("r2")
        server.say("early\n", "m2")
        await sent(3)
        XCTAssertEqual(server.sent[2]["previous_response_id"] as? String, "r2")
        XCTAssertEqual((server.sent[2]["input"] as? [[String: String]])?.map { $0["content"] }, ["Second", "Third"])
        server.accept("r2")
        server.end("r2")
        server.created("r3")
        server.say("last\n", "m3")
        server.end("r3")
        let chain = try await running.value
        XCTAssertEqual(chain, LiveSocket.Chain(responseID: "r3", lane: "lane-1", link: 1, pictures: 1, lines: 1))
        XCTAssertEqual(lines.all, ["0 one", "3 last"])
        XCTAssertFalse(steering.steer("Too late"), "the answer is out")
        XCTAssertEqual(server.sent.count, 3)
    }

    // MARK: A correction that is not

    func testWithoutASuccessorTheOutcomeIsUnknownAndNothingIsSentAgain() async throws {
        let cases: [(String, (SteerServer) -> Void)] = [
            ("dropped", { $0.accept("r1"); $0.drop() }),
            ("dropped after the original", { $0.accept("r1"); $0.end("r1", reason: "steered"); $0.drop() }),
            ("dropped before it was accepted", { $0.drop() }),
            ("silent", { $0.accept("r1") }),
            ("waiting for something", { $0.accept("r1"); $0.end("r1"); $0.push(["type": "response.steer.pending"]) }),
            ("error", { $0.accept("r1"); $0.push(["type": "error", "status": 500, "error": ["code": "server_error"]]) }),
            ("error of the connection", { $0.accept("r1"); $0.push(["type": "error", "error": ["code": "x"]], lane: nil) }),
            ("original failed", { $0.accept("r1"); $0.push(["type": "response.failed", "response": ["id": "r1"]]) }),
            ("cut off for another reason", { $0.accept("r1"); $0.end("r1", reason: "max_output_tokens") }),
        ]
        for (name, happens) in cases {
            fresh()
            let (steering, running) = try await steered(socket(silence: 250))
            happens(server)
            let failure = await error(of: running)
            XCTAssertTrue(failure is LiveSteering.Unknown, "\(name): \(String(describing: failure))")
            XCTAssertFalse(steering.steer("Again"), name)
            await pause()
            XCTAssertEqual(server.sent.count, 2, name)
            XCTAssertEqual(server.opened, 1, name)
            XCTAssertEqual(lines.all, ["0 one"], name)
        }
    }

    /// The same before the reply had any text, where a plain request would be sent again.
    func testNothingIsSentAgainOnceASteerWasSentEvenWithoutOutput() async throws {
        for commits in [false, true] {
            fresh()
            let socket = socket(), steering = try XCTUnwrap(socket.steering()), running = start(socket, steering)
            await sent(1)
            server.created("r1")
            XCTAssertTrue(steering.steer("No"))
            await sent(2)
            if commits { server.created("r2") }
            server.drop()
            let failure = await error(of: running)
            if commits { XCTAssertEqual(failure as? ProviderError, .streamEnded) } else { XCTAssertTrue(failure is LiveSteering.Unknown) }
            await pause()
            XCTAssertEqual(server.sent.count, 2)
            XCTAssertEqual(server.opened, 1)
        }
    }

    func testARefusalIsReportedOnceAndTheLaneComesBack() async throws {
        let cases: [(String, (SteerServer) -> Void, (SteerServer) -> Void)] = [
            ("steering_not_supported", { $0.refuse("r1", "steering_not_supported") }, { $0.end("r1") }),
            ("response_not_found", { $0.end("r1"); $0.refuse("r1", "response_not_found", lane: nil) }, { _ in }),
            ("response_already_completed", { $0.end("r1"); $0.refuse("r1", "response_already_completed") }, { _ in }),
            // Also after it was accepted this is a clear no.
            ("successor_creation_failed", { $0.accept("r1"); $0.end("r1", reason: "steered"); $0.refuse("r1", "successor_creation_failed") }, { _ in }),
        ]
        for (code, happens, after) in cases {
            fresh()
            let socket = socket(), (steering, running) = try await steered(socket)
            happens(server)
            let failure = await error(of: running)
            XCTAssertEqual(failure as? LiveSteering.Refused, LiveSteering.Refused(code: code))
            XCTAssertFalse(steering.steer("Again"), code)
            server.say("o\nlate\n", "m1")
            after(server)
            await pause()
            XCTAssertEqual(server.sent.count, 2, code)
            let next = start(socket, socket.steering())
            await sent(3)
            XCTAssertEqual(server.sent[2]["stream_id"] as? String, "lane-1", code)
            XCTAssertEqual(lines.all, ["0 one"], code)
            next.cancel()
        }
    }

    /// The reply has ended for the server, but its last lines are still being handed over.
    func testAfterTheEndOfTheReplyNothingIsSentAndItIsNoAnswer() async throws {
        let socket = socket(), steering = try XCTUnwrap(socket.steering()), (request, lines, server) = (request(), lines!, server!)
        let running = Task.detached {
            try await socket.respond(request, steering: steering, log: nil, onFirst: {
                server.end("r1")
                Thread.sleep(forTimeInterval: 0.1)
            }, onLine: {
                lines.add($0, steering.revision)
                _ = steering.steer("Too late")
            })
        }
        await sent(1)
        server.created("r1")
        server.say("one\ntwo\n", "m1")
        let failure = await error(of: running)
        XCTAssertEqual(failure as? LiveSteering.Refused, LiveSteering.Refused(code: "response_already_completed"))
        XCTAssertEqual(lines.all, ["0 one"])
        XCTAssertEqual(server.sent.count, 1)
    }

    func testACancelledRequestKeepsItsLaneUntilTheSuccessorEnds() async throws {
        let socket = socket(), (steering, running) = try await steered(socket)
        XCTAssertTrue(steering.steer("Second"))
        running.cancel()
        let failure = await error(of: running)
        XCTAssertTrue(failure is CancellationError)
        server.accept("r1")
        server.end("r1", reason: "steered")
        await pause()

        let second = start(socket, socket.steering())
        await sent(3)
        XCTAssertEqual(server.sent[2]["stream_id"] as? String, "lane-2", "a successor is still to come on the first")
        server.created("r2")
        server.say("late\n", "m2")
        server.end("r2")
        await pause()
        let third = start(socket, nil)
        await sent(4)
        XCTAssertEqual(server.sent[3]["stream_id"] as? String, "lane-1")
        XCTAssertEqual(server.sent.filter { $0["type"] as? String == "response.steer" }.count, 1, "the second one never left")
        XCTAssertEqual(lines.all, ["0 one"])
        second.cancel()
        third.cancel()
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    /// Each with the revision it came in.
    var all: [String] { lock.withLock { items } }
    func add(_ line: String, _ revision: Int) { lock.withLock { items.append("\(revision) \(line)") } }
}

// MARK: A server in memory

/// Keeps what it was sent and says only what a test tells it to, on the newest connection.
private final class SteerServer: @unchecked Sendable {
    private final class Channel: ResponsesChannel, @unchecked Sendable {
        private let received: @Sendable (String) -> Void
        private let stream: AsyncThrowingStream<String, Error>
        let input: AsyncThrowingStream<String, Error>.Continuation
        init(received: @escaping @Sendable (String) -> Void) {
            self.received = received
            (stream, input) = AsyncThrowingStream<String, Error>.makeStream()
        }
        func opened() async throws {}
        func send(_ text: String) async throws { received(text) }
        func receive() async throws -> String {
            for try await text in stream { return text }
            throw URLError(.networkConnectionLost)
        }
        func close() { input.finish(throwing: URLError(.networkConnectionLost)) }
    }

    private let lock = NSLock()
    private var list: [[String: Any]] = [], channels: [Channel] = []
    var sent: [[String: Any]] { lock.withLock { list } }
    var opened: Int { lock.withLock { channels.count } }

    func connect() -> any ResponsesChannel {
        let channel = Channel { [weak self] text in
            let message = try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
            self?.lock.withLock { self?.list.append(message) }
        }
        lock.withLock { channels.append(channel) }
        return channel
    }
    func drop() { lock.withLock { channels.last }?.close() }

    func push(_ event: [String: Any], lane: String? = "lane-1") {
        var event = event
        event["stream_id"] = lane
        _ = lock.withLock { channels.last }?.input.yield(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
    }
    func created(_ id: String) { push(["type": "response.created", "response": ["id": id]]) }
    func say(_ text: String, _ item: String) {
        push(["type": "response.output_text.delta", "delta": text, "item_id": item, "content_index": 0])
    }
    func endText(_ status: String, _ item: String) {
        push(["type": "response.output_item.done", "item": ["type": "message", "id": item, "status": status]])
    }
    /// With a reason the reply is incomplete.
    func end(_ id: String, reason: String? = nil) {
        var response: [String: Any] = ["id": id]
        if let reason { response["incomplete_details"] = ["reason": reason] }
        push(["type": reason == nil ? "response.completed" : "response.incomplete", "response": response])
    }
    func accept(_ id: String) { push(["type": "response.steer.accepted", "steer": ["id": "steer-1", "previous_response_id": id]]) }
    func refuse(_ id: String, _ code: String, lane: String? = "lane-1") {
        push(["type": "response.steer.failed", "steer": ["previous_response_id": id], "error": ["code": code]], lane: lane)
    }
}
