import AppKit
import XCTest
@testable import TokenMeter

@MainActor
final class QuotaMenuAcceptanceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_620_800)
    private var codex: CodexQuota {
        .init(planType: "pro", model: "gpt-6.2-astra", windows: [
            .init(sourceSlot: "weekly", usedPercent: 100, windowMinutes: 10080, resetsAt: now.addingTimeInterval(3*86400+7200))
        ])
    }
    private var google: [AntigravityQuotaGroup] {
        ["Gemini Models", "Claude and GPT models"].enumerated().map { i, name in
            .init(name: name, windows: [
                .init(label: "5H", fraction: i == 0 ? 0.97 : 0.929, reset: now.addingTimeInterval(9300)),
                .init(label: "7D", fraction: i == 0 ? 0.985 : 0.964, reset: now.addingTimeInterval(580500))
            ])
        }
    }
    private func data(_ name: String?, _ count: Int) -> UsageSummary {
        let day = DailyUsage(date: DateFormatter.yyyyMMdd.string(from: now), tokens: count*123,
                             costCNY: Double(count), messageCount: count)
        return .init(byDay: [day], weekTotal: day, monthTotal: day, allTimeTotal: day,
                     familyDays: name.map { [$0: [day]] })
    }

    func testSubscriptionMatrixAndSharedGeometry() throws {
        for hasCodex in [false, true] {
            for hasGoogle in [false, true] {
                for hasUsage in [true, false] {
                    let menu = MenuBuilder().build(claudeUsage: nil, codexUsage: hasUsage ? data(nil, 2) : nil, openCodeUsage: nil,
                            codexQuota: hasCodex ? codex : nil, antigravityQuota: hasGoogle ? google : [], now: now)
                    let views = menu.items.compactMap(\.view)
                    let headers = views.compactMap { ($0 as? MenuTextRowView)?.subviews.first as? NSTextField }.map(\.stringValue)
                    XCTAssertEqual(headers.contains(where: { $0.contains("Codex 额度") }), hasCodex)
                    XCTAssertEqual(headers.filter { $0.contains("Antigravity 额度") }.count, hasGoogle ? 2 : 0)
                    let rows = views.compactMap { $0 as? MenuQuotaRowView }
                    XCTAssertEqual(rows.count, (hasCodex ? 1 : 0) + (hasGoogle ? 4 : 0))
                    let local = views.compactMap { $0 as? MenuUsageRowView }
                    XCTAssertEqual(!local.isEmpty, hasUsage)
                    let geometry = rows.first?.subviews.map(\.frame)
                    for row in rows {
                        let fields = row.subviews.compactMap { $0 as? NSTextField }
                        XCTAssertEqual(fields.map(\.frame), geometry)
                        XCTAssertEqual(fields.map { $0.identifier?.rawValue }, ["quota.label","quota.remaining","quota.countdown","quota.time"])
                        XCTAssertTrue(fields[1].stringValue.hasSuffix("%"))
                        XCTAssertTrue(fields[2].stringValue.hasSuffix("后重置"))
                        XCTAssertTrue(fields[3].stringValue.hasSuffix("%)"))
                        for field in fields { XCTAssertGreaterThanOrEqual(field.frame.width, field.cell!.cellSize.width - 1) }
                        if let localRow = local.first { XCTAssertEqual(row.frame.width, localRow.frame.width) }
                    }
                }
            }
        }
        let noReset = AntigravityQuotaGroup(name: "Gemini Models", windows: [
            .init(label: "7D", fraction: 0.5, reset: nil), .init(label: "5H", fraction: 0.99, reset: now)])
        let rows = MenuQuotaSection.sections(codex: nil, google: [noReset], now: now).flatMap(\.rows)
        XCTAssertEqual(rows.map(\.remaining), ["50%"])
        XCTAssertEqual(rows.map(\.countdown), ["—"])
    }

    func testQoderBreakdownAppearsOnceAlongsideExistingUsage() throws {
        let menu = MenuBuilder().build(claudeUsage: nil, codexUsage: data(nil, 2), openCodeUsage: nil,
                                       qoderUsage: data("Qoder", 3), codexQuota: nil, now: now)
        let rows = menu.items.compactMap { $0.view as? MenuUsageRowView }
        XCTAssertEqual(rows.count, 4)
        for row in rows {
            let fields = row.subviews.compactMap { $0 as? MenuTooltipTextField }
            XCTAssertEqual(fields.count, 3)
            for field in fields {
                XCTAssertEqual(field.tooltipRows.map(\.name), ["Codex", "Qoder", "合计"])
            }
            XCTAssertEqual(fields.first { $0.stringValue == "5次" }?.tooltipRows.map(\.value), ["2次", "3次", "5次"])
        }
    }

    func testModelFamiliesCombineAcrossClientsWithoutDoubleCounting() throws {
        let ag = data("Gemini", 5), claude = data("Claude", 3), moreClaude = data("Claude", 1)
        var combined = ag
        combined.familyDays?["Claude"] = moreClaude.byDay
        combined = UsageSummary(byDay: ag.byDay + moreClaude.byDay, weekTotal: ag.weekTotal, monthTotal: ag.monthTotal,
                                allTimeTotal: ag.allTimeTotal, familyDays: combined.familyDays)
        let menu = MenuBuilder().build(claudeUsage: claude, codexUsage: data(nil, 2), openCodeUsage: nil,
                                      antigravityUsage: combined, codexQuota: nil, now: now)
        for row in menu.items.compactMap({ $0.view as? MenuUsageRowView }) {
            let fields = row.subviews.compactMap { $0 as? MenuTooltipTextField }
            XCTAssertEqual(fields.count, 3)
            for f in fields { XCTAssertEqual(f.tooltipRows.map(\.name), ["Codex","Gemini","Claude","合计"]) }
            XCTAssertEqual(fields[1].tooltipRows.map(\.value), ["2次","5次","4次","11次"])
            XCTAssertEqual(fields[2].tooltipRows.map(\.value), ["¥2.00","¥5.00","¥4.00","¥11.00"])
        }
        XCTAssertEqual(UsageFamilyRollup.label(model: "google/gemini-4-neon-high", source: .opencode), "Gemini")
        XCTAssertEqual(UsageFamilyRollup.label(model: "Claude Opus 5.5 (High)", source: .antigravity), "Claude")
        XCTAssertEqual(UsageFamilyRollup.label(model: "qwen4-max", source: .claude), "Claude Code")
        XCTAssertEqual(UsageFamilyRollup.label(model: "unmapped", source: .antigravity), "其他模型")
    }

    // Optional visual acceptance artifact assembled from the production row and tooltip views.
    func testRenderAcceptanceFixtureWhenRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["TOKENMETER_ACCEPTANCE_PNG"] else { return }
        let liveQoder = ProcessInfo.processInfo.environment["TOKENMETER_ACCEPTANCE_LOCAL_QODER"] == "1"
        let menu: NSMenu
        if liveQoder {
            let snapshot = try XCTUnwrap(UsageSnapshotStore().load())
            let summary = try XCTUnwrap(snapshot.qoder)
            menu = MenuBuilder().build(claudeUsage: snapshot.claude, codexUsage: snapshot.codex,
                                       openCodeUsage: snapshot.openCode, antigravityUsage: snapshot.antigravity,
                                       qoderUsage: summary, codexQuota: nil)
            let usage = menu.items.compactMap { $0.view as? MenuUsageRowView }
            let daily = try XCTUnwrap(usage.first)
            let history = try XCTUnwrap(usage.last)
            for (row, expected) in [(daily, try XCTUnwrap(summary.today)), (history, summary.allTimeTotal)] {
                let fields = row.subviews.compactMap { $0 as? MenuTooltipTextField }
                XCTAssertEqual(fields.count, 3)
                for field in fields {
                    let parts = field.tooltipRows.filter { $0.name == "Qoder" }
                    XCTAssertEqual(parts.count, 1)
                    if field.identifier?.rawValue == "usage.cost" { XCTAssertEqual(parts.first?.value, expected.displayCost) }
                }
            }
        } else {
            menu = MenuBuilder().build(claudeUsage: data("Claude", 3), codexUsage: data(nil, 2), openCodeUsage: nil,
                                       antigravityUsage: data("Gemini", 5), codexQuota: codex,
                                       antigravityQuota: google, now: now)
        }
        let rows: [NSView] = menu.items.compactMap { item in
            let view = item.view
            item.view = nil // Release the menu's positioning constraints before mounting the fixture.
            return view
        }
        let width = (rows.map { $0.frame.width }.max() ?? 340) + 16
        let height = rows.reduce(CGFloat(0)) { $0 + $1.frame.height } + 16
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let canvas = NSView(frame: rect)
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor(white: 0.15, alpha: 1).cgColor
        window.contentView = canvas
        var y = height - 8
        var field: MenuTooltipTextField?
        for row in rows {
            y -= row.frame.height
            canvas.addSubview(row)
            row.translatesAutoresizingMaskIntoConstraints = true
            row.autoresizingMask = []
            row.setFrameOrigin(.init(x: 8, y: y))
            if field == nil {
                field = row.subviews.compactMap { $0 as? MenuTooltipTextField }.first {
                    !liveQoder || $0.identifier?.rawValue == "usage.cost"
                }
            }
        }
        let anchor = try XCTUnwrap(field)
        let tooltip = MenuSourceTooltipView(rows: anchor.tooltipRows)
        let anchorFrame = anchor.convert(anchor.bounds, to: canvas)
        tooltip.setFrameOrigin(.init(x: min(anchorFrame.minX, width - tooltip.frame.width - 10),
                                     y: max(4, anchorFrame.minY - tooltip.frame.height - 2)))
        canvas.addSubview(tooltip)
        canvas.layoutSubtreeIfNeeded(); canvas.displayIfNeeded()
        let bitmap = try XCTUnwrap(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
        canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    func testGoogleQuotaBeforeFirstChatAndNoGoogleClient() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let client = home.appendingPathComponent(".gemini/antigravity-cli")
        let reply = google
        let service = AntigravityQuotaService(home: home, executableURL: { URL(fileURLWithPath: "/test/agy") },
                                              read: { _ in .observed(reply) })
        let none = await service.refresh(.startup, now: now)
        XCTAssertTrue(none.isEmpty)
        try FileManager.default.createDirectory(at: client, withIntermediateDirectories: true)
        let windows = await service.refresh(.startup, now: now)
        XCTAssertEqual(windows, reply)
    }
}
