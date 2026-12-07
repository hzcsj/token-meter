import AppKit

struct MenuBuilder {
    private let monoFont = NSFont(name: "Menlo", size: 12) ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private let smallFont = NSFont(name: "Menlo", size: 11) ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    private struct SourceBreakdown {
        let claude: DailyUsage
        let codex: DailyUsage
        let openCode: DailyUsage
        let antigravity: DailyUsage
        let total: DailyUsage
    }

    private struct SourceSummaries {
        let claude: UsageSummary?
        let codex: UsageSummary?
        let openCode: UsageSummary?
        let antigravity: UsageSummary?

        func breakdown(for total: DailyUsage) -> SourceBreakdown {
            SourceBreakdown(
                claude: usage(for: total, in: claude),
                codex: usage(for: total, in: codex),
                openCode: usage(for: total, in: openCode),
                antigravity: usage(for: total, in: antigravity),
                total: total
            )
        }

        private func usage(for total: DailyUsage, in summary: UsageSummary?) -> DailyUsage {
            let usage: DailyUsage?
            switch total.date {
            case "week": usage = summary?.weekTotal
            case "month": usage = summary?.monthTotal
            case "all": usage = summary?.allTimeTotal
            default: usage = summary?.byDay.first { $0.date == total.date }
            }
            return usage ?? DailyUsage(date: total.date, tokens: 0, costCNY: 0, messageCount: 0)
        }
    }

    func build(
        claudeUsage: UsageSummary?,
        codexUsage: UsageSummary?,
        openCodeUsage: UsageSummary?,
        antigravityUsage: UsageSummary? = nil,
        codexQuota: CodexQuota?,
        antigravityQuota: [AntigravityQuotaGroup] = [],
        isUsageLoading: Bool = false,
        settingsMenuItem: NSMenuItem? = nil
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        addVerticalPadding(to: menu)

        let now = Date()
        let mergedUsage = mergeUsage([claudeUsage, codexUsage, openCodeUsage, antigravityUsage], now: now)
        let sourceSummaries = SourceSummaries(
            claude: normalizedSummary(claudeUsage, now: now),
            codex: normalizedSummary(codexUsage, now: now),
            openCode: normalizedSummary(openCodeUsage, now: now),
            antigravity: normalizedSummary(antigravityUsage, now: now)
        )
        let columns = mergedUsage.map { calculateColumns(usage: $0) }

        if let quota = codexQuota {
            addCodexQuotaSection(quota, to: menu, columns: columns)
            menu.addItem(NSMenuItem.separator())
        }

        for group in antigravityQuota {
            let windows = group.windows.filter { ($0.reset ?? .distantFuture) > now }
            guard !windows.isEmpty else { continue }
            addTextRow("🔋 Antigravity · \(group.name)", color: .secondary, font: smallFont, to: menu)
            for window in windows {
                let remaining = String(format: "%.1f%%", window.fraction * 100)
                let reset = window.reset.map { "   \(DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short)) 重置" } ?? ""
                addTextRow("\(window.label) 额度剩余：\(remaining)\(reset)",
                           color: window.fraction <= 0.1 ? .red : .primary, font: monoFont, to: menu)
            }
            menu.addItem(.separator())
        }

        if let usage = mergedUsage {
            addLocalUsageSection(usage, sources: sourceSummaries, to: menu, columns: columns!)
        } else {
            addTextRow("📈 本地用量统计", color: .secondary, font: smallFont, to: menu)
            addTextRow(isUsageLoading ? "正在读取本地用量…" : "暂无本地用量",
                       color: .secondary, font: monoFont, to: menu)
        }

        if let settingsMenuItem {
            menu.addItem(NSMenuItem.separator())
            menu.addItem(settingsMenuItem)
        }

        addVerticalPadding(to: menu)

        return menu
    }

    // MARK: - Column Calculation

    private func calculateColumns(usage: UsageSummary) -> MenuUsageRowView.ColumnWidths {
        var allUsages: [DailyUsage] = []
        for day in usage.byDay.prefix(7) {
            allUsages.append(day)
        }
        allUsages.append(usage.weekTotal)
        allUsages.append(usage.monthTotal)
        allUsages.append(usage.allTimeTotal)

        var labels: [String] = []
        for day in usage.byDay.prefix(7) {
            labels.append(day.label)
        }
        labels.append("近7天累计")
        labels.append("当月累计")
        labels.append("历史累计")

        return MenuUsageRowView.ColumnWidths.calculate(labels: labels, usages: allUsages, font: monoFont)
    }

    // MARK: - Codex Quota Section

    private func addCodexQuotaSection(_ quota: CodexQuota, to menu: NSMenu, columns: MenuUsageRowView.ColumnWidths?) {
        let title = "🔋 Codex 额度 (\(quota.planType) · \(quota.model))"
        addTextRow(title, color: .secondary, font: smallFont, to: menu)

        let contentWidth = columns?.contentWidth ?? fallbackContentWidth()

        for window in quota.windows {
            let display = window.displayData
            let label = window.displayLabel
            let left = "\(label) 额度剩余：\(String(format: "%3.0f", display.remainingPercent))%"
            let timePercentStr = formatTimePercent(display.timePercent)
            let right = "\(display.countdown)  (\(timePercentStr))"
            let color: MenuColor = display.remainingPercent < display.timePercent ? .red : .primary

            let item = NSMenuItem()
            let view = MenuQuotaRowView(left: left, right: right, font: monoFont, color: color.nsColor, contentWidth: contentWidth)
            item.view = view
            menu.addItem(item)
        }
    }

    private func formatTimePercent(_ percent: Double) -> String {
        if percent < 10 {
            return String(format: "%.2f%%", percent)
        } else {
            return String(format: "%.1f%%", percent)
        }
    }

    private func fallbackContentWidth() -> CGFloat {
        let spaceWidth = textWidth(" ", font: monoFont)
        let sampleTexts = ["226.1M Tok", "180次", "¥1,854.24", "今日 (周四)"]
        let widths = sampleTexts.map { textWidth($0, font: monoFont) }
        return widths.reduce(0, +) + spaceWidth * 4
    }

    // MARK: - Local Usage Section

    private func addLocalUsageSection(_ usage: UsageSummary, sources: SourceSummaries, to menu: NSMenu, columns: MenuUsageRowView.ColumnWidths) {
        let title = "📈 本地用量统计"
        addTextRow(title, color: .secondary, font: smallFont, to: menu)

        for day in usage.byDay.prefix(7) {
            addUsageRow(day, sources: sources, font: monoFont, color: .primary, columns: columns, to: menu)
        }

        menu.addItem(NSMenuItem.separator())

        addUsageRow(usage.weekTotal, sources: sources, label: "近7天累计", font: monoFont, color: .primary, columns: columns, to: menu)
        addUsageRow(usage.monthTotal, sources: sources, label: "当月累计", font: monoFont, color: .primary, columns: columns, to: menu)
        addUsageRow(usage.allTimeTotal, sources: sources, label: "历史累计", font: monoFont, color: .primary, columns: columns, to: menu)
    }

    private func addUsageRow(_ usage: DailyUsage, sources: SourceSummaries, label: String? = nil, font: NSFont, color: MenuColor, columns: MenuUsageRowView.ColumnWidths, to menu: NSMenu) {
        let labelText = label ?? usage.label
        let tokenText = humanizeTokens(usage.tokens)
        let countText = humanizeCount(usage.messageCount)
        let costText = usage.displayCost
        let tooltips = makeFieldTooltips(sources.breakdown(for: usage))

        let item = NSMenuItem()
        let rowView = MenuUsageRowView(
            label: labelText,
            tokens: tokenText,
            count: countText,
            cost: costText,
            font: font,
            color: color.nsColor,
            columns: columns,
            tooltips: tooltips
        )
        item.view = rowView
        menu.addItem(item)
    }

    // MARK: - Merge Usage

    private func normalizedSummary(_ summary: UsageSummary?, now: Date) -> UsageSummary? {
        guard let summary else { return nil }
        return mergeUsage([summary], now: now)
    }

    private func makeFieldTooltips(_ breakdown: SourceBreakdown) -> MenuUsageRowView.FieldTooltips? {
        let activeSources: [(name: String, usage: DailyUsage)] = [
            ("Claude Code", breakdown.claude),
            ("Codex", breakdown.codex),
            ("OpenCode", breakdown.openCode),
            ("Antigravity", breakdown.antigravity)
        ].filter { $0.usage.messageCount > 0 }

        guard activeSources.count >= 2 else { return nil }

        return MenuUsageRowView.FieldTooltips(
            tokens: sourceTooltip(activeSources, total: breakdown.total) { "\(humanizeTokens($0.tokens)) Tok" },
            count: sourceTooltip(activeSources, total: breakdown.total) { "\(humanizeCount($0.messageCount))次" },
            cost: sourceTooltip(activeSources, total: breakdown.total) { $0.displayCost }
        )
    }

    private func sourceTooltip(
        _ sources: [(name: String, usage: DailyUsage)],
        total: DailyUsage,
        value: (DailyUsage) -> String
    ) -> [MenuTooltipRow] {
        sources.map { MenuTooltipRow(name: $0.name, value: value($0.usage)) }
            + [MenuTooltipRow(name: "合计", value: value(total))]
    }

    func mergeUsage(_ summaries: [UsageSummary?], now: Date = Date()) -> UsageSummary? {
        let availableSummaries = summaries.compactMap { $0 }
        guard !availableSummaries.isEmpty else { return nil }

        var mergedByDay: [String: (tokens: Int, cost: Double, messages: Int)] = [:]
        var unpricedDays = Set<String>()

        for summary in availableSummaries {
            for day in summary.byDay {
                if day.unpriced == true { unpricedDays.insert(day.date) }
                if let existing = mergedByDay[day.date] {
                    mergedByDay[day.date] = (
                        tokens: existing.tokens + day.tokens,
                        cost: existing.cost + day.costCNY,
                        messages: existing.messages + day.messageCount
                    )
                } else {
                    mergedByDay[day.date] = (
                        tokens: day.tokens,
                        cost: day.costCNY,
                        messages: day.messageCount
                    )
                }
            }
        }

        let byDay = mergedByDay.map { (date, data) in
            DailyUsage(
                date: date,
                tokens: data.tokens,
                costCNY: data.cost,
                messageCount: data.messages, unpriced: unpricedDays.contains(date) ? true : nil
            )
        }.sorted { $0.date > $1.date }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let todayStr = DateFormatter.yyyyMMdd.string(from: now)

        var recent7Days: [String] = []
        for i in 0..<7 {
            if let date = calendar.date(byAdding: .day, value: -i, to: now) {
                recent7Days.append(DateFormatter.yyyyMMdd.string(from: date))
            }
        }

        let weekRows = byDay.filter { recent7Days.contains($0.date) }
        let weekTotal = DailyUsage(
            date: "week",
            tokens: weekRows.reduce(0) { $0 + $1.tokens },
            costCNY: weekRows.reduce(0.0) { $0 + $1.costCNY },
            messageCount: weekRows.reduce(0) { $0 + $1.messageCount },
            unpriced: weekRows.contains { $0.unpriced == true } ? true : nil
        )

        let monthPrefix = String(todayStr.prefix(7))
        let monthRows = byDay.filter { $0.date.hasPrefix(monthPrefix) }
        let monthTotal = DailyUsage(
            date: "month",
            tokens: monthRows.reduce(0) { $0 + $1.tokens },
            costCNY: monthRows.reduce(0.0) { $0 + $1.costCNY },
            messageCount: monthRows.reduce(0) { $0 + $1.messageCount },
            unpriced: monthRows.contains { $0.unpriced == true } ? true : nil
        )

        let allTimeTotal = DailyUsage(
            date: "all",
            tokens: byDay.reduce(0) { $0 + $1.tokens },
            costCNY: byDay.reduce(0.0) { $0 + $1.costCNY },
            messageCount: byDay.reduce(0) { $0 + $1.messageCount },
            unpriced: unpricedDays.isEmpty ? nil : true
        )

        return UsageSummary(
            byDay: byDay,
            weekTotal: weekTotal,
            monthTotal: monthTotal,
            allTimeTotal: allTimeTotal
        )
    }

    // MARK: - Helpers

    private func addTextRow(_ text: String, color: MenuColor, font: NSFont, to menu: NSMenu) {
        let item = NSMenuItem()
        let rowView = MenuTextRowView(text: text, font: font, color: color.nsColor)
        item.view = rowView
        menu.addItem(item)
    }

    private func addVerticalPadding(to menu: NSMenu) {
        let item = NSMenuItem()
        let paddingView = MenuPaddingView(height: MenuLayout.verticalPad)
        item.view = paddingView
        menu.addItem(item)
    }

    private func humanizeTokens(_ count: Int) -> String {
        let str: String
        if count < 1000 { str = "\(count)" }
        else if count < 1_000_000 { str = String(format: "%.1fk", Double(count) / 1000.0) }
        else if count < 100_000_000 { str = String(format: "%.1fM", Double(count) / 1_000_000.0) }
        else if count < 1_000_000_000 { str = String(format: "%.0fM", Double(count) / 1_000_000.0) }
        else { str = String(format: "%.2fB", Double(count) / 1_000_000_000.0) }
        return str
    }

    private func humanizeCount(_ count: Int) -> String {
        if count < 10_000 { return "\(count)" }
        return String(format: "%.1fk", Double(count) / 1000.0)
    }

    private func isCJK(_ char: Character) -> Bool {
        let scalars = char.unicodeScalars
        guard let scalar = scalars.first else { return false }
        if scalar.value >= 0x4E00 && scalar.value <= 0x9FFF { return true }
        if scalar.value >= 0x3400 && scalar.value <= 0x4DBF { return true }
        if scalar.value >= 0xFF00 && scalar.value <= 0xFFEF { return true }
        if scalar.value == 0x3000 { return true }
        return false
    }
}

extension DateFormatter {
    static let yyyyMMdd: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return formatter
    }()
}
