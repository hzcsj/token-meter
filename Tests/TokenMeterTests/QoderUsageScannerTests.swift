import Foundation
import SQLite3
import XCTest
@testable import TokenMeter

final class QoderUsageScannerTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var projects: URL { root.appendingPathComponent("projects") }
    private var cache: URL { root.appendingPathComponent("cache") }
    private var scanner: QoderUsageScanner {
        QoderUsageScanner(projectsDir: projects, cacheDirectory: cache, index: .init(cacheDirectory: cache, read: { _ in [] }))
    }
    private let now = ISO8601DateFormatter().date(from: "2026-12-22T00:00:00Z")!

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    @discardableResult
    private func write(_ path: String, _ lines: [String]) throws -> URL {
        let file = projects.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    private func reply(_ request: String, _ model: String = "auto", input: Int = 100, output: Int = 20,
                       read: Int = 75, date: String = "2026-12-21T16:00:00.123Z") -> String {
        """
        {"type":"assistant","sessionId":"one","timestamp":"\(date)","message":{"model":"\(model)","id":"same",\
        "usage":{"request_id":"\(request)","input_tokens":\(input),"output_tokens":\(output),"cache_read_input_tokens":\(read)}}}
        """
    }

    func testNamedTurnsAndToolContinuationsExcludeRoutingTiers() throws {
        try write("p/s.jsonl", [
            reply("unknown"), reply("unknown-family", "other_latest"),
            #"{"type":"runtime-config","model":"qmodel_latest","timestamp":123}"#,
            reply("legacy"), reply("route", "ultimate"),
            #"{"type":"user","businessModelKey":"qmodel_38max"}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result"}]}}"#,
            reply("next"),
            #"{"type":"user","businessIdentity":{"model_key":"gfmodel"}}"#,
            reply("third"),
            #"{"type":"user","businessModelKey":"auto"}"#,
            reply("auto", "qmodel_latest"),
            #"{"type":"runtime-config","model":"fast"}"#,
            reply("fast"),
            #"{"type":"runtime-config","model":"efficient"}"#,
            reply("efficient", "qfmodel"),
            #"{"type":"runtime-config","model":"ultimate"}"#,
            reply("ultimate"),
            #"{"type":"runtime-config","model":"qfmodel"}"#,
            reply("fourth", "qfmodel")
        ])
        let records = scanner.scanRecords()
        XCTAssertEqual(records.map(\.model), ["qwen4-max", "qwen3.8-max", "glm-5.3-flash", "qwen3.8-flash"])
        XCTAssertTrue(records.allSatisfy { $0.source == .qoder && $0.costCNY > 0 && $0.unpriced == nil })
        XCTAssertEqual(records.first?.tokens, .init(input: 25, output: 20, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 75))
        let summary = try XCTUnwrap(scanner.scan(now: now))
        XCTAssertEqual(summary.byDay.first?.date, "2026-12-22")
        XCTAssertEqual(summary.allTimeTotal.tokens, 480)
        XCTAssertEqual(summary.familyDays?.keys.sorted(), ["GLM", "Qwen"])
        XCTAssertEqual(summary.familyDays?["Qwen"]?.first?.tokens, 360)
        XCTAssertEqual(summary.familyDays?["Qwen"]?.first?.messageCount, 3)
        XCTAssertEqual(summary.familyDays?["GLM"]?.first?.tokens, 120)
        XCTAssertEqual(summary.familyDays?["GLM"]?.first?.costCNY, records[2].costCNY)
    }

    func testBackfillRescanAndAppendDeduplicateMainAndSubagentRequests() throws {
        let reader = scanner
        XCTAssertNil(reader.scan())
        let old = reply("old", "jmodel", date: "2026-01-01T00:00:00Z")
        let file = try write("p/one.jsonl", [old, old, reply("new", "jmodel")])
        try write("p/one/subagents/a.jsonl", [old, reply("child", "qfmodel")])
        try write("p/one/transcript/export.jsonl", [reply("copy", "gmodel")])
        let outside = try write("p/one/extra.jsonl", [reply("outside", "gmodel")])
        try FileManager.default.createSymbolicLink(at: projects.appendingPathComponent("p/link.jsonl"),
                                                   withDestinationURL: outside)
        let first = try XCTUnwrap(reader.scan(now: now))
        XCTAssertEqual(first.allTimeTotal.tokens, 360)
        XCTAssertEqual(first.weekTotal.tokens, 240)
        XCTAssertEqual(first.monthTotal.messageCount, 2)
        XCTAssertEqual(reader.scan(now: now), first)
        XCTAssertEqual(scanner.scan(now: now), first)

        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((old + "\n" + reply("four", "gmodel") + "\n{").utf8))
        let next = try XCTUnwrap(reader.scan(now: now))
        XCTAssertEqual(next.allTimeTotal.tokens, 480)
        XCTAssertEqual(next.allTimeTotal.messageCount, 4)
        XCTAssertEqual(scanner.scan(now: now), next)
        try write("p/one.jsonl", [old])
        XCTAssertEqual(reader.scan(now: now)?.allTimeTotal.tokens, 240)
    }

    func testReadFailurePreservesHistoryAndRetriesWhenAccessReturns() throws {
        let file = try write("p/s.jsonl", [reply("first", "jmodel")])
        let previous = try XCTUnwrap(scanner.scan(now: now))
        try write("p/s.jsonl", [reply("first", "jmodel"), reply("second", "jmodel")])
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        try XCTSkipIf(manager.isReadableFile(atPath: file.path), "Test runner can read mode 000 files")
        XCTAssertEqual(scanner.scan(now: now), previous)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(scanner.scan(now: now)?.allTimeTotal.messageCount, 2)
    }

    func testIndexUsesOnlyMatchingNamedQoderRequestsWithConsistentSplitTotals() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        // A read-only CTE feeds the exact production query without creating a database fixture.
        let sql = """
            WITH session_model_usage(client_type, session_id, request_id, gmt_create, model_id, model,
                   input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, total_tokens) AS (VALUES
              ('Qoder','s','ok','2026-12-21T16:00:00.123Z','jmodel','jmodel',25,20,70,5,120),
              ('Qoder','s','fallback','2026-12-21T16:00:00Z',NULL,'qfmodel',10,1,NULL,NULL,11),
              ('Qoder','s','route','2026-12-21T16:00:00Z','jmodel','auto',25,20,70,5,120),
              ('Qoder','s','route2','2026-12-21T16:00:00Z','fast','jmodel',25,20,70,5,120),
              ('Qoder','s','invalid','2026-12-21T16:00:00Z','jmodel','jmodel',25,20,70,5,110),
              ('Qoder','s','negative','2026-12-21T16:00:00Z','jmodel','jmodel',25,20,70,-5,110),
              ('Qoder','s','bad-time','?','jmodel','jmodel',25,20,70,5,120),
              ('Qoder','other','unrelated','2026-12-21T16:00:00Z','jmodel','jmodel',25,20,70,5,120),
              ('Codex','s','foreign','2026-12-21T16:00:00Z','jmodel','jmodel',25,20,70,5,120)
            )
            \(QoderUsageIndex.query)
            """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        XCTAssertNotEqual(sqlite3_stmt_readonly(stmt), 0)
        let rows = QoderUsageIndex.decode(from: stmt, sessions: ["s"])
        XCTAssertEqual(rows.map(\.selection).sorted(), ["jmodel", "qfmodel"])
        let first = try XCTUnwrap(rows.first { $0.selection == "jmodel" })
        XCTAssertEqual(first.tokens, .init(input: 25, output: 20, cacheWrite5m: 5, cacheWrite1h: 0, cacheRead: 70))
        XCTAssertEqual(first.tokens.total, 120)
    }

    func testIndexDeduplicatesAcrossRefreshRestartAndRestoredPermissions() throws {
        func indexed(_ request: String) -> QoderUsageIndex.Row {
            .init(sessionHash: QoderUsageIndex.fingerprint("blocked"),
                  requestHash: QoderUsageIndex.fingerprint("request:" + request), timestamp: now,
                  selection: "jmodel", tokens: .init(input: 25, output: 20, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 75))
        }
        let file = try write("p/blocked.jsonl", [reply("recovered", "gmodel")])
        try write("p/visible.jsonl", [reply("shared", "qfmodel")])
        try write("p/empty.jsonl", ["{}"])
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        try XCTSkipIf(manager.isReadableFile(atPath: file.path), "Test runner can read mode 000 files")
        var source = [indexed("shared"), indexed("one"), indexed("one")]
        func reader() -> QoderUsageScanner {
            let index = QoderUsageIndex(cacheDirectory: cache) { sessions in
                XCTAssertEqual(sessions, ["blocked"])
                return source
            }
            return QoderUsageScanner(projectsDir: projects, cacheDirectory: cache, index: index)
        }
        let initial = reader()
        XCTAssertEqual(initial.scan(now: now)?.allTimeTotal.tokens, 240)
        XCTAssertEqual(initial.scan(now: now)?.allTimeTotal.messageCount, 2)
        source = [indexed("two")] // Older rows aged out of the index.
        let restarted = reader()
        let total = try XCTUnwrap(restarted.scan(now: now)?.allTimeTotal)
        XCTAssertEqual(total.tokens, 360)
        source = []
        XCTAssertEqual(reader().scan(now: now)?.allTimeTotal, total)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let restored = restarted.scanRecords(now: now.addingTimeInterval(901))
        XCTAssertEqual(restored.map(\.model).sorted(), ["glm-5.3", "qwen3.8-flash"])
        XCTAssertEqual(reader().scan(now: now)?.allTimeTotal.tokens, 240)
    }

    func testMissingUsageAndMalformedRowsDoNotShadowLaterRequests() throws {
        try write("p/missing.jsonl", [
            #"{"type":"assistant","message":{"id":"same","model":"gmodel"}}"#,
            "bad json", reply("zero", "gmodel", input: 0, output: 0, read: 0),
            reply("negative", "gmodel", output: -1), reply("oversized-cache", "gmodel", read: 101),
            reply("bad-time", "gmodel", date: "yesterday")
        ])
        XCTAssertNil(scanner.scan())
        try write("p/one.jsonl", [reply("", "gmodel"), reply("", "gmodel"), reply("zero", "gmodel")])
        try write("p/two.jsonl", [reply("", "gmodel").replacingOccurrences(of: "one", with: "two")])
        XCTAssertEqual(scanner.scanRecords().count, 3)
    }

    func testAllObservedModelsAndSameFamilyFallbacks() throws {
        let pricing = PricingEngine.shared
        let expected = [
            "qmodel_latest": "qwen4-max", "qmodel_38max": "qwen3.8-max", "qfmodel": "qwen3.8-flash",
            "mmodel": "minimax-m3.1-flash", "mmodel_latest": "minimax-m4", "jmodel": "step-5",
            "gmodel_latest": "glm-5.4", "gmodel": "glm-5.3", "gfmodel": "glm-5.3-flash",
            "kmodel_latest": "kimi-k3.1-pro", "dmodel": "deepseek-v4-pro", "dfmodel": "deepseek-flash",
            "qmodel_next": "qwen4-max", "gmodel_55": "glm-5.4", "mmodel_5": "minimax-m4",
            "Kimi-K9": "kimi-k3.1-pro", "Step-6": "step-5", "DeepSeek-V9": "deepseek-v4-pro",
            "GLM-5.2": "glm-5.2", "Qwen3.8-Flash": "qwen3.8-flash"
        ]
        let usage = UsageRecord.TokenUsage(input: 1_000_000, output: 1_000_000, cacheWrite5m: 0,
                                           cacheWrite1h: 0, cacheRead: 1_000_000)
        for (key, model) in expected {
            XCTAssertEqual(pricing.qoderModel(key), model)
            XCTAssertGreaterThan(try XCTUnwrap(pricing.calculateKnownCNY(usage: usage, model: model)), 0)
        }
        for (model, cny) in ["minimax-m4": 27.65, "minimax-m3.1-flash": 5.355,
                             "step-5": 27.7, "kimi-k3.1-pro": 85.4] {
            XCTAssertEqual(try XCTUnwrap(pricing.calculateKnownCNY(usage: usage, model: model)), cny, accuracy: 1e-8)
        }
        for route in ["auto", "ultimate", "fast", "efficient", "", "unknown_latest"] {
            XCTAssertNil(pricing.qoderModel(route))
        }
    }
}
