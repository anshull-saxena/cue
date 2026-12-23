import Providers
import XCTest
@testable import LiveBrain

/// One real request on the synthetic image. Runs only with SKYSTEER_LIVE_SMOKE=1 and OPENAI_API_KEY set.
final class LiveSmokeTests: XCTestCase {
    func testSyntheticImageFirstDelta() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SKYSTEER_LIVE_SMOKE"] == "1", let key = environment["OPENAI_API_KEY"], !key.isEmpty else {
            throw XCTSkip("Set SKYSTEER_LIVE_SMOKE=1 and OPENAI_API_KEY to run")
        }
        let frame = SyntheticScreen.frame()
        let options = LiveOptions()
        let body = LiveAPI.body(options: options, history: [["role": "user", "content": "Instruction: click the blue button."]],
                                words: nil, frame: frame)
        let request = try LiveAPI.request(options: options, key: key, body: body)
        let start = nowMs()
        let first = FirstBox()
        var lines: [String] = []
        try await LiveAPI.read(request, log: nil, onFirst: { first.mark(nowMs() - start) }) { lines.append($0) }
        let total = nowMs() - start
        let parsed = lines.first.flatMap { try? Step(line: $0) }
        print(String(format: "LIVE_BRAIN_SMOKE first_delta_ms=%.0f total_ms=%.0f lines=%d first_verb=%@",
                     first.value ?? -1, total, lines.count, parsed?.verb ?? "unparsed"))
        XCTAssertNotNil(first.value)
        XCTAssertNotNil(parsed)
    }

    /// A few real requests in one Claude message thread. Runs only with SKYSTEER_LIVE_SMOKE=1 and ANTHROPIC_API_KEY set.
    /// SKYSTEER_LIVE_MODEL picks another offered model and SKYSTEER_LIVE_EFFORT the effort.
    func testClaudeThreadGoesOn() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SKYSTEER_LIVE_SMOKE"] == "1", let key = environment["ANTHROPIC_API_KEY"], !key.isEmpty else {
            throw XCTSkip("Set SKYSTEER_LIVE_SMOKE=1 and ANTHROPIC_API_KEY to run")
        }
        let config = ProviderConfig(provider: .anthropic, model: environment["SKYSTEER_LIVE_MODEL"] ?? ClaudeModel.sonnet.id, apiKey: key,
                                    effort: environment["SKYSTEER_LIVE_EFFORT"].flatMap(ReasoningEffort.init(rawValue:)) ?? .standard)
        try await LiveBrain.checkVision(config: config)
        let thread = ClaudeThread(key: key), frame = SyntheticScreen.frame()
        var history: [[String: Any]] = [["role": "user", "content": "Instruction: click the blue button once per image, one line only."]]
        var chain: LiveSocket.Chain?
        for turn in 1...4 {
            let start = nowMs(), first = FirstBox()
            var lines: [String] = []
            let before = chain
            chain = try await thread.respond(LiveRequest(options: LiveOptions(config: config), history: history, frame: frame, chain: chain),
                                             log: nil, onFirst: { first.mark(nowMs() - start) }) { lines.append($0) }
            print(String(format: "CLAUDE_SMOKE turn=%d chained=%@ first_delta_ms=%.0f total_ms=%.0f lines=%d first_verb=%@", turn,
                         before == nil ? "no" : "yes", first.value ?? -1, nowMs() - start, lines.count,
                         lines.first.flatMap { try? Step(line: $0) }?.verb ?? "unparsed"))
            XCTAssertNotNil(chain, "the next request can go on from this reply")
            history += [["role": "assistant", "content": lines.joined(separator: "\n")], ["role": "user", "content": "Results:\n#\(turn) click: sent"]]
            chain?.from = history.count - 1
        }
    }
}

final class FirstBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Double?
    func mark(_ value: Double) { lock.withLock { if stored == nil { stored = value } } }
    var value: Double? { lock.withLock { stored } }
}
