import XCTest
@testable import TokenMeter

final class GPT63PricingTests: XCTestCase {
    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
    private func catalog() throws -> Pricing {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(Pricing.self,
            from: Data(contentsOf: root.appendingPathComponent("Resources/pricing.json")))
    }

    func testAstra63UsesOwnRatesInBothCatalogs() throws {
        let pricing = try catalog()
        let at = date("2026-12-12T00:00:00Z")
        for model in ["gpt-6.3-astra", "gpt-6.3-astra-2026-12-11", "gpt-6.3-astra[1m]"] {
            let codex = pricing.findCodexModelPrice(model, at: at)
            let general = pricing.findModelPrice(model, at: at)
            XCTAssertEqual([codex.input, codex.cachedInput, codex.cacheWrite, codex.output], [8, 0.4, 10, 40])
            XCTAssertEqual([general.input, general.cacheRead, general.cacheWrite5m, general.cacheWrite1h, general.output],
                           [8, 0.4, 10, 10, 40])
            let long = codex.effectiveRates(inputTokens: 272_001)
            XCTAssertEqual([long.input, long.cachedInput, long.cacheWrite, long.output], [16, 0.8, 20, 60])
            let generalLong = general.effectiveRates(inputTokens: 272_001)
            XCTAssertEqual([generalLong.input, generalLong.cacheRead, generalLong.output], [16, 0.8, 60])
            XCTAssertEqual(codex.effectiveRates(inputTokens: 272_000).input, 8)
        }
        // A longer prefix must not resolve to the GPT-6.2 entry or the Codex fallback.
        XCTAssertNotNil(pricing.findKnownModelPrice("gpt-6.3-astra"))
    }

    func testAstra63SupportsFastButNotUltrafast() throws {
        let price = try catalog().findCodexModelPrice("gpt-6.3-astra", at: date("2026-12-12T00:00:00Z"))
        XCTAssertEqual(price.serviceTierMultiplier("fast"), 2)
        XCTAssertEqual(price.serviceTierMultiplier("PRIORITY"), 2)
        XCTAssertEqual(price.serviceTierMultiplier("default"), 1)
        XCTAssertEqual(price.serviceTierMultiplier("ultrafast"), 1)
    }

    func testAstra63CodexCostMatchesAstra62StandardRates() {
        let at = date("2026-12-12T00:00:00Z")
        for tier in ["default", "fast"] {
            let astra63 = PricingEngine.shared.calculateCodexCNY(input: 100_000, cachedInput: 40_000,
                cacheWriteInput: 20_000, output: 10_000, reasoning: 5_000, model: "gpt-6.3-astra",
                serviceTier: tier, at: at)
            let astra62 = PricingEngine.shared.calculateCodexCNY(input: 100_000, cachedInput: 40_000,
                cacheWriteInput: 20_000, output: 10_000, reasoning: 5_000, model: "gpt-6.2-astra",
                serviceTier: tier, at: at)
            XCTAssertEqual(astra63, astra62, accuracy: 0.000001)
            XCTAssertEqual(astra63, 6.552 * (tier == "fast" ? 2 : 1), accuracy: 0.000001)
        }
    }
}
