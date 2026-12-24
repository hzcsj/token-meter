import Foundation

struct Pricing: Codable {
    let meta: Meta
    let modelsUSD: [String: ModelPrice]
    let fallbackModel: String
    let codexModelsUSD: [String: CodexModelPrice]
    let codexFallbackModel: String
    var priceHistory: [HistoricalPrices]? = nil
    var timeSchedules: [String: TimeSchedule]? = nil
    var qoderModels: [String: String]? = nil

    /// Event-time pricing, independent of the user's local timezone.
    struct TimeSchedule: Codable {
        let timezone: String
        let peakWeekdays: [Int]
        let peakHours: [[Int]]
        let offPeakMultiplier: Double
        let holidayTimezone: String
        let holidays: [String]

        enum CodingKeys: String, CodingKey {
            case timezone, holidays
            case peakWeekdays = "peak_weekdays"
            case peakHours = "peak_hours"
            case offPeakMultiplier = "off_peak_multiplier"
            case holidayTimezone = "holiday_timezone"
        }

        func multiplier(at timestamp: Date) -> Double {
            guard timestamp.timeIntervalSince1970.isFinite,
                  let zone = TimeZone(identifier: timezone),
                  let holidayZone = TimeZone(identifier: holidayTimezone) else { return 1 }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = holidayZone
            let components = calendar.dateComponents([.year, .month, .day], from: timestamp)
            guard let year = components.year, let month = components.month, let date = components.day else { return 1 }
            let day = String(format: "%04d-%02d-%02d", year, month, date)
            if holidays.contains(day) { return offPeakMultiplier }
            calendar.timeZone = zone
            let weekday = calendar.component(.weekday, from: timestamp)
            let hour = calendar.component(.hour, from: timestamp)
            let peak = peakWeekdays.contains(weekday) && peakHours.contains {
                $0.count == 2 && hour >= $0[0] && hour < $0[1]
            }
            return peak ? 1 : offPeakMultiplier
        }
    }

    /// Prior rates apply strictly before the cutoff; missing models use current rates.
    struct HistoricalPrices: Codable {
        let effectiveUntil: Date
        let modelsUSD: [String: ModelPrice]?
        let codexModelsUSD: [String: CodexModelPrice]?

        enum CodingKeys: String, CodingKey {
            case effectiveUntil = "effective_until"
            case modelsUSD = "models_usd_per_mtok"
            case codexModelsUSD = "codex_models_usd_per_mtok"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let cutoff = try values.decode(String.self, forKey: .effectiveUntil)
            guard let date = ISO8601DateFormatter().date(from: cutoff) else {
                throw DecodingError.dataCorruptedError(forKey: .effectiveUntil, in: values,
                    debugDescription: "Expected an ISO 8601 price cutoff with timezone")
            }
            effectiveUntil = date
            modelsUSD = try values.decodeIfPresent([String: ModelPrice].self, forKey: .modelsUSD)
            codexModelsUSD = try values.decodeIfPresent([String: CodexModelPrice].self, forKey: .codexModelsUSD)
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(ISO8601DateFormatter().string(from: effectiveUntil), forKey: .effectiveUntil)
            try values.encodeIfPresent(modelsUSD, forKey: .modelsUSD)
            try values.encodeIfPresent(codexModelsUSD, forKey: .codexModelsUSD)
        }
    }

    struct Meta: Codable {
        let exchangeRateUSDtoCNY: Double
        let lastUpdated: String

        enum CodingKeys: String, CodingKey {
            case exchangeRateUSDtoCNY = "usd_to_cny_rate"
            case lastUpdated = "last_updated"
        }
    }

    struct ModelPrice: Codable {
        let input: Double
        let output: Double
        let cacheWrite5m: Double
        let cacheWrite1h: Double
        let cacheRead: Double
        let currency: String?
        let longContextThreshold: Int?
        let longContextInclusive: Bool?
        let longInput: Double?
        let longOutput: Double?
        let longCacheWrite5m: Double?
        let longCacheWrite1h: Double?
        let longCacheRead: Double?
        var timeSchedule: String? = nil

        enum CodingKeys: String, CodingKey {
            case input, output
            case cacheWrite5m = "cache_write_5m"
            case cacheWrite1h = "cache_write_1h"
            case cacheRead = "cache_read"
            case currency
            case longContextThreshold = "long_context_threshold"
            case longContextInclusive = "long_context_inclusive"
            case longInput = "long_input"
            case longOutput = "long_output"
            case longCacheWrite5m = "long_cache_write_5m"
            case longCacheWrite1h = "long_cache_write_1h"
            case longCacheRead = "long_cache_read"
            case timeSchedule = "time_schedule"
        }

        var isCNY: Bool {
            currency == "CNY"
        }

        func effectiveRates(inputTokens: Int) -> (
            input: Double,
            output: Double,
            cacheWrite5m: Double,
            cacheWrite1h: Double,
            cacheRead: Double
        ) {
            guard let threshold = longContextThreshold else {
                return (input, output, cacheWrite5m, cacheWrite1h, cacheRead)
            }

            let usesLongRates = longContextInclusive == true
                ? inputTokens >= threshold
                : inputTokens > threshold
            guard usesLongRates else {
                return (input, output, cacheWrite5m, cacheWrite1h, cacheRead)
            }

            return (
                longInput ?? input,
                longOutput ?? output,
                longCacheWrite5m ?? cacheWrite5m,
                longCacheWrite1h ?? cacheWrite1h,
                longCacheRead ?? cacheRead
            )
        }
    }

    struct CodexModelPrice: Codable {
        let input: Double
        let cachedInput: Double
        let cacheWrite: Double?
        let output: Double
        let longContextThreshold: Int?
        let longInput: Double?
        let longCachedInput: Double?
        let longCacheWrite: Double?
        let longOutput: Double?
        let serviceTierMultipliers: [String: Double]?

        enum CodingKeys: String, CodingKey {
            case input
            case cachedInput = "cached_input"
            case cacheWrite = "cache_write"
            case output
            case longContextThreshold = "long_context_threshold"
            case longInput = "long_input"
            case longCachedInput = "long_cached_input"
            case longCacheWrite = "long_cache_write"
            case longOutput = "long_output"
            case serviceTierMultipliers = "service_tier_multipliers"
        }

        func effectiveRates(inputTokens: Int) -> (input: Double, cachedInput: Double, cacheWrite: Double, output: Double) {
            guard let threshold = longContextThreshold, inputTokens > threshold else {
                return (input, cachedInput, cacheWrite ?? input, output)
            }
            return (
                longInput ?? input,
                longCachedInput ?? cachedInput,
                longCacheWrite ?? longInput ?? cacheWrite ?? input,
                longOutput ?? output
            )
        }

        func serviceTierMultiplier(_ serviceTier: String) -> Double {
            serviceTierMultipliers?[serviceTier.lowercased()] ?? 1.0
        }
    }

    enum CodingKeys: String, CodingKey {
        case meta = "_meta"
        case modelsUSD = "models_usd_per_mtok"
        case fallbackModel = "fallback_model"
        case codexModelsUSD = "codex_models_usd_per_mtok"
        case codexFallbackModel = "codex_fallback_model"
        case priceHistory = "price_history"
        case timeSchedules = "time_schedules"
        case qoderModels = "qoder_models"
    }
}

extension Pricing {
    func findModelPrice(_ model: String, at timestamp: Date? = nil) -> ModelPrice {
        let key = modelsUSD[model] != nil ? model : modelsUSD.keys
            .filter { model.isPricingVariant(of: $0) }
            .max(by: { $0.count < $1.count }) ?? fallbackModel

        let timestamp = timestamp ?? Date()
        if let history = priceHistory?.filter({
               timestamp < $0.effectiveUntil && $0.modelsUSD?[key] != nil
           }).min(by: { $0.effectiveUntil < $1.effectiveUntil }),
           let price = history.modelsUSD?[key] {
            return price
        }
        return modelsUSD[key] ?? modelsUSD[fallbackModel] ?? modelsUSD.values.first!
    }

    func findKnownModelPrice(_ model: String, at timestamp: Date? = nil) -> ModelPrice? {
        guard let key = resolveKnownModelKey(model) else { return nil }

        let timestamp = timestamp ?? Date()
        if let history = priceHistory?.filter({
               timestamp < $0.effectiveUntil && $0.modelsUSD?[key] != nil
           }).min(by: { $0.effectiveUntil < $1.effectiveUntil }),
           let price = history.modelsUSD?[key] {
            return price
        }
        return modelsUSD[key]
    }

    func resolveKnownModelKey(_ model: String) -> String? {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if modelsUSD[trimmed] != nil { return trimmed }

        let unqualified: String
        if let slash = trimmed.lastIndex(of: "/") {
            unqualified = String(trimmed[trimmed.index(after: slash)...])
        } else {
            unqualified = trimmed
        }
        guard !unqualified.isEmpty else { return nil }

        let lowered = unqualified.lowercased()
        if let match = matchCatalogKey(lowered) { return match }

        let withoutBrackets = stripBracketedTags(from: lowered)
        let normalized = normalizeModelDelimiters(withoutBrackets)
        guard !normalized.isEmpty else { return nil }
        if let match = matchCatalogKey(normalized) { return match }

        let reasoningSuffixes = [
            "-non-thinking",
            "-no-thinking",
            "-extra-high",
            "-very-high",
            "-reasoning",
            "-thinking",
            "-minimal",
            "-medium",
            "-effort",
            "-xhigh",
            "-high",
            "-none",
            "-low",
            "-med",
            "-max",
            "-off"
        ]

        var candidate = normalized
        while true {
            var stripped = false
            for suffix in reasoningSuffixes where candidate.hasSuffix(suffix) {
                let next = String(candidate.dropLast(suffix.count))
                guard !next.isEmpty else { continue }
                candidate = next
                stripped = true
                if let match = matchCatalogKey(candidate) { return match }
                break
            }
            if !stripped, let withoutDate = stripTrailingDateSuffix(from: candidate) {
                candidate = withoutDate
                stripped = true
                if let match = matchCatalogKey(candidate) { return match }
            }
            if !stripped {
                break
            }
        }

        return nil
    }

    private func matchCatalogKey(_ candidate: String) -> String? {
        if modelsUSD[candidate] != nil { return candidate }
        if candidate.hasPrefix("deepseek-v4.1-flash"),
           candidate.range(of: #"^deepseek-v4\.1-flash(-[0-9]{4})?$"#, options: .regularExpression) != nil,
           modelsUSD["deepseek-flash"] != nil { return "deepseek-flash" }
        if candidate.hasPrefix("claude-"), candidate.contains(".") {
            let hyphenated = candidate.replacingOccurrences(of: ".", with: "-")
            if modelsUSD[hyphenated] != nil { return hyphenated }
        }
        return nil
    }

    private func stripBracketedTags(from value: String) -> String {
        var result = ""
        var depth = 0
        for char in value {
            if char == "[" {
                depth += 1
            } else if char == "]" {
                if depth > 0 { depth -= 1 }
            } else if depth == 0 {
                result.append(char)
            }
        }
        return result
    }

    private func normalizeModelDelimiters(_ value: String) -> String {
        var result = ""
        var previousWasHyphen = false
        for char in value {
            if char.isWhitespace || char == "_" || char == "(" || char == ")" ||
               char == "," || char == ":" || char == "@" || char == "-" {
                if !result.isEmpty && !previousWasHyphen {
                    result.append("-")
                    previousWasHyphen = true
                }
            } else {
                result.append(char)
                previousWasHyphen = false
            }
        }
        while result.last == "-" {
            result.removeLast()
        }
        return result
    }

    private func stripTrailingDateSuffix(from value: String) -> String? {
        let chars = Array(value)
        if chars.count > 11,
           chars[chars.count - 11] == "-",
           chars[chars.count - 6] == "-",
           chars[chars.count - 3] == "-",
           chars[(chars.count - 10)..<(chars.count - 6)].allSatisfy(\.isASCIIDigit),
           chars[(chars.count - 5)..<(chars.count - 3)].allSatisfy(\.isASCIIDigit),
           chars[(chars.count - 2)..<chars.count].allSatisfy(\.isASCIIDigit) {
            return String(chars.dropLast(11))
        }
        if chars.count > 9,
           chars[chars.count - 9] == "-",
           chars[(chars.count - 8)..<chars.count].allSatisfy(\.isASCIIDigit) {
            return String(chars.dropLast(9))
        }
        return nil
    }

    func timeMultiplier(for price: ModelPrice, at timestamp: Date) -> Double {
        guard let key = price.timeSchedule, let schedule = timeSchedules?[key] else { return 1 }
        return schedule.multiplier(at: timestamp)
    }

    func findCodexModelPrice(_ model: String, at timestamp: Date? = nil) -> CodexModelPrice {
        let key = codexModelsUSD[model] != nil ? model : codexModelsUSD.keys
            .filter { model.isPricingVariant(of: $0) }
            .max(by: { $0.count < $1.count }) ?? codexFallbackModel

        let timestamp = timestamp ?? Date()
        if let history = priceHistory?.filter({
               timestamp < $0.effectiveUntil && $0.codexModelsUSD?[key] != nil
           }).min(by: { $0.effectiveUntil < $1.effectiveUntil }),
           let price = history.codexModelsUSD?[key] {
            return price
        }
        return codexModelsUSD[key] ?? codexModelsUSD[codexFallbackModel] ?? codexModelsUSD.values.first!
    }
}

private extension String {
    func isPricingVariant(of baseModel: String) -> Bool {
        guard self != baseModel, hasPrefix(baseModel) else { return false }
        let suffix = dropFirst(baseModel.count)
        return suffix.hasPrefix("-") || suffix.hasPrefix("[") ||
            suffix.hasPrefix(":") || suffix.hasPrefix("@")
    }
}

private extension Character {
    var isASCIIDigit: Bool {
        isASCII && isNumber
    }
}
