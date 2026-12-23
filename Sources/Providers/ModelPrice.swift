import Foundation

/// List prices of the offered models in US dollars per million tokens, for the estimate in Task History.
/// Prices change: this is the only place that holds them, and `asOf` says when they were read.
public struct ModelPrice: Sendable, Equatable {
    /// Shown next to the estimate. From developers.openai.com/api/docs/pricing and
    /// platform.claude.com/docs/en/about-claude/pricing on 23 December 2026.
    public static let asOf = "December 2026"

    /// A prompt over `tokens`, cached ones included, raises the prices of its whole request.
    struct Long: Sendable, Equatable { let tokens, input, output: Double }

    let input, cached, output: Double
    let long: Long?

    /// Writing to the cache costs this much more than plain input, for the shortest lifetime. The app asks for no other.
    private static let cacheWrite = 1.25
    /// By the tier the server says it used. Claude has none.
    private static let tiers = ["default": 1.0, "fast": 2, "priority": 2]
    private static let openAILong = Long(tokens: 272_000, input: 2, output: 1.5)

    private static let known: [String: ModelPrice] = [
        OpenAIModel.terra.id: ModelPrice(input: 1, cached: 0.05, output: 5, long: openAILong),
        OpenAIModel.sol.id: ModelPrice(input: 2, cached: 0.10, output: 10, long: openAILong),
        OpenAIModel.astra.id: ModelPrice(input: 8, cached: 0.40, output: 40, long: openAILong),
        ClaudeModel.sonnet.id: ModelPrice(input: 2, cached: 0.10, output: 10, long: nil),
        ClaudeModel.haiku.id: ModelPrice(input: 0.10, cached: 0.01, output: 0.50, long: Long(tokens: 100_000, input: 5, output: 5)),
    ]

    /// What one request costs. `input` counts the whole prompt, with what was read from the cache and written to it.
    /// Nil when the price is not known: another model, or an OpenAI reply without a tier listed here.
    public static func dollars(model: String, tier: String?, input: Double, cached: Double, written: Double, output: Double) -> Double? {
        guard let price = known[model] else { return nil }
        let isClaude = ClaudeModel.named(model) != nil
        guard let factor = isClaude ? 1 : tier.flatMap({ tiers[$0] }) else { return nil }
        let long = price.long.flatMap { input > $0.tokens ? $0 : nil }
        let plain = max(0, input - cached - written)
        let prompt = (plain + written * cacheWrite) * price.input + cached * price.cached
        return factor * (prompt * (long?.input ?? 1) + output * price.output * (long?.output ?? 1)) / 1_000_000
    }
}
