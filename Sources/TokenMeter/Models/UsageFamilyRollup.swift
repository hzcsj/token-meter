import Foundation

/// An alternate partition of existing priced records, never an additional source of usage.
struct UsageFamilyRollup {
    static let names = ["GPT", "Gemini", "Claude", "Qwen", "GLM", "DeepSeek", "MiniMax", "Kimi", "Ling", "Step", "Other"]
    private static let labels = Dictionary(uniqueKeysWithValues: names.map { ($0.lowercased(), $0) })
    private var modelLabels: [String: String] = [:]
    private var rows: [String: [String: DailyUsage]] = [:]

    mutating func add(_ record: UsageRecord, day: String) {
        if modelLabels[record.model] == nil { modelLabels[record.model] = Self.label(model: record.model) }
        let key = modelLabels[record.model] ?? "Other"
        let old = rows[key]?[day]
        rows[key, default: [:]][day] = DailyUsage(date: day, tokens: (old?.tokens ?? 0) + record.tokens.total,
            costCNY: (old?.costCNY ?? 0) + record.costCNY, messageCount: (old?.messageCount ?? 0) + 1,
            unpriced: (old?.unpriced == true || record.unpriced == true) ? true : nil)
    }

    var days: [String: [DailyUsage]] { rows.mapValues { $0.values.sorted { $0.date > $1.date } } }

    static func label(model: String) -> String {
        let id = model.split(separator: "/").last?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard id != "claude code" else { return "Other" }
        // Versions may directly follow a family name, e.g. Qwen4 and Qwen3.8.
        return labels[String(id.prefix(while: \.isLetter))] ?? "Other"
    }
}
