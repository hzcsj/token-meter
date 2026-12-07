import AppKit

enum MenuLayout {
    static let leftPad: CGFloat = 12
    static let rightPad: CGFloat = 12
    static let rowHeight: CGFloat = 22
    static let verticalPad: CGFloat = 6
    static let safeMargin: CGFloat = 2
}

func textWidth(_ text: String, font: NSFont) -> CGFloat {
    ceil((text as NSString).size(withAttributes: [.font: font]).width)
}

private func fieldFrame(for font: NSFont, x: CGFloat, width: CGFloat) -> NSRect {
    let lineHeight = ceil(font.ascender - font.descender + font.leading)
    let fieldHeight = lineHeight + 4
    let y = floor((MenuLayout.rowHeight - fieldHeight) / 2) - 1
    return NSRect(x: x, y: y, width: width, height: fieldHeight)
}

private func makeField(text: String, font: NSFont, color: NSColor,
                       x: CGFloat, width: CGFloat, alignment: NSTextAlignment,
                       tooltipRows: [MenuTooltipRow]? = nil) -> NSTextField {
    let field: NSTextField
    if let tooltipRows, !tooltipRows.isEmpty {
        field = MenuTooltipTextField(text: text, tooltipRows: tooltipRows)
    } else {
        field = NSTextField(labelWithString: text)
    }
    field.font = font
    field.textColor = color
    field.backgroundColor = .clear
    field.drawsBackground = false
    field.isEditable = false
    field.isBordered = false
    field.alignment = alignment
    field.frame = fieldFrame(for: font, x: x, width: width)
    field.cell?.truncatesLastVisibleLine = false
    field.lineBreakMode = .byClipping
    return field
}

final class MenuTextRowView: NSView {
    override var allowsVibrancy: Bool { false }

    convenience init(text: String, font: NSFont, color: NSColor) {
        let tWidth = textWidth(text, font: font) + MenuLayout.safeMargin
        let width = tWidth + MenuLayout.leftPad + MenuLayout.rightPad

        self.init(frame: NSRect(x: 0, y: 0, width: width, height: MenuLayout.rowHeight))
        addSubview(makeField(text: text, font: font, color: color,
                             x: MenuLayout.leftPad, width: tWidth, alignment: .left))
    }

    override init(frame: NSRect) { super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError() }
}

final class MenuUsageRowView: NSView {
    override var allowsVibrancy: Bool { false }

    struct FieldTooltips: Equatable {
        let tokens: [MenuTooltipRow]
        let count: [MenuTooltipRow]
        let cost: [MenuTooltipRow]
    }

    struct ColumnWidths {
        let labelWidth: CGFloat
        let tokenWidth: CGFloat
        let countWidth: CGFloat
        let costWidth: CGFloat
        var contentWidth: CGFloat

        static func calculate(labels: [String], usages: [DailyUsage], font: NSFont) -> ColumnWidths {
            let spaceWidth = textWidth(" ", font: font)
            let safe = MenuLayout.safeMargin

            let labelWidth = (labels.map { textWidth($0, font: font) }.max() ?? 0) + safe
            let tokenWidth = (usages.map { textWidth(humanizeTokens($0.tokens) + " Tok", font: font) }.max() ?? 0) + safe
            let countWidth = (usages.map { textWidth(humanizeCount($0.messageCount) + "次", font: font) }.max() ?? 0) + safe
            let costWidth  = (usages.map { textWidth($0.displayCost, font: font) }.max() ?? 0) + safe

            let contentWidth = labelWidth
                + spaceWidth * 2
                + tokenWidth
                + spaceWidth * 2
                + countWidth
                + spaceWidth * 2
                + costWidth

            return ColumnWidths(
                labelWidth: labelWidth,
                tokenWidth: tokenWidth,
                countWidth: countWidth,
                costWidth: costWidth,
                contentWidth: contentWidth
            )
        }
    }

    convenience init(label: String, tokens: String, count: String, cost: String,
                     font: NSFont, color: NSColor, columns: ColumnWidths,
                     tooltips: FieldTooltips? = nil) {
        let spaceWidth = textWidth(" ", font: font)
        let labelTokenGap = spaceWidth * 2
        let tokenCountGap = spaceWidth * 2

        let contentRight = MenuLayout.leftPad + columns.contentWidth
        let rowWidth = contentRight + MenuLayout.rightPad

        self.init(frame: NSRect(x: 0, y: 0, width: rowWidth, height: MenuLayout.rowHeight))

        let labelX = MenuLayout.leftPad
        let labelField = makeField(text: label, font: font, color: color,
                                   x: labelX, width: columns.labelWidth, alignment: .left)
        labelField.identifier = NSUserInterfaceItemIdentifier("usage.label")
        addSubview(labelField)

        let tokenX = labelX + columns.labelWidth + labelTokenGap
        let tokenField = makeField(text: tokens + " Tok", font: font, color: color,
                                   x: tokenX, width: columns.tokenWidth, alignment: .right,
                                   tooltipRows: tooltips?.tokens)
        tokenField.identifier = NSUserInterfaceItemIdentifier("usage.tokens")
        addSubview(tokenField)

        let countX = tokenX + columns.tokenWidth + tokenCountGap
        let countField = makeField(text: count + "次", font: font, color: color,
                                   x: countX, width: columns.countWidth, alignment: .right,
                                   tooltipRows: tooltips?.count)
        countField.identifier = NSUserInterfaceItemIdentifier("usage.count")
        addSubview(countField)

        let costX = contentRight - columns.costWidth
        let costField = makeField(text: cost, font: font, color: color,
                                  x: costX, width: columns.costWidth, alignment: .right,
                                  tooltipRows: tooltips?.cost)
        costField.identifier = NSUserInterfaceItemIdentifier("usage.cost")
        addSubview(costField)
    }

    override init(frame: NSRect) { super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError() }

    private static func humanizeTokens(_ count: Int) -> String {
        if count < 1000 { return "\(count)" }
        if count < 1_000_000 { return String(format: "%.1fk", Double(count) / 1000.0) }
        if count < 100_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000.0) }
        if count < 1_000_000_000 { return String(format: "%.0fM", Double(count) / 1_000_000.0) }
        return String(format: "%.2fB", Double(count) / 1_000_000_000.0)
    }

    private static func humanizeCount(_ count: Int) -> String {
        if count < 10_000 { return "\(count)" }
        return String(format: "%.1fk", Double(count) / 1000.0)
    }

}

final class MenuQuotaRowView: NSView {
    override var allowsVibrancy: Bool { false }

    struct Columns {
        let label, remaining, countdown, timeShare, gap, content: CGFloat

        init(lines: [MenuQuotaLine], font: NSFont, minimum: CGFloat) {
            // Include the text cell's insets as well as the glyph advances.
            func width(_ get: (MenuQuotaLine) -> String) -> CGFloat {
                (lines.map { textWidth(get($0), font: font) }.max() ?? 0) + 5
            }
            label = width { $0.label }; remaining = width { $0.remaining }
            countdown = width { $0.countdown }; timeShare = width { $0.timeShare }
            gap = textWidth("  ", font: font)
            content = max(minimum, label + remaining + countdown + timeShare + 2 * gap)
        }
    }

    convenience init(line: MenuQuotaLine, columns c: Columns, font: NSFont) {
        let left = MenuLayout.leftPad, right = left + c.content
        self.init(frame: NSRect(x: 0, y: 0, width: right + MenuLayout.rightPad, height: MenuLayout.rowHeight))
        let fields: [(String, String, CGFloat, CGFloat, NSTextAlignment)] = [
            ("label", line.label, left, c.label, .left),
            ("remaining", line.remaining, left + c.label, c.remaining, .right),
            ("countdown", line.countdown, right - c.timeShare - c.gap - c.countdown, c.countdown, .right),
            ("time", line.timeShare, right - c.timeShare, c.timeShare, .right)
        ]
        for (id, text, x, width, alignment) in fields {
            let field = makeField(text: text, font: font, color: line.color.nsColor, x: x, width: width, alignment: alignment)
            field.identifier = NSUserInterfaceItemIdentifier("quota." + id)
            addSubview(field)
        }
    }

    override init(frame: NSRect) { super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError() }
}

final class MenuPaddingView: NSView {
    override var allowsVibrancy: Bool { false }

    convenience init(height: CGFloat) {
        self.init(frame: NSRect(x: 0, y: 0, width: 200, height: height))
    }

    override init(frame: NSRect) { super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError() }
}
