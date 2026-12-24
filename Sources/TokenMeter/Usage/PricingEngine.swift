import Foundation
import CryptoKit

final class PricingEngine {
    static let shared = PricingEngine()

    private let pricing: Pricing
    let cacheKey: String

    static func catalogFingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private init() {
        let paths = [
            Bundle.main.url(forResource: "pricing", withExtension: "json"),
            URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/pricing.json")
        ]

        var pricingData: Pricing?
        var catalogData = Data()
        for path in paths {
            if let url = path,
               let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode(Pricing.self, from: data) {
                pricingData = decoded
                catalogData = data
                break
            }
        }

        self.cacheKey = Self.catalogFingerprint(catalogData)
        self.pricing = pricingData ?? Pricing(
            meta: .init(exchangeRateUSDtoCNY: 7.0, lastUpdated: "unknown"),
            modelsUSD: [:],
            fallbackModel: "qwen3.7-max",
            codexModelsUSD: [:],
            codexFallbackModel: "gpt-5.6-sol"
        )
    }

    func calculateCNY(usage: UsageRecord.TokenUsage, model: String, at timestamp: Date? = nil) -> Double {
        if isZeroCostModel(model) {
            return 0.0
        }

        let timestamp = timestamp ?? Date()
        let price = pricing.findModelPrice(model, at: timestamp)
        return calculateCNY(usage: usage, price: price, at: timestamp)
    }

    func calculateKnownCNY(usage: UsageRecord.TokenUsage, model: String, at timestamp: Date? = nil) -> Double? {
        if isZeroCostModel(model) {
            return 0.0
        }

        let timestamp = timestamp ?? Date()
        guard let price = pricing.findKnownModelPrice(model, at: timestamp) else {
            return nil
        }
        return calculateCNY(usage: usage, price: price, at: timestamp)
    }

    // Keep the public version in history. Only the price lookup may use a different version.
    func qoderName(_ selection: String) -> String? {
        let key = selection.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let alias = pricing.qoderModels?[key] { return alias }
        if let alias = legacyAlias(key) { return alias }
        return publicModelName(key)
    }

    private func legacyAlias(_ key: String) -> String? {
        guard let separator = key.firstIndex(of: "_"), let aliases = pricing.qoderModels else { return nil }
        let prefix = String(key[..<separator])
        return aliases[prefix + "_latest"] ?? aliases[prefix]
    }

    // Never persist arbitrary strings from model selectors or diagnostic events.
    func publicModelName(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty, name.utf8.count <= 80 else { return nil }
        if pricing.modelsUSD[name] != nil { return name }
        let key = name.replacingOccurrences(of: #"[\s_]+"#, with: "-", options: .regularExpression)
            .replacingOccurrences(of: #"^qwen-(?=[0-9])"#, with: "qwen", options: .regularExpression)
        if pricing.modelsUSD[key] != nil { return key }
        if key.range(of: #"^(qwen|glm-|step-|kimi-k|deepseek-v|minimax-m|ling-)\d{1,3}(\.\d{1,3})?(-(air|pro|max|plus|flashx?|ultra|turbo|lite|mini|preview|highspeed))?(-[0-9]{4,8})?$"#,
                     options: .regularExpression) != nil { return key }
        // Provider-qualified and tagged catalog names are safe only after canonicalization.
        return pricing.resolveKnownModelKey(key)
    }

    func qoderModel(_ selection: String) -> String? {
        guard let name = qoderName(selection) else { return nil }
        if pricing.modelsUSD[name] != nil { return name }
        if name.hasPrefix("deepseek-v4.1-flash"), let key = pricing.resolveKnownModelKey(name) { return key }

        // Historical unqualified family selectors kept their original default tier.
        if name.range(of: #"^(kimi-k|deepseek-v)[0-9.]+$"#, options: .regularExpression) != nil {
            return pricing.qoderModels?[name.hasPrefix("kimi-") ? "kmodel_latest" : "dmodel"]
        }
        func tier(_ model: String) -> String {
            model.replacingOccurrences(of: #"-\d{4,8}$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"[0-9]+(\.[0-9]+)?"#, with: "", options: .regularExpression)
        }
        let target = tier(name)
        let family = name.prefix(while: \.isLetter)
        return pricing.modelsUSD.keys.filter { $0.hasPrefix(family) && tier($0) == target }
            .max { $0.compare($1, options: .numeric) == .orderedAscending }
    }

    private func isZeroCostModel(_ model: String) -> Bool {
        model.isEmpty ||
            model == "<synthetic>" ||
            model.lowercased().contains("dogfooding")
    }

    private func calculateCNY(usage: UsageRecord.TokenUsage, price: Pricing.ModelPrice, at timestamp: Date) -> Double {
        let rate = price.isCNY ? 1.0 : pricing.meta.exchangeRateUSDtoCNY
        let contextInput = max(0, usage.input)
            + max(0, usage.cacheWrite5m)
            + max(0, usage.cacheWrite1h)
            + max(0, usage.cacheRead)
        let rates = price.effectiveRates(inputTokens: contextInput)

        let usd = (
            Double(usage.input) * rates.input +
            Double(usage.output) * rates.output +
            Double(usage.cacheWrite5m) * rates.cacheWrite5m +
            Double(usage.cacheWrite1h) * rates.cacheWrite1h +
            Double(usage.cacheRead) * rates.cacheRead
        ) / 1_000_000.0

        return usd * rate * pricing.timeMultiplier(for: price, at: timestamp)
    }

    func calculateCodexCNY(
        input: Int,
        cachedInput: Int,
        cacheWriteInput: Int,
        output: Int,
        reasoning _: Int,
        model: String,
        serviceTier: String,
        at timestamp: Date? = nil
    ) -> Double {
        let price = pricing.findCodexModelPrice(model, at: timestamp)
        let rate = pricing.meta.exchangeRateUSDtoCNY

        let totalInput = max(0, input)
        let cached = min(totalInput, max(0, cachedInput))
        let cacheWrite = min(totalInput - cached, max(0, cacheWriteInput))
        let freshInput = totalInput - cached - cacheWrite
        let rates = price.effectiveRates(inputTokens: totalInput)

        let usd = (
            Double(freshInput) * rates.input +
            Double(cached) * rates.cachedInput +
            Double(cacheWrite) * rates.cacheWrite +
            Double(max(0, output)) * rates.output
        ) / 1_000_000.0

        return usd * rate * price.serviceTierMultiplier(serviceTier)
    }
}
