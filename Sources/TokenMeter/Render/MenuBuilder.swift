import AppKit

struct MenuBuilder {
    private let monoFont = NSFont(name: "Menlo", size: 12) ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private let smallFont = NSFont(name: "Menlo", size: 11) ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    private struct FamilySummaries {
        let groups: [(name: String, summary: UsageSummary)]

        func breakdown(for row: DailyUsage) -> [(name: String, usage: DailyUsage)] {
            let active: [(name: String, usage: DailyUsage)] = groups.compactMap { name, summary in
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
            // All three fields share the period's token order. Ties keep the canonical family order.
            return active.sorted { lhs, rhs in
                if lhs.name == "Other" { return false }
                if rhs.name == "Other" { return true }
                return lhs.usage.tokens > rhs.usage.tokens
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

        let sources = [claudeUsage, codexUsage, openCodeUsage, antigravityUsage, qoderUsage]
        let mergedUsage = mergeUsage(sources, now: now)
        let familySummaries = tooltipFamilies(sources, now: now)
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
            addLocalUsageSection(usage, sources: familySummaries, to: menu, columns: columns!)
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

    private func addLocalUsageSection(_ usage: UsageSummary, sources: FamilySummaries, to menu: NSMenu, columns: MenuUsageRowView.ColumnWidths) {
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

    private func addUsageRow(_ usage: DailyUsage, sources: FamilySummaries, label: String? = nil, font: NSFont, color: MenuColor, columns: MenuUsageRowView.ColumnWidths, to menu: NSMenu) {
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

    private func tooltipFamilies(_ sources: [UsageSummary?], now: Date) -> FamilySummaries {
        var days: [String: [DailyUsage]] = [:]
        for case let summary? in sources {
            // A pre-3.0.1 snapshot may still have client labels until the first refresh.
            for (name, rows) in summary.familyDays ?? ["Other": summary.byDay] {
                let family = UsageFamilyRollup.names.contains(name) ? name : "Other"
                days[family, default: []].append(contentsOf: rows)
            }
        }
        return FamilySummaries(groups: UsageFamilyRollup.names.compactMap { name in
            days[name].map { (name, UsageSummary.mergeDays($0, now: now)) }
        })
    }

    private func makeFieldTooltips(_ sources: [(name: String, usage: DailyUsage)], total: DailyUsage) -> MenuUsageRowView.FieldTooltips? {
        guard !sources.isEmpty else { return nil }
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
        return UsageSummary.mergeDays(availableSummaries.flatMap(\.byDay), now: now)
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
