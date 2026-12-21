import AppKit

struct MenuBuilder {
    private let monoFont = NSFont(name: "Menlo", size: 12) ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private let smallFont = NSFont(name: "Menlo", size: 11) ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    private struct SourceSummaries {
        let groups: [(name: String, summary: UsageSummary)]

        func breakdown(for row: DailyUsage) -> [(name: String, usage: DailyUsage)] {
            groups.compactMap { name, summary in
                let usage: DailyUsage?
                switch row.date {
                case "week": usage = summary.weekTotal
                case "month": usage = summary.monthTotal
                case "all": usage = summary.allTimeTotal
                default: usage = summary.byDay.first { $0.date == row.date }
                }
                guard let usage, usage.messageCount > 0 else { return nil }
                return (name, usage)
            }
        }
    }

    func build(
        claudeUsage: UsageSummary?,
        codexUsage: UsageSummary?,
        openCodeUsage: UsageSummary?,
        antigravityUsage: UsageSummary? = nil,
        qoderUsage: UsageSummary? = nil,
        codexQuota: CodexQuota?,
        antigravityQuota: [AntigravityQuotaGroup] = [],
        isUsageLoading: Bool = false,
        settingsMenuItem: NSMenuItem? = nil,
        now: Date = Date()
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        addVerticalPadding(to: menu)

        let mergedUsage = mergeUsage([claudeUsage, codexUsage, openCodeUsage, antigravityUsage, qoderUsage], now: now)
        let sourceSummaries = tooltipSources([("Claude Code", claudeUsage), ("Codex", codexUsage),
                                              ("OpenCode", openCodeUsage), ("Qoder", qoderUsage),
                                              ("待分类", antigravityUsage)], now: now)
        var columns = mergedUsage.map { calculateColumns(usage: $0) }
        let sections = MenuQuotaSection.sections(codex: codexQuota, google: antigravityQuota, now: now)
        let headerWidth = sections.map { textWidth($0.title, font: smallFont) + MenuLayout.safeMargin }.max() ?? 0
        let quotaColumns = MenuQuotaRowView.Columns(lines: sections.flatMap(\.rows), font: monoFont,
                                                   minimum: max(columns?.contentWidth ?? 0, headerWidth))
        if !sections.isEmpty { columns?.contentWidth = quotaColumns.content }
        for section in sections {
            addTextRow(section.title, color: .secondary, font: smallFont, to: menu)
            for line in section.rows {
                let item = NSMenuItem()
                item.view = MenuQuotaRowView(line: line, columns: quotaColumns, font: monoFont)
                menu.addItem(item)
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
        let tooltips = makeFieldTooltips(sources.breakdown(for: usage), total: usage)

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

    private func tooltipSources(_ sources: [(String, UsageSummary?)], now: Date) -> SourceSummaries {
        var days: [String: [DailyUsage]] = [:]
        for (fallback, summary) in sources {
            guard let summary else { continue }
            for (name, rows) in summary.familyDays ?? [fallback: summary.byDay] {
                days[name, default: []].append(contentsOf: rows)
            }
        }
        let order = ["Claude Code", "Codex", "OpenCode", "Qoder", "Gemini", "Claude", "GPT", "其他模型", "待分类"]
        return SourceSummaries(groups: order.compactMap { name in
            days[name].map { (name, mergeDays($0, now: now)) }
        })
    }

    private func makeFieldTooltips(_ sources: [(name: String, usage: DailyUsage)], total: DailyUsage) -> MenuUsageRowView.FieldTooltips? {
        guard sources.count >= 2 || sources.contains(where: { ["Gemini", "Claude", "GPT", "Qoder"].contains($0.name) }) else { return nil }
        return .init(
            tokens: sourceTooltip(sources, total: total) { "\(humanizeTokens($0.tokens)) Tok" },
            count: sourceTooltip(sources, total: total) { "\(humanizeCount($0.messageCount))次" },
            cost: sourceTooltip(sources, total: total) { $0.displayCost }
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
        return mergeDays(availableSummaries.flatMap(\.byDay), now: now)
    }

    private func mergeDays(_ rows: [DailyUsage], now: Date) -> UsageSummary {

        var mergedByDay: [String: (tokens: Int, cost: Double, messages: Int)] = [:]
        var unpricedDays = Set<String>()

        for day in rows {
            if day.unpriced == true { unpricedDays.insert(day.date) }
            let prior = mergedByDay[day.date] ?? (tokens: 0, cost: 0, messages: 0)
            mergedByDay[day.date] = (prior.tokens + day.tokens, prior.cost + day.costCNY, prior.messages + day.messageCount)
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
