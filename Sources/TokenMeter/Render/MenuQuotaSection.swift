import AppKit

struct MenuQuotaLine {
    let label: String
    let remaining: String
    let countdown: String
    let timeShare: String
    let color: MenuColor

    init(label: String, remaining: Double, window: CodexQuota.Window?, now: Date, distinguishFull: Bool = false) {
        self.label = "\(label) 额度剩余："
        let rounded = (remaining * 10).rounded() / 10
        if distinguishFull && remaining < 100 && rounded == 100 {
            self.remaining = "<100%"
        } else {
            self.remaining = rounded == rounded.rounded() ? String(format: "%.0f%%", rounded) : String(format: "%.1f%%", rounded)
        }
        guard let data = window?.displayData(at: now) else {
            countdown = "—"; timeShare = ""; color = .primary
            return
        }
        countdown = data.countdown
        timeShare = String(format: data.timePercent < 10 ? "(%.2f%%)" : "(%.1f%%)", data.timePercent)
        color = remaining < data.timePercent ? .red : .primary
    }
}

struct MenuQuotaSection {
    let title: String
    let rows: [MenuQuotaLine]

    static func sections(codex: CodexQuota?, google: [AntigravityQuotaGroup], now: Date) -> [Self] {
        var result: [Self] = []
        if let codex, !codex.windows.isEmpty {
            result.append(Self(title: "🔋 Codex 额度 (\(codex.planType) · \(codex.model))",
                               rows: codex.windows.map {
                MenuQuotaLine(label: $0.displayLabel, remaining: $0.remainingPercent, window: $0, now: now)
            }))
        }
        for group in google {
            let rows: [MenuQuotaLine] = group.windows.compactMap { item in
                guard let minutes = ["5H": 300, "7D": 10080][item.label],
                      item.reset.map({ $0 > now }) ?? true else { return nil }
                // A missing reset isn't evidence of a new full period. Show only what the CLI returned.
                let window = item.reset.map { CodexQuota.Window(sourceSlot: item.label, usedPercent: (1 - item.fraction) * 100,
                                                                windowMinutes: minutes, resetsAt: $0) }
                return MenuQuotaLine(label: item.label, remaining: item.fraction * 100, window: window, now: now,
                                     distinguishFull: item.label == "5H")
            }
            guard !rows.isEmpty else { continue }
            let name = ["gemini models": "Gemini", "claude and gpt models": "Claude / GPT"][group.name.lowercased()] ?? group.name
            let suffix = group.lastKnown ? " · 上次读取" : ""
            result.append(Self(title: "🔋 Antigravity 额度 (\(name))\(suffix)", rows: rows))
        }
        return result
    }
}
