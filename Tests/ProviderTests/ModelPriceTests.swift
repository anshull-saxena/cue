import XCTest
@testable import Providers

final class ModelPriceTests: XCTestCase {
    private func dollars(_ model: String, _ tier: String? = nil, input: Double = 0, cached: Double = 0, written: Double = 0,
                         output: Double = 0) -> Double? {
        ModelPrice.dollars(model: model, tier: tier, input: input, cached: cached, written: written, output: output)
    }

    func testEveryOfferedModelHasAPrice() {
        for model in OpenAIModel.offered { XCTAssertNotNil(dollars(model.id, "fast", input: 1), model.id) }
        for model in ClaudeModel.offered { XCTAssertNotNil(dollars(model.id, input: 1), model.id) }
        XCTAssertNil(dollars("my-model", "fast", input: 1))
    }

    /// The rows of both price pages: plain input, cache read, cache write and output, for a million tokens each.
    func testPricesMatchTheListPrices() throws {
        let rows: [(String, String?, Double, [Double])] = [
            ("gpt-6.1-terra", "default", 100, [1, 0.05, 1.25, 5]), ("gpt-6.1-terra", "fast", 100, [2, 0.10, 2.50, 10]),
            ("gpt-6.1-terra", "priority", 272_001, [4, 0.20, 5, 15]),
            ("gpt-6.2-sol", "default", 272_000, [2, 0.10, 2.50, 10]), ("gpt-6.2-sol", "fast", 272_001, [8, 0.40, 10, 30]),
            ("gpt-6.3-astra", "fast", 100, [16, 0.80, 20, 80]), ("gpt-6.3-astra", "default", 272_001, [16, 0.80, 20, 60]),
            ("claude-sonnet-5-6", nil, 900_000, [2, 0.10, 2.50, 10]),
            ("claude-haiku-5-5", nil, 100_000, [0.10, 0.01, 0.125, 0.50]), ("claude-haiku-5-5", nil, 100_001, [0.50, 0.05, 0.625, 2.50]),
        ]
        for (model, tier, prompt, prices) in rows {
            let plain = try XCTUnwrap(dollars(model, tier, input: prompt))
            let found = [plain, try XCTUnwrap(dollars(model, tier, input: prompt, cached: prompt)),
                         try XCTUnwrap(dollars(model, tier, input: prompt, written: prompt)),
                         try XCTUnwrap(dollars(model, tier, input: prompt, output: prompt)) - plain]
            for (value, price) in zip(found, prices) { XCTAssertEqual(value / prompt * 1e6, price, accuracy: 1e-9, "\(model) \(prompt)") }
        }
    }

    func testAnOpenAITierWithoutAKnownPriceHasNone() {
        for tier in [nil, "auto", "flex", "scale", "other"] { XCTAssertNil(dollars("gpt-6.1-terra", tier, input: 1), tier ?? "none") }
    }
}
