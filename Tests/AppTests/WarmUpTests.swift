import Providers
import XCTest
@testable import SkySteerApp

final class WarmUpTests: XCTestCase {
    func testOneWarmUpPerModelWithinTheInterval() {
        let name = "warm-up-\(UUID().uuidString)"
        var sent: [String] = []
        func warm(_ model: String, key: String = "a", at now: TimeInterval) {
            WarmUp.run(ProviderConfig(kind: .openai, model: model, apiKey: key), now: now) { sent.append(model) }
        }
        // Check Model, Start Rehearsal, then Type a Task.
        warm(name, at: 100)
        warm(name, at: 102)
        warm(name, key: "b", at: 104)
        XCTAssertEqual(sent, [name])
        warm(name + "-other", at: 105)
        XCTAssertEqual(sent.count, 2)
        warm(name, at: 100 + WarmUp.interval)
        XCTAssertEqual(sent.count, 3)
    }
}
