import Foundation
import XCTest
@testable import Providers
import SkySteerCore

/// Real requests to the public OpenAI Responses API with synthetic pictures only.
/// Skipped unless SKYSTEER_LIVE_OPENAI=1 and OPENAI_API_KEY are set. Prints timings only, never the key.
final class LiveOpenAISmokeTests: XCTestCase {
    private struct Measure {
        var firstDelta: TimeInterval?
        var total: TimeInterval = 0
        var text = ""
        var terminal: ModelEvent?
    }

    private func measure(_ client: OpenAIResponsesClient, _ request: TurnRequest) async throws -> Measure {
        var m = Measure()
        let started = labNow()
        for try await event in client.stream(request).events {
            switch event {
            case .delta(let d):
                if m.firstDelta == nil { m.firstDelta = labNow() - started }
                m.text += d
            case .completed, .truncated:
                m.terminal = event
            }
        }
        m.total = labNow() - started
        return m
    }

    private func request() -> TurnRequest {
        let marker = VisionMarker(width: 1280, height: 800, center: CGPoint(x: 905, y: 274))
        let scene = DesktopScene(windows: [], focus: Focus(app: "dev.skysteer.smoke", windowID: nil))
        return TurnRequest(turn: 1, instructions: ["Click the center of the red square."], results: [],
                           observation: Observation(frame: marker.frame(), scene: scene))
    }

    private func ms(_ t: TimeInterval?) -> String { t.map { String(format: "%.0f", $0 * 1000) } ?? "nil" }

    private func wire(_ transport: URLSessionTransport) async -> String {
        // Task metrics arrive on the delegate queue shortly after the body ends.
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard let c = transport.lastConnection else { return "unknown" }
        return "\(c.protocolName ?? "?") reused=\(c.reused)"
    }

    /// Cold request on a fresh connection, then prime the shared session, then the same request warm.
    func testColdVersusPrimedFirstDelta() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["SKYSTEER_LIVE_OPENAI"] == "1", "live smoke test is opt-in")
        let config = try ProviderConfig.fromEnvironment(kind: .openai, environment: env)
        try XCTSkipIf(config.apiKey == nil, "OPENAI_API_KEY is not set")

        let fresh = URLSessionTransport(timeout: config.timeout)
        let cold = try await measure(try OpenAIResponsesClient(config: config, transport: fresh), request())
        print("LIVE_SMOKE cold    first_delta_ms=\(ms(cold.firstDelta)) total_ms=\(ms(cold.total)) wire=\(await wire(fresh))")

        let shared = URLSessionTransport.shared(timeout: config.timeout)
        let primed = await ProviderFactory.prime(config)
        print("LIVE_SMOKE prime   total_ms=\(ms(primed)) wire=\(await wire(shared))")

        let warm = try await measure(try OpenAIResponsesClient(config: config), request())
        print("LIVE_SMOKE warm    first_delta_ms=\(ms(warm.firstDelta)) total_ms=\(ms(warm.total)) wire=\(await wire(shared))")
        let tierKey = "\(config.destinationHost)|\(config.model)"
        print("LIVE_SMOKE service_tier=\(TierMemory.isUnsupported(tierKey) ? "refused, sent without" : "fast accepted")")
        print("LIVE_SMOKE cold reply: \(cold.text.split(whereSeparator: \.isNewline).first ?? "")")
        print("LIVE_SMOKE warm reply: \(warm.text.split(whereSeparator: \.isNewline).first ?? "")")

        XCTAssertNotNil(primed)
        XCTAssertEqual(cold.terminal, .completed)
        XCTAssertEqual(warm.terminal, .completed)
        XCTAssertEqual(shared.lastConnection?.reused, true, "the real request must reuse the primed connection")
        XCTAssertTrue(warm.text.hasPrefix("click"))
    }
}
