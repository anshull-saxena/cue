import CoreGraphics
import Providers
import XCTest
import CueCore
@testable import LiveBrain

private actor Tokens: AccessTokenSource {
    private(set) var replaced = 0
    private let error: ProviderError?
    init(error: ProviderError? = nil) { self.error = error }
    func accessToken() throws -> String { if let error { throw error }; return "plan-0" }
    func replace(rejected: String) throws -> String { replaced += 1; return "plan-\(replaced)" }
}

private final class SentRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    func add(_ request: URLRequest) -> Int { lock.withLock { requests.append(request); return requests.count } }
    var keys: [String] { lock.withLock { requests.map { $0.value(forHTTPHeaderField: "Authorization") ?? "" } } }
    var bodies: [[String: Any]] {
        lock.withLock { requests.map { (try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data())) as? [String: Any] ?? [:] } }
    }
}

/// Tasks on a ChatGPT plan. No network, no screen and no input.
@MainActor final class ChatGPTTaskTests: XCTestCase {
    private let events = Collector(), sink = RecordingSink(), desktop = FakeDesktop(), sent = SentRequests()
    private let frames = FakeFrames(makeFrame(id: 1, signature: [UInt8](repeating: 100, count: 2560)))
    private var folder = "", server: FakeServer!

    override func setUp() async throws { reset() }
    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: folder) }

    private func reset() {
        TierMemory.reset()
        server = FakeServer()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("plan-\(UUID().uuidString)").path
    }

    private var options: LiveOptions { LiveOptions(config: ProviderConfig(provider: .chatGPT, model: "gpt-6.1-terra")) }

    /// `reply` answers the requests over HTTPS, counted from 1. A socket is used only with `socket`.
    private func start(tokens: Tokens = Tokens(), socket: FakeServer.Reply? = nil,
                       _ reply: @escaping @Sendable (Int, @Sendable () -> Void, (String) -> Void) throws -> Void) throws -> LiveBrain {
        let (events, sent, server) = (events, sent, server!)
        if let socket { server.reply = socket }
        var connect: (@Sendable () throws -> any ResponsesChannel)?
        if socket != nil { connect = { try server.connect() } }
        let brain = LiveBrain(options: options, key: "sk-must-never-be-used", frames: frames, desktop: desktop, sink: sink,
                              log: try LiveRunLog(folder: folder), onEvent: { events.add($0) },
                              reader: { request, _, first, line in try reply(sent.add(request), first, line) }, connect: connect, tokens: tokens)
        brain.start()
        return brain
    }

    /// Over HTTPS all pictures go out again each time, so only the newest of the earlier ones does.
    func testOnlyOneEarlierScreenGoesAlongOverHTTPS() async throws {
        let frames = frames, desktop = desktop
        let brain = try start { number, first, line in
            first()
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    desktop.front = (42, "com.example.app\(number)")
                    frames.latest = makeFrame(id: number + 1, signature: [UInt8](repeating: UInt8(number % 6 * 40), count: 2560))
                }
            }
            line(number < 5 ? "wait 50" : "done")
        }
        defer { brain.shutdown() }
        _ = await run(brain)
        let pictures = sent.bodies.map { body in
            (body["input"] as? [[String: Any]] ?? []).reduce(0) { sum, message in
                sum + (message["content"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "input_image" }.count
            }
        }
        XCTAssertEqual(pictures.first, 1)
        XCTAssertEqual(pictures.max(), 2, "\(pictures)")
    }

    private func run(_ brain: LiveBrain, line: UInt = #line) async -> LabEvent? {
        let before = events.events.count
        brain.submit("Save the report")
        let kinds: Set<LabEvent.Kind> = [.finished, .finishedWithoutAction, .failed, .stopped]
        let ok = await waitUntil(8) { self.events.events.dropFirst(before).contains { kinds.contains($0.kind) } && !brain.isTaskOpen }
        XCTAssertTrue(ok, line: line)
        brain.shutdown()
        return events.events.dropFirst(before).last { kinds.contains($0.kind) }
    }

    func testTheRequestCarriesTheTokenAndOnlyWhatPlansTake() async throws {
        let brain = try start { number, first, line in first(); line(number == 1 ? "key cmd+s" : "done") }
        let end = await run(brain)
        XCTAssertEqual(end?.kind, .finished)
        XCTAssertFalse(sink.actions.isEmpty, "commands run as with any provider")
        XCTAssertEqual(Set(sent.keys), ["Bearer plan-0"])
        for body in sent.bodies {
            XCTAssertEqual(Set(body.keys), ["model", "stream", "store", "instructions", "input", "reasoning"])
            XCTAssertEqual(body["store"] as? Bool, false)
            XCTAssertEqual(body["stream"] as? Bool, true)
            let input = try XCTUnwrap(body["input"] as? [[String: Any]])
            XCTAssertTrue(input.allSatisfy { ["user", "assistant"].contains($0["role"] as? String) }, "no system message, which plans refuse")
            let last = try XCTUnwrap(input.last?["content"] as? [[String: Any]])
            XCTAssertEqual(last.last?["type"] as? String, "input_image")
        }
        let second = try XCTUnwrap(sent.bodies.dropFirst().first?["input"])
        XCTAssertTrue("\(second)".contains("Results:"), "the whole context goes along, as nothing is stored")
    }

    func testARefusedTokenIsRenewedInTheMiddleOfATask() async throws {
        let brain = try start { number, first, line in
            if number == 1 { throw ProviderError.unauthorized }
            first()
            line("done")
        }
        let end = await run(brain)
        XCTAssertNotEqual(end?.kind, .failed)
        XCTAssertEqual(Array(sent.keys.prefix(2)), ["Bearer plan-0", "Bearer plan-1"])
    }

    func testAnExhaustedPlanEndsTheTaskAndIsNotPaidForOtherwise() async throws {
        let brain = try start { _, _, _ in throw ProviderError.planLimitReached }
        let end = await run(brain)
        XCTAssertEqual(end?.kind, .failed)
        XCTAssertEqual(end?.note, "Your ChatGPT plan has reached its usage limit for now. See Manage Usage in Settings. Nothing was billed elsewhere.")
        XCTAssertEqual(sent.keys, ["Bearer plan-0"], "asked once, and with no other key")
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(TraceHistory.load(folder: folder).first?.failure, "plan_limit_reached")
    }

    func testWithoutASignInNothingIsSent() async throws {
        let brain = try start(tokens: Tokens(error: .signInRequired)) { _, first, line in first(); line("done") }
        let end = await run(brain)
        XCTAssertEqual(end?.kind, .failed)
        XCTAssertEqual(end?.note, "Your ChatGPT session has ended. Sign in with ChatGPT in Settings.")
        XCTAssertTrue(sent.keys.isEmpty)
    }

    func testAReplyThatBreaksOffIsNotAskedForAgain() async throws {
        let brain = try start { _, first, line in
            first()
            line("key cmd+s")
            throw ProviderError.server(status: 503)
        }
        let end = await run(brain)
        XCTAssertEqual(end?.kind, .failed)
        XCTAssertEqual(sent.keys.count, 1)
        XCTAssertLessThanOrEqual(sink.actions.count, 1)
    }

    func testASocketGoesOnFromTheLastReplyWithoutATier() async throws {
        let brain = try start(socket: { request, _ in request.answer(request.number == 1 ? ["key cmd+s"] : ["done"]) }) { _, _, _ in
            XCTFail("no need for HTTPS")
        }
        let end = await run(brain)
        XCTAssertEqual(end?.kind, .finished)
        let requests = server.requests
        XCTAssertGreaterThanOrEqual(requests.count, 2)
        XCTAssertEqual(requests.dropFirst().first?.body["previous_response_id"] as? String, "resp-1")
        XCTAssertTrue(requests.allSatisfy { $0.body["service_tier"] == nil && $0.body["store"] as? Bool == false })
    }

    func testASocketPlansMayNotUseGivesWayToHTTPS() async throws {
        for (status, code) in [(403, "subscription_sharing_route_not_supported"), (401, "subscription_sharing_invalid_user"), (503, "x"), (404, "x")] {
            reset()
            let before = sent.keys.count
            let brain = try start(socket: { request, _ in request.fail(status, code) }) { _, first, line in first(); line("done") }
            _ = await run(brain)
            XCTAssertGreaterThan(sent.keys.count, before, "\(status) \(code)")
            try? FileManager.default.removeItem(atPath: folder)
        }
    }

    func testALimitSaidOnTheSocketIsFinal() async throws {
        let brain = try start(socket: { request, _ in request.fail(429, "subscription_sharing_usage_limit_exceeded") }) { _, _, _ in
            XCTFail("asked again")
        }
        let end = await run(brain)
        XCTAssertEqual(end?.kind, .failed)
        XCTAssertEqual(server.requests.count, 1)
    }

    /// The model has a list price, but nobody is billed it.
    func testNoAmountInDollarsIsShown() async throws {
        let brain = try start(socket: { request, _ in request.answer(request.number == 1 ? ["key cmd+s"] : ["done"]) }) { _, _, _ in }
        let end = await run(brain)
        XCTAssertGreaterThan(end?.usage?.input ?? 0, 0)
        XCTAssertNil(end?.usage?.dollars)
        let kept = try XCTUnwrap(TraceHistory.load(folder: folder).first?.usage)
        XCTAssertNil(kept.dollars)
    }

    func testThereIsNoWarmUpOnAPlan() {
        XCTAssertFalse(ModelProvider.chatGPT.supportsWarmUp)
        XCTAssertFalse(ModelProvider.chatGPT.supportsServiceTier)
        XCTAssertEqual(options.profile, .openAI, "the same commands and checks as with an OpenAI key")
    }
}
