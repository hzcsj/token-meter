import XCTest
@testable import TokenMeter

final class DecemberPricingTests: XCTestCase {
    func testDecemberCatalogAndHistory() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let p = try JSONDecoder().decode(Pricing.self, from: Data(contentsOf: root.appendingPathComponent("Resources/pricing.json")))
        let before = ISO8601DateFormatter().date(from: "2026-11-30T23:59:59Z")!
        let after = before.addingTimeInterval(1)
        for k in ["gpt-5.6", "gpt-5.6-sol", "gpt-5.6-sol-2026-07-09"] {
            let promo = p.findCodexModelPrice(k, at: before)
            let standard = p.findCodexModelPrice(k, at: after)
            XCTAssertEqual([promo.input, promo.cachedInput, promo.output], [4, 0.4, 20])
            XCTAssertEqual([standard.input, standard.cachedInput, standard.output], [5, 0.5, 30])
            let long = standard.effectiveRates(inputTokens: 272_001)
            XCTAssertEqual([long.input, long.cachedInput, long.cacheWrite, long.output], [10, 1, 12.5, 45])
            XCTAssertEqual(p.findModelPrice(k, at: before).cacheRead, 0.4)
            XCTAssertEqual(p.findModelPrice(k, at: after).output, 30)
            XCTAssertEqual(p.findModelPrice(k, at: ISO8601DateFormatter().date(from: "2026-08-01T00:00:00Z")).input, 5)
        }
        let glm = p.findModelPrice("glm-5.4"), q = p.findModelPrice("qwen4-35b-a3b")
        XCTAssertTrue(glm.isCNY && q.isCNY)
        XCTAssertEqual([glm.input, glm.cacheRead, glm.output], [8, 2, 28])
        XCTAssertEqual([q.input, q.cacheRead, q.output, q.cacheWrite5m, q.cacheWrite1h], [0.4, 0.02, 2.4, 0.5, 0.8])
    }
}
