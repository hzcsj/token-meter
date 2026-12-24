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

    func testQoderFamiliesShareAllThreeTooltipsWithoutAddingToTotals() throws {
        let models = ["qwen4-max", "qwen3.8-max", "qwen3.8-flash", "glm-5.4", "glm-5.3", "glm-5.3-flash",
                      "deepseek-v4-pro", "deepseek-flash", "minimax-m4", "minimax-m3.1-flash", "step-5", "kimi-k3.1-pro",
                      "ling-3.2-air", "ling-3.1-flash"]
        let records = models.map {
            UsageRecord(messageId: $0, timestamp: now, model: $0,
                        tokens: .init(input: 8, output: 2, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 0),
                        costCNY: 1, source: .qoder)
        }
        let summary = try XCTUnwrap(UsageSummary.aggregate(records, now: now))
        let menu = MenuBuilder().build(claudeUsage: nil, codexUsage: data("GPT", 2), openCodeUsage: data("Qwen", 1),
                                       antigravityUsage: data("Gemini", 1), qoderUsage: summary, codexQuota: nil, now: now)
        let rows = menu.items.compactMap { $0.view as? MenuUsageRowView }
        XCTAssertEqual(rows.count, 4)
        for row in rows {
            let fields = row.subviews.compactMap { $0 as? MenuTooltipTextField }
            XCTAssertEqual(fields.count, 3)
            for field in fields {
                XCTAssertEqual(field.tooltipRows.map(\.name), [
                    "GPT", "Qwen", "Gemini", "GLM", "DeepSeek", "MiniMax", "Ling", "Kimi", "Step", "合计"
                ])
            }
            XCTAssertEqual(fields[0].tooltipRows.map(\.value),
                           [246, 153, 123, 30, 20, 20, 20, 10, 10, 632].map { "\($0) Tok" })
            let calls = [2, 4, 1, 3, 2, 2, 2, 1, 1, 18]
            XCTAssertEqual(fields[1].tooltipRows.map(\.value), calls.map { "\($0)次" })
            XCTAssertEqual(fields[2].tooltipRows.map(\.value), calls.map { "¥\($0).00" })
        }
    }

    func testQoderOnlyShowsActiveFamiliesForEachPeriod() throws {
        let today = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-21T06:00:00Z"))
        let records = [("Qwen/Qwen4-Max", 0), ("glm-5.4", 1), ("minimax-m4", 9), ("kimi-k3.1-pro", 35)].map { model, days in
            UsageRecord(messageId: model, timestamp: today.addingTimeInterval(-Double(days) * 86400), model: model,
                        tokens: .init(input: days + 1, output: 1, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 0),
                        costCNY: 1, source: .qoder)
        }
        let menu = MenuBuilder().build(claudeUsage: nil, codexUsage: nil, openCodeUsage: nil,
                                       qoderUsage: UsageSummary.aggregate(records, now: today), codexQuota: nil, now: today)
        let rows = menu.items.compactMap { $0.view as? MenuUsageRowView }
        let expected = [["Qwen"], ["GLM"], ["MiniMax"], ["Kimi"], ["GLM", "Qwen"],
                        ["MiniMax", "GLM", "Qwen"], ["Kimi", "MiniMax", "GLM", "Qwen"]]
        XCTAssertEqual(rows.count, expected.count)
        for (row, names) in zip(rows, expected) {
            let fields = row.subviews.compactMap { $0 as? MenuTooltipTextField }
            XCTAssertEqual(fields.count, 3)
            for field in fields { XCTAssertEqual(field.tooltipRows.map(\.name), names + ["合计"]) }
        }
    }

    func testModelFamiliesCombineAcrossClientsAndUnknownIdsStayLast() throws {
        let records = [("Gemini 4", 5), ("Claude Opus 5.5 (High)", 1), ("openai/gpt-6.3", 2)].map { model, tokens in
            UsageRecord(messageId: model, timestamp: now, model: model,
                        tokens: .init(input: tokens * 123, output: 0, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 0),
                        costCNY: Double(tokens), source: .antigravity)
        }
        let menu = MenuBuilder().build(claudeUsage: data("Claude", 3), codexUsage: data("GPT", 6),
                                       openCodeUsage: data("OpenCode", 20),
                                       antigravityUsage: UsageSummary.aggregate(records, now: now),
                                       qoderUsage: data("Qoder", 10), codexQuota: nil, now: now)
        let rows = menu.items.compactMap { $0.view as? MenuUsageRowView }
        XCTAssertEqual(rows.count, 4)
        for row in rows {
            let fields = row.subviews.compactMap { $0 as? MenuTooltipTextField }
            XCTAssertEqual(fields.count, 3)
            for field in fields {
                XCTAssertEqual(field.tooltipRows.map(\.name), ["GPT", "Gemini", "Claude", "Other", "合计"])
            }
            XCTAssertEqual(fields[1].tooltipRows.map(\.value), ["7次", "1次", "4次", "30次", "42次"])
            XCTAssertEqual(fields[2].tooltipRows.map(\.value), ["¥8.00", "¥5.00", "¥4.00", "¥30.00", "¥47.00"])
        }
    }

    func testFamilyLabelsUseModelIdOnly() {
        for (id, family) in [
            "google/gemini-4-neon-high": "Gemini", "Claude Opus 5.5 (High)": "Claude",
            "qwen4-max": "Qwen", "Qwen3.7-Max-DogFooding[1M]": "Qwen", "provider/GLM-5.4": "GLM",
            "openai/GPT-6.3-astra": "GPT", "codex-auto-review": "Other", "": "Other",
            "unknown": "Other", "stepwise": "Other", "foo/qwenish": "Other", "Claude Code": "Other"
        ] {
            XCTAssertEqual(UsageFamilyRollup.label(model: id), family, id)
        }
    }

    // Optional visual acceptance artifact assembled from the production row and tooltip views.
    func testRenderAcceptanceFixtureWhenRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["TOKENMETER_ACCEPTANCE_PNG"] else { return }
        let liveQoder = ProcessInfo.processInfo.environment["TOKENMETER_ACCEPTANCE_LOCAL_QODER"] == "1"
        let metric = ProcessInfo.processInfo.environment["TOKENMETER_ACCEPTANCE_FIELD"] ?? "cost"
        let history = ProcessInfo.processInfo.environment["TOKENMETER_ACCEPTANCE_HISTORY"] == "1"
        let menu: NSMenu
        if liveQoder {
            let snapshot = try XCTUnwrap(UsageSnapshotStore().load())
            let summary = try XCTUnwrap(snapshot.qoder)
            menu = MenuBuilder().build(claudeUsage: snapshot.claude, codexUsage: snapshot.codex,
                                       openCodeUsage: snapshot.openCode, antigravityUsage: snapshot.antigravity,
                                       qoderUsage: summary, codexQuota: nil)
            let usage = menu.items.compactMap { $0.view as? MenuUsageRowView }
            let sources = [snapshot.claude, snapshot.codex, snapshot.openCode, snapshot.antigravity, summary].compactMap { $0 }
            let families = try sources.map { try XCTUnwrap($0.familyDays) }
            XCTAssertTrue(families.allSatisfy { Set($0.keys).isSubset(of: UsageFamilyRollup.names) })
            let totals = try XCTUnwrap(MenuBuilder().mergeUsage(sources))
            let periods = Array(totals.byDay.prefix(7)) + [totals.weekTotal, totals.monthTotal, totals.allTimeTotal]
            XCTAssertEqual(usage.count, periods.count)
            for (row, period) in zip(usage, periods) {
                let fields = row.subviews.compactMap { $0 as? MenuTooltipTextField }
                XCTAssertEqual(fields.count, 3)
                var expected: [(String, DailyUsage)] = []
                for name in UsageFamilyRollup.names {
                    let days = families.flatMap { $0[name] ?? [] }
                    let group = UsageSummary.mergeDays(days, now: Date())
                    let candidates = group.byDay + [group.weekTotal, group.monthTotal, group.allTimeTotal]
                    if let value = candidates.first(where: { $0.date == period.date }), value.messageCount > 0 {
                        expected.append((name, value))
                    }
                }
                expected.sort { ($0.0 == "Other" ? -1 : $0.1.tokens) > ($1.0 == "Other" ? -1 : $1.1.tokens) }
                XCTAssertEqual(expected.reduce(0) { $0 + $1.1.tokens }, period.tokens)
                XCTAssertEqual(expected.reduce(0) { $0 + $1.1.messageCount }, period.messageCount)
                XCTAssertEqual(expected.reduce(0.0) { $0 + $1.1.costCNY }, period.costCNY, accuracy: 0.000001)
                for field in fields {
                    XCTAssertEqual(field.tooltipRows.map(\.name), expected.map { $0.0 } + ["合计"])
                    if field.identifier?.rawValue == "usage.cost" {
                        XCTAssertEqual(field.tooltipRows.map(\.value), expected.map { $0.1.displayCost } + [period.displayCost])
                    }
                }
            }
        } else {
            menu = MenuBuilder().build(claudeUsage: data("Claude", 3), codexUsage: data("GPT", 2), openCodeUsage: nil,
                                       antigravityUsage: data("Gemini", 5), codexQuota: codex,
                                       antigravityQuota: google, now: now)
        }
        let rows: [NSView] = menu.items.compactMap { item in
            let view = item.view
            item.view = nil // Release the menu's positioning constraints before mounting the fixture.
            return view
        }
        let width = (rows.map { $0.frame.width }.max() ?? 340) + 16
        // The local-only fixture omits the quota rows above usage. Reserve room for a
        // tall history tooltip so its frame cannot obscure the selected total.
        let rowsHeight = rows.reduce(CGFloat(0)) { $0 + $1.frame.height }
        var height = rowsHeight + 16
        if history, let row = rows.last(where: { $0 is MenuUsageRowView }),
           let field = row.subviews.compactMap({ $0 as? MenuTooltipTextField }).first {
            let tooltipHeight = MenuSourceTooltipView(rows: field.tooltipRows).frame.height
            height = max(height, tooltipHeight + row.frame.height + 22)
        }
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let canvas = NSView(frame: rect)
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor(white: 0.15, alpha: 1).cgColor
        window.contentView = canvas
        var y = rowsHeight + 8
        var field: MenuTooltipTextField?
        for row in rows {
            y -= row.frame.height
            canvas.addSubview(row)
            row.translatesAutoresizingMaskIntoConstraints = true
            row.autoresizingMask = []
            row.setFrameOrigin(.init(x: 8, y: y))
            if field == nil || (history && row is MenuUsageRowView) {
                field = row.subviews.compactMap { $0 as? MenuTooltipTextField }.first {
                    !liveQoder || $0.identifier?.rawValue == "usage.\(metric)"
                }
            }
        }
        let anchor = try XCTUnwrap(field)
        let tooltip = MenuSourceTooltipView(rows: anchor.tooltipRows)
        let anchorFrame = anchor.convert(anchor.bounds, to: canvas)
        let originY = history ? anchorFrame.maxY + 2 : anchorFrame.minY - tooltip.frame.height - 2
        tooltip.setFrameOrigin(.init(x: min(anchorFrame.minX, width - tooltip.frame.width - 10),
                                     y: min(height - tooltip.frame.height - 4, max(4, originY))))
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
