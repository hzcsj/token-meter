import AppKit
import CoreText
import XCTest
@testable import TokenMeter

final class TooltipFontMetricsTests: XCTestCase {
    func testLineMetricsContainDescendersAndCJKWithClearance() {
        let fonts = [
            NSFont.systemFont(ofSize: 11),
            NSFont.systemFont(ofSize: 11, weight: .semibold)
        ]
        let samples = [
            "Antigravity",
            "Claude Code",
            "Codex",
            "OpenCode",
            "gpjyq",
            "jgpy",
            "合计",
            "其他模型",
            "467次",
            "11.4k次",
            "152M Tok",
            "¥913.63",
            "待定价"
        ]

        for font in fonts {
            for text in samples {
                let metrics = MenuTooltipLineMetrics(text: text, font: font)
                let height = max(18, metrics.requiredHeight)
                let fieldBounds = NSRect(x: 0, y: 0, width: metrics.requiredWidth, height: height)

                for alignment in [NSTextAlignment.left, NSTextAlignment.right] {
                    let glyphRect = metrics.visualGlyphRect(in: fieldBounds, alignment: alignment)
                    XCTAssertGreaterThanOrEqual(
                        glyphRect.minX,
                        fieldBounds.minX + MenuTooltipLineMetrics.horizontalInset - 0.001,
                        "Left clearance failed for '\(text)' (\(alignment.rawValue))"
                    )
                    XCTAssertLessThanOrEqual(
                        glyphRect.maxX,
                        fieldBounds.maxX - MenuTooltipLineMetrics.horizontalInset + 0.001,
                        "Right clearance failed for '\(text)' (\(alignment.rawValue))"
                    )
                    XCTAssertGreaterThanOrEqual(
                        glyphRect.minY,
                        fieldBounds.minY + MenuTooltipLineMetrics.verticalInset - 0.001,
                        "Bottom descender clearance failed for '\(text)' (\(alignment.rawValue))"
                    )
                    XCTAssertLessThanOrEqual(
                        glyphRect.maxY,
                        fieldBounds.maxY - MenuTooltipLineMetrics.verticalInset + 0.001,
                        "Top ascender clearance failed for '\(text)' (\(alignment.rawValue))"
                    )
                }
            }
        }
    }

    func testAntigravityTrailingYDescendersAndCJKAreNotClippedAt1xAnd2x() throws {
        _ = NSApplication.shared

        let rowSets: [[MenuTooltipRow]] = [
            // Antigravity is the widest name here — previously clipped its trailing 'y'.
            [
                MenuTooltipRow(name: "Codex", value: "152M Tok"),
                MenuTooltipRow(name: "Antigravity", value: "55.9M Tok"),
                MenuTooltipRow(name: "合计", value: "208M Tok")
            ],
            // Descender-heavy Latin and CJK in both left and right columns.
            [
                MenuTooltipRow(name: "Claude Code", value: "152M Tok"),
                MenuTooltipRow(name: "Antigravity", value: "55.9M Tok"),
                MenuTooltipRow(name: "gpjyq", value: "467次"),
                MenuTooltipRow(name: "jgpy", value: "10.6k次"),
                MenuTooltipRow(name: "其他模型", value: "待定价"),
                MenuTooltipRow(name: "合计", value: "1.73B Tok")
            ],
            // Total row with descenders and CJK in semibold.
            [
                MenuTooltipRow(name: "Antigravity", value: "gpjyq"),
                MenuTooltipRow(name: "合计", value: "11.4k次")
            ]
        ]

        for scale in [1.0, 2.0] as [CGFloat] {
            for rows in rowSets {
                let tooltip = MenuSourceTooltipView(rows: rows)
                let bitmap = try renderBitmap(of: tooltip, scale: scale, background: .black)

                for (index, field) in (tooltip.nameFields + tooltip.valueFields).enumerated() {
                    let font = try XCTUnwrap(field.font)
                    let pixelRect = pixelRectForSubview(field, in: tooltip, scale: scale)
                    let rendered = try XCTUnwrap(
                        litPixelBounds(in: bitmap, rect: pixelRect, threshold: 0.05),
                        "Expected lit pixels for '\(field.stringValue)' at \(Int(scale))x"
                    )

                    // No rendered glyph pixel may touch any edge of its field frame.
                    XCTAssertGreaterThan(
                        rendered.minX,
                        pixelRect.minX,
                        "Left edge clipped for '\(field.stringValue)' row \(index) at \(Int(scale))x"
                    )
                    XCTAssertLessThan(
                        rendered.maxX,
                        pixelRect.maxX,
                        "Right edge clipped for '\(field.stringValue)' row \(index) at \(Int(scale))x"
                    )
                    XCTAssertGreaterThan(
                        rendered.minY,
                        pixelRect.minY,
                        "Top edge clipped for '\(field.stringValue)' row \(index) at \(Int(scale))x"
                    )
                    XCTAssertLessThan(
                        rendered.maxY,
                        pixelRect.maxY,
                        "Bottom descender edge clipped for '\(field.stringValue)' row \(index) at \(Int(scale))x"
                    )

                    // Compare rendered bounding box against an unclipped generous canvas.
                    let reference = try renderUnclippedReferenceBounds(
                        text: field.stringValue,
                        font: font,
                        color: field.textColor ?? .labelColor,
                        alignment: field.alignment,
                        scale: scale
                    )
                    XCTAssertEqual(
                        rendered.width,
                        reference.width,
                        "Horizontal pixel width mismatch for '\(field.stringValue)' at \(Int(scale))x"
                    )
                    XCTAssertEqual(
                        rendered.height,
                        reference.height,
                        "Vertical pixel height mismatch for '\(field.stringValue)' at \(Int(scale))x"
                    )
                }
            }
        }
    }

    func testGlyphsRenderRightSideUpNotFlipped() throws {
        _ = NSApplication.shared

        // "T" has its wide crossbar at the top and a single vertical stem below.
        // If CoreText draws upside down in a flipped NSTextField, the bottom half
        // would have more lit pixels than the top half.
        let tooltip = MenuSourceTooltipView(rows: [
            MenuTooltipRow(name: "TTTT", value: "TTTT"),
            MenuTooltipRow(name: "合计", value: "7777")
        ])
        let bitmap = try renderBitmap(of: tooltip, scale: 2, background: .black)

        for field in [tooltip.nameFields[0], tooltip.valueFields[0]] {
            let pixelRect = pixelRectForSubview(field, in: tooltip, scale: 2)
            let bounds = try XCTUnwrap(litPixelBounds(in: bitmap, rect: pixelRect, threshold: 0.2))
            let midY = (bounds.minY + bounds.maxY) / 2
            let topLit = countLitPixels(
                in: bitmap,
                xRange: bounds.minX...bounds.maxX,
                yRange: bounds.minY...midY,
                threshold: 0.2
            )
            let bottomLit = countLitPixels(
                in: bitmap,
                xRange: bounds.minX...bounds.maxX,
                yRange: (midY + 1)...bounds.maxY,
                threshold: 0.2
            )
            XCTAssertGreaterThan(
                topLit,
                bottomLit,
                "Expected 'TTTT' top half (\(topLit)px) > bottom half (\(bottomLit)px) for \(field.alignment.rawValue)"
            )
        }
    }

    func testRenderedValuesPreserveExactRightAlignmentAt1xAnd2x() throws {
        _ = NSApplication.shared

        let names = ["Claude Code", "Codex", "OpenCode", "Antigravity", "合计"]
        let valueSets = [
            ["152M Tok", "1.52B Tok", "55.9M Tok", "8.4k Tok", "1.73B Tok"],
            ["467次", "10.6k次", "335次", "92次", "11.4k次"],
            ["¥1.23", "¥912.40", "Free", "¥45.60", "¥959.23"],
            ["Antigravity", "gpjyq", "467次", "jgpy", "待定价"]
        ]

        for scale in [1.0, 2.0] as [CGFloat] {
            for values in valueSets {
                let rows = zip(names, values).map { MenuTooltipRow(name: $0.0, value: $0.1) }
                let tooltip = MenuSourceTooltipView(rows: rows)
                let bitmap = try renderBitmap(of: tooltip, scale: scale, background: .black)

                let edges = try tooltip.valueFields.map { field -> Int in
                    let pixelRect = pixelRectForSubview(field, in: tooltip, scale: scale)
                    let bounds = try XCTUnwrap(
                        litPixelBounds(in: bitmap, rect: pixelRect, threshold: 0.55),
                        "No rendered pixels for '\(field.stringValue)' at \(Int(scale))x"
                    )
                    return bounds.maxX
                }
                XCTAssertEqual(
                    Set(edges).count,
                    1,
                    "Right edges misaligned at \(Int(scale))x for \(values): \(edges)"
                )
            }
        }
    }

    func testLeftAndRightColumnsShareRenderedBaseline() throws {
        _ = NSApplication.shared

        let tooltip = MenuSourceTooltipView(rows: [
            MenuTooltipRow(name: "Codex", value: "152M Tok"),
            MenuTooltipRow(name: "Claude", value: "Free"),
            MenuTooltipRow(name: "合计", value: "208M Tok")
        ])
        let bitmap = try renderBitmap(of: tooltip, scale: 2, background: .black)

        for rowIndex in 0..<2 {
            let nameField = tooltip.nameFields[rowIndex]
            let valueField = tooltip.valueFields[rowIndex]
            XCTAssertEqual(nameField.frame.minY, valueField.frame.minY, accuracy: 0.001)
            XCTAssertEqual(nameField.frame.height, valueField.frame.height, accuracy: 0.001)

            let nameBounds = try XCTUnwrap(
                litPixelBounds(
                    in: bitmap,
                    rect: pixelRectForSubview(nameField, in: tooltip, scale: 2),
                    threshold: 0.2
                )
            )
            let valueBounds = try XCTUnwrap(
                litPixelBounds(
                    in: bitmap,
                    rect: pixelRectForSubview(valueField, in: tooltip, scale: 2),
                    threshold: 0.2
                )
            )
            XCTAssertLessThanOrEqual(
                abs(nameBounds.maxY - valueBounds.maxY),
                1,
                "Row \(rowIndex) baselines diverged: name maxY=\(nameBounds.maxY), value maxY=\(valueBounds.maxY)"
            )
        }
    }

    func testSeparatorClearanceAndSingleRowLayout() throws {
        _ = NSApplication.shared

        let multiRow = MenuSourceTooltipView(rows: [
            MenuTooltipRow(name: "Antigravity", value: "55.9M Tok"),
            MenuTooltipRow(name: "gpjyq", value: "467次"),
            MenuTooltipRow(name: "合计", value: "11.4k次")
        ])
        let separator = try XCTUnwrap(multiRow.separatorView)
        let aboveRow = multiRow.nameFields[1]
        let totalRow = multiRow.nameFields[2]

        XCTAssertGreaterThan(aboveRow.frame.minY, separator.frame.maxY)
        XCTAssertLessThan(totalRow.frame.maxY, separator.frame.minY)
        XCTAssertNil(multiRow.hitTest(NSPoint(x: 10, y: 10)))

        // Confirm rendered glyph pixels stay clear of the separator at 2x.
        let bitmap = try renderBitmap(of: multiRow, scale: 2, background: .black)
        let sepRect = pixelRectForSubview(separator, in: multiRow, scale: 2)
        let aboveGlyphs = try XCTUnwrap(
            litPixelBounds(in: bitmap, rect: pixelRectForSubview(aboveRow, in: multiRow, scale: 2), threshold: 0.05)
        )
        let totalGlyphs = try XCTUnwrap(
            litPixelBounds(in: bitmap, rect: pixelRectForSubview(totalRow, in: multiRow, scale: 2), threshold: 0.05)
        )
        XCTAssertLessThan(aboveGlyphs.maxY, sepRect.minY)
        XCTAssertGreaterThan(totalGlyphs.minY, sepRect.maxY)

        // Single-row tooltip omits the separator and keeps valid geometry.
        let singleRow = MenuSourceTooltipView(rows: [
            MenuTooltipRow(name: "Antigravity", value: "467次")
        ])
        XCTAssertNil(singleRow.separatorView)
        XCTAssertEqual(singleRow.nameFields.count, 1)
        XCTAssertEqual(singleRow.valueFields.count, 1)
        XCTAssertTrue(singleRow.bounds.contains(singleRow.nameFields[0].frame))
        XCTAssertTrue(singleRow.bounds.contains(singleRow.valueFields[0].frame))
    }

    // MARK: - Helpers

    private struct PixelBounds {
        let minX: Int
        let maxX: Int
        let minY: Int
        let maxY: Int

        var width: Int { maxX - minX + 1 }
        var height: Int { maxY - minY + 1 }
    }

    private func renderBitmap(
        of view: NSView,
        scale: CGFloat,
        background: NSColor
    ) throws -> NSBitmapImageRep {
        view.appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        view.wantsLayer = true
        view.layer?.backgroundColor = background.cgColor

        let window = NSWindow(
            contentRect: view.bounds,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.displayIfNeeded()

        let pixelsWide = Int(ceil(view.bounds.width * scale))
        let pixelsHigh = Int(ceil(view.bounds.height * scale))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        bitmap.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private func renderUnclippedReferenceBounds(
        text: String,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment,
        scale: CGFloat
    ) throws -> PixelBounds {
        let metrics = MenuTooltipLineMetrics(text: text, font: font, color: color)
        let canvas = NSView(frame: NSRect(
            x: 0,
            y: 0,
            width: metrics.requiredWidth + 40,
            height: max(18, metrics.requiredHeight) + 24
        ))
        let field = MenuTooltipLineField(labelWithString: text)
        field.font = font
        field.textColor = color
        field.alignment = alignment
        field.frame = canvas.bounds
        field.lineBreakMode = .byClipping
        canvas.addSubview(field)

        let bitmap = try renderBitmap(of: canvas, scale: scale, background: .black)
        let fullRect = PixelBounds(
            minX: 0,
            maxX: bitmap.pixelsWide - 1,
            minY: 0,
            maxY: bitmap.pixelsHigh - 1
        )
        return try XCTUnwrap(
            litPixelBounds(in: bitmap, rect: fullRect, threshold: 0.05),
            "No reference pixels rendered for '\(text)'"
        )
    }

    private func pixelRectForSubview(
        _ subview: NSView,
        in container: NSView,
        scale: CGFloat
    ) -> PixelBounds {
        let widthPx = Int(ceil(container.bounds.width * scale))
        let heightPx = Int(ceil(container.bounds.height * scale))
        let minX = max(0, Int(floor(subview.frame.minX * scale)))
        let maxX = min(widthPx - 1, Int(ceil(subview.frame.maxX * scale)) - 1)
        let minY = max(0, Int(floor((container.bounds.maxY - subview.frame.maxY) * scale)))
        let maxY = min(heightPx - 1, Int(ceil((container.bounds.maxY - subview.frame.minY) * scale)) - 1)
        return PixelBounds(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
    }

    private func litPixelBounds(
        in bitmap: NSBitmapImageRep,
        rect: PixelBounds,
        threshold: CGFloat
    ) -> PixelBounds? {
        guard rect.minX <= rect.maxX, rect.minY <= rect.maxY else { return nil }
        var minX = bitmap.pixelsWide
        var maxX = -1
        var minY = bitmap.pixelsHigh
        var maxY = -1
        for y in rect.minY...rect.maxY {
            for x in rect.minX...rect.maxX {
                if pixelLuminance(in: bitmap, x: x, y: y) > threshold {
                    minX = min(minX, x)
                    maxX = max(maxX, x)
                    minY = min(minY, y)
                    maxY = max(maxY, y)
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return PixelBounds(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
    }

    private func countLitPixels(
        in bitmap: NSBitmapImageRep,
        xRange: ClosedRange<Int>,
        yRange: ClosedRange<Int>,
        threshold: CGFloat
    ) -> Int {
        var count = 0
        for y in yRange {
            for x in xRange where pixelLuminance(in: bitmap, x: x, y: y) > threshold {
                count += 1
            }
        }
        return count
    }

    private func pixelLuminance(in bitmap: NSBitmapImageRep, x: Int, y: Int) -> CGFloat {
        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return 0 }
        return color.redComponent * 0.2126
            + color.greenComponent * 0.7152
            + color.blueComponent * 0.0722
    }
}
