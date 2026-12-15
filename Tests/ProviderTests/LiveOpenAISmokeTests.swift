import Foundation
import XCTest
@testable import Providers
import SkySteerCore

/// One real request to the public OpenAI Responses API with a synthetic picture.
/// Skipped unless SKYSTEER_LIVE_OPENAI=1 and OPENAI_API_KEY are set. Prints timings only, never the key.
final class LiveOpenAISmokeTests: XCTestCase {
    func testResponsesStreamsOnSyntheticPicture() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["SKYSTEER_LIVE_OPENAI"] == "1", "live smoke test is opt-in")
        let config = try ProviderConfig.fromEnvironment(kind: .openai, environment: env)
        try XCTSkipIf(config.apiKey == nil, "OPENAI_API_KEY is not set")
        let client = try OpenAIResponsesClient(config: config)

        let marker = VisionMarker(width: 640, height: 400, center: CGPoint(x: 452, y: 137))
        let scene = DesktopScene(windows: [], focus: Focus(app: "dev.skysteer.smoke", windowID: nil))
        let request = TurnRequest(turn: 1, instructions: ["Click the center of the red square, then type \"hello\"."],
                                  results: [], observation: Observation(frame: marker.frame(), scene: scene))

        let started = labNow()
        var firstDelta: TimeInterval?
        var deltas = 0
        var text = ""
        var terminal: ModelEvent?
        for try await event in client.stream(request).events {
            switch event {
            case .delta(let d):
                if firstDelta == nil { firstDelta = labNow() }
                deltas += 1
                text += d
            case .completed, .truncated:
                terminal = event
            }
        }
        let total = labNow() - started
        let ttft = (firstDelta ?? labNow()) - started
        print(String(format: "LIVE_SMOKE model=%@ first_delta_ms=%.0f total_ms=%.0f deltas=%d terminal=%@",
                     config.model, ttft * 1000, total * 1000, deltas, String(describing: terminal)))
        print("LIVE_SMOKE reply:\n\(text)")
        XCTAssertEqual(terminal, .completed)
        XCTAssertGreaterThan(deltas, 0)
        let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        XCTAssertTrue(first.hasPrefix("click"), "first line should be a click")
    }
}
