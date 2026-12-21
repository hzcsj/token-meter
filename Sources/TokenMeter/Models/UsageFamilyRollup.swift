import Foundation

/// An alternate partition of existing priced records, never an additional source of usage.
struct UsageFamilyRollup {
    private var rows: [String: [String: DailyUsage]] = [:]

    mutating func add(_ record: UsageRecord, day: String) {
        let key = Self.label(model: record.model, source: record.source)
        let old = rows[key]?[day]
        rows[key, default: [:]][day] = DailyUsage(date: day, tokens: (old?.tokens ?? 0) + record.tokens.total,
            costCNY: (old?.costCNY ?? 0) + record.costCNY, messageCount: (old?.messageCount ?? 0) + 1,
            unpriced: (old?.unpriced == true || record.unpriced == true) ? true : nil)
    }

    var days: [String: [DailyUsage]] { rows.mapValues { $0.values.sorted { $0.date > $1.date } } }

    static func label(model: String, source: UsageRecord.Source) -> String {
        let id = (model.lowercased().split(separator: "/").last.map(String.init) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let first = id.split { !$0.isLetter && !$0.isNumber }.first
        if first == "gemini" { return "Gemini" }
        if first == "claude" { return "Claude" }
        switch source {
        case .claude: return "Claude Code"
        case .opencode: return "OpenCode"
        case .qoder: return "Qoder"
        case .codex: return "Codex"
        case .antigravity: return first == "gpt" ? "GPT" : "其他模型"
        }
    }
}
