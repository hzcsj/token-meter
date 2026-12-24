import Foundation
import SQLite3
import XCTest
@testable import TokenMeter

final class QoderUsageScannerTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var projects: URL { root.appendingPathComponent("projects") }
    private var cache: URL { root.appendingPathComponent("cache") }
    private var scanner: QoderUsageScanner {
        QoderUsageScanner(projectsDir: projects, cacheDirectory: cache, index: .init(read: { _ in [] }))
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
        XCTAssertEqual(reader.scan(now: now)?.allTimeTotal.tokens, 480)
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
              ('qoder-cli','s','cli','2026-12-21T16:00:00Z','opaque-example',NULL,10,1,0,0,11),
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
        XCTAssertEqual(rows.map(\.selection).sorted(), ["jmodel", "opaque-example", "qfmodel"])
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
            let index = QoderUsageIndex { sessions in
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
        XCTAssertEqual(restored.map(\.model).sorted(), ["glm-5.3", "qwen3.8-flash", "step-5", "step-5"])
        XCTAssertEqual(reader().scan(now: now)?.allTimeTotal.tokens, 480)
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

extension QoderUsageScannerTests {
    private var history: URL { cache.appendingPathComponent("qoder-history-v2.json") }

    private func choose(_ selection: String, _ turn: String) -> String {
        #"{"type":"user","businessModelKey":"\#(selection)","requestSetId":"\#(turn)","body":"private-prompt"}"#
    }

    private func stop(_ name: String, _ key: String, _ turn: String, session: String = "one") -> String {
        """
        {"data":{"hook_input":{"hook_event_name":"Stop","session_id":"\(session)","model":"\(name)",\
        "parent_request_set_id":"\(turn)","parent_business_info":{"model_key":"\(key)"},"body":"private-body"}}}
        """
    }

    private func logs(_ lines: [String], group: String = "p", session: String = "one") throws {
        try write("../logs/sessions/\(group)/\(session)/segments/events.jsonl", lines)
    }

    func testMixedTurnsInBothLocationsAndNoPrivateFieldsInHistory() throws {
        let choice = "opaque-private-selection"
        try write("p/one.jsonl", [
            choose("qmodel_latest", "old"), reply("legacy"),
            choose(choice, "private-turn"), reply("first-private", choice),
            #"{"type":"user","message":{"content":[]}}"#, reply("extra", choice),
            choose("router", "route"), reply("ignored", "qwen4-max"),
            choose(choice, "other"), reply("next", choice),
            choose("unseen", "unclear"), reply("unresolved", "qwen4-max"),
            choose("untrusted", "bad"), reply("bad-model"),
            choose("unknown", "no-usage")
        ])
        let a = stop("DeepSeek-V4.1-Flash-1214", choice, "private-turn")
        try logs([a, a, stop("旗舰（Ultra）", "router", "route"), stop("Kimi-K3.2-Flash", "unknown", "no-usage"),
                  stop("private-raw-name", "untrusted", "bad"), stop("Ling-3.2-Air", "unseen", "wrong-turn")])
        try logs([a, stop("Ling 3.2 Air", choice, "other"), stop("Step-5", choice, "other", session: "wrong")],
                 group: "-")
        let expected = ["qwen4-max", "deepseek-v4.1-flash-1214", "deepseek-v4.1-flash-1214", "ling-3.2-air"]
        let records = scanner.scanRecords()
        XCTAssertEqual(records.map(\.model).sorted(), expected.sorted())
        XCTAssertTrue(records.allSatisfy { $0.costCNY > 0 })
        let bytes = try Data(contentsOf: history)
        let data = String(decoding: bytes, as: UTF8.self)
        for value in [choice, "private-", "first-private", "untrusted", "projects/", root.path, "qmodel_latest"] {
            XCTAssertFalse(data.contains(value), value)
        }
        let signature = FileSignature(url: history)
        XCTAssertEqual(scanner.scanRecords(), records)
        XCTAssertEqual(signature, FileSignature(url: history))
        XCTAssertEqual(try Data(contentsOf: history), bytes)
    }

    func testUnknownNameCanBeRecognizedAfterUpgradeButConflictsSurviveRotation() throws {
        let cases = ["retry", "two", "changed"]
        let file = try write("p/one.jsonl", cases.flatMap { [choose($0, $0), reply($0)] })
        let same = stop("Ling-3.2-Air", "retry", "retry")
        try logs([same, same, stop("GLM-5.4", "two", "two"),
                  stop("Step-5", "two", "two"), stop("Step-5", "changed", "changed")])

        // Simulate the previous recognizer knowing none of these public names.
        let old = try QoderUsageHistory(projects: projects, cache: cache, support: cache, publicName: { _ in nil })
        for key in cases {
            let meter = QoderUsageHistory.Meter(id: QoderUsageIndex.fingerprint("request:" + key), timestamp: now,
                tokens: .init(input: 25, output: 20, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 75))
            old.ingest(meter, session: QoderUsageIndex.fingerprint("one"), selection: key, turn: key)
        }
        old.didScan(file, signature: try XCTUnwrap(FileSignature(url: file)))
        old.resolve(files: [file])
        try old.save()
        XCTAssertTrue(old.records().isEmpty)
        let text = try String(contentsOf: history, encoding: .utf8)
        XCTAssertTrue(text.contains(#""unknown""#))
        XCTAssertTrue(text.contains(#""conflict""#))
        for name in ["Ling-3.2-Air", "GLM-5.4", "Step-5"] {
            XCTAssertFalse(text.localizedCaseInsensitiveContains(name))
        }

        // One conflicting Stop rotated out. A new name under the same key is also unsafe.
        try logs([same, stop("GLM-5.4", "two", "two"), stop("Qwen4-Max", "changed", "changed")])
        let promoted = scanner.scanRecords()
        XCTAssertEqual(promoted.map(\.model), ["ling-3.2-air"])
        XCTAssertEqual(promoted.first?.messageId, QoderUsageIndex.fingerprint("request:retry"))
        XCTAssertEqual(scanner.scanRecords(), promoted)
    }

    func testLateStopConflictsAndChildIsolationAcrossRestart() throws {
        try write("p/one.jsonl", [choose("opaque", "turn"), reply("main"), choose("other", "two"), reply("conflict")])
        try write("p/one/subagents/kid.jsonl", [choose("opaque", "turn"), reply("child")])
        let first = scanner
        XCTAssertNil(first.scan())
        try logs([stop("Kimi-K3.2-Flash", "opaque", "turn"), stop("Ling-3.2-Air", "other", "two"),
                  stop("Kimi-K3.1-Pro", "other", "two")])
        XCTAssertEqual(first.scanRecords().map(\.model), ["kimi-k3.2-flash"])
        try logs([stop("GLM-5.4", "opaque", "turn", session: "kid")], group: "-", session: "kid")
        let restarted = scanner
        XCTAssertEqual(restarted.scanRecords().map(\.model).sorted(), ["glm-5.4", "kimi-k3.2-flash"])
        try FileManager.default.removeItem(at: root.appendingPathComponent("logs"))
        try FileManager.default.removeItem(at: projects)
        XCTAssertEqual(scanner.scan(now: now)?.allTimeTotal.tokens, 240)
    }

    func testIndexRequiresUniqueSessionSelectionAndNeverCountsEmptyLogs() throws {
        let file = try write("p/one.jsonl", [choose("private-selection", "a"), reply("metered")])
        try write("p/readable.jsonl", ["{}"])
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        try XCTSkipIf(fm.isReadableFile(atPath: file.path), "Runner can open files with mode 000")
        let index = QoderUsageIndex { sessions in
            XCTAssertEqual(sessions, ["one"])
            return [("metered", "private-selection"), ("route", "r"), ("conflict", "c")].map { id, key in
                .init(sessionHash: QoderUsageIndex.fingerprint("one"),
                      requestHash: QoderUsageIndex.fingerprint("request:" + id), timestamp: self.now,
                      selection: key, tokens: .init(input: 25, output: 20, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 75))
            }
        }
        func reader() -> QoderUsageScanner {
            QoderUsageScanner(projectsDir: projects, cacheDirectory: cache, index: index)
        }
        XCTAssertNil(reader().scan())
        try logs([stop("Qwen4-Max", "private-selection", "a"), stop("基础（Standard）", "r", "b"),
                  stop("Ling-3.2-Air", "c", "c"), stop("Step-5", "c", "d")], group: "-")
        XCTAssertEqual(reader().scanRecords().map(\.model), ["qwen4-max"])
        let signature = FileSignature(url: history)
        XCTAssertEqual(reader().scanRecords().count, 1)
        XCTAssertEqual(signature, FileSignature(url: history))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(scanner.scanRecords().map(\.model), ["qwen4-max"])
    }

    private func legacyIndexOnly(key: String, request: String) throws -> UsageSummary {
        let id = QoderUsageIndex.fingerprint("request:" + request)
        let tokens = UsageRecord.TokenUsage(input: 10, output: 4, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 6)
        let row = QoderUsageIndex.Row(sessionHash: QoderUsageIndex.fingerprint("removed"), requestHash: id,
                                      timestamp: now, selection: "jmodel", tokens: tokens)
        let record = UsageRecord(messageId: id, timestamp: now, model: "step-5", tokens: tokens,
                                 costCNY: try XCTUnwrap(PricingEngine.shared.calculateKnownCNY(
                                    usage: tokens, model: "step-5", at: now)), source: .qoder)
        let summary = try XCTUnwrap(UsageSummary.aggregate([record], now: now))
        UsageSnapshotStore(directory: cache, pricingKey: key).save(
            .init(claude: nil, codex: nil, openCode: nil, qoder: summary, codexQuota: nil))
        try JSONEncoder().encode([id: row]).write(to: cache.appendingPathComponent("qoder_index_v1.json"))
        return summary
    }

    func testIndexOnlyMigrationSurvivesMissingSessionsAndEmptyLiveIndex() throws {
        let baseline = try legacyIndexOnly(key: "old", request: "gone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: projects.path))
        XCTAssertEqual(scanner.scan(now: now), baseline)
        XCTAssertTrue(FileManager.default.fileExists(atPath: history.path))
        try FileManager.default.removeItem(at: cache.appendingPathComponent("qoder_index_v1.json"))
        try write("p/one.jsonl", [reply("later", "gmodel"), reply("gone", "jmodel")])
        let updated = try XCTUnwrap(scanner.scan(now: now))
        XCTAssertEqual(updated.allTimeTotal.tokens, 140)
        XCTAssertEqual(updated.allTimeTotal.messageCount, 2)
        XCTAssertEqual(scanner.scan(now: now), updated)
    }

    func testIndexOnlyRollbackIgnoresNewerCurrentCatalogSnapshot() throws {
        try write("p/one.jsonl", [reply("already", "qmodel_latest")])
        let current = try XCTUnwrap(scanner.scan(now: now))
        try FileManager.default.removeItem(at: projects)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: history.path)
        _ = try legacyIndexOnly(key: "rollback", request: "added")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30)],
            ofItemAtPath: cache.appendingPathComponent("usage_snapshot_v1_rollback.json").path)
        UsageSnapshotStore(directory: cache).save(.init(claude: nil, codex: nil, openCode: nil,
                                                       qoder: current, codexQuota: nil))
        let merged = try XCTUnwrap(scanner.scan(now: now))
        XCTAssertEqual(merged.allTimeTotal.tokens, 140)
        XCTAssertEqual(merged.allTimeTotal.messageCount, 2)
        XCTAssertEqual(scanner.scan(now: now), merged)
    }

    func testCorruptFileCacheCannotMasqueradeAsIndexOnly() throws {
        let baseline = try legacyIndexOnly(key: "old", request: "gone")
        let file = cache.appendingPathComponent("qoder_usage_v1_old.json")
        try Data("{bad".utf8).write(to: file)
        XCTAssertEqual(scanner.scan(now: now), baseline)
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.path))
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(scanner.scanRecords().count, 1)
    }

    func testSubagentWithoutTurnUsesOnlyItsOwnSelectionInParentDiagnostics() throws {
        func child(_ key: String) -> String { #"{"type":"user","businessModelKey":"\#(key)"}"# }
        try write("p/one/subagents/agent-a.jsonl", [
            child("opaque-child"), reply("child", "opaque-child"),
            child("not-selected"), reply("missing"),
            child("ambiguous"), reply("ambiguous"),
            child("routing"), reply("route")
        ])
        try logs([stop("Qwen4-Max", "opaque-parent", "parent"), stop("Ling-3.2-Air", "opaque-child", "a"),
                  stop("Ling-3.2-Air", "opaque-child", "b"), stop("Step-5", "ambiguous", "c"),
                  stop("GLM-5.4", "ambiguous", "d"), stop("Ultra", "routing", "e")], group: "-")
        XCTAssertEqual(scanner.scanRecords().map(\.model), ["ling-3.2-air"])
        XCTAssertEqual(scanner.scanRecords().map(\.model), ["ling-3.2-air"])
        let text = try String(contentsOf: history, encoding: .utf8)
        XCTAssertFalse(text.contains("opaque-child"))
        XCTAssertFalse(text.contains("agent-a"))
    }

    func testUpgradeRechecksAnUnchangedPendingChildAndAcceptsLateParentStop() throws {
        let child = try write("p/one/subagents/agent-a.jsonl", [reply("child", "opaque-child")])
        let old = try QoderUsageHistory(projects: projects, cache: cache, support: cache)
        let meter = QoderUsageHistory.Meter(id: QoderUsageIndex.fingerprint("request:child"), timestamp: now,
            tokens: .init(input: 25, output: 20, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 75))
        old.ingest(meter, session: QoderUsageIndex.fingerprint("agent-a"), selection: "opaque-child", turn: nil)
        old.didScan(child, signature: try XCTUnwrap(FileSignature(url: child)))
        try old.save()
        let upgraded = scanner
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: child.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: child.path) }
        XCTAssertNil(upgraded.scan(now: now))
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: child.path)
        XCTAssertNil(upgraded.scan(now: now.addingTimeInterval(16 * 60)))
        try logs([stop("Step-5", "opaque-child", "parent-turn")])
        XCTAssertEqual(upgraded.scanRecords(now: now.addingTimeInterval(17 * 60)).map(\.model), ["step-5"])
        XCTAssertEqual(scanner.scanRecords().map(\.model), ["step-5"])
    }

    func testDedicatedChildSegmentsBlockParentFallbackEvenWhileEmpty() throws {
        try write("p/one/subagents/agent-b.jsonl", [reply("child", "opaque-child")])
        try logs([stop("Qwen4-Max", "opaque-child", "a")])
        try logs([], group: "-", session: "agent-b")
        let reader = scanner
        XCTAssertNil(reader.scan())
        try logs([stop("Kimi-K3.2-Flash", "opaque-child", "b", session: "agent-b")],
                 group: "-", session: "agent-b")
        XCTAssertEqual(reader.scanRecords().map(\.model), ["kimi-k3.2-flash"])
    }

    func testMigrationUsesOneVerifiedGenerationAndBothDateFormats() throws {
        let file = try write("p/one.jsonl", [reply("old", "jmodel"), reply("additional", "ling-3.2-air")])
        let tokens = UsageRecord.TokenUsage(input: 25, output: 20, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 75)
        let old = UsageRecord(messageId: "request:old", timestamp: now, model: "step-5", tokens: tokens, costCNY: 1, source: .qoder)
        let older = UsageRecord(messageId: "request:obsolete", timestamp: now, model: "step-5", tokens: tokens, costCNY: 3, source: .qoder)
        let indexed = UsageRecord(messageId: "request:index", timestamp: now.addingTimeInterval(-86400),
                                  model: "glm-5.3", tokens: tokens, costCNY: 2, source: .qoder)
        for (key, rows) in [("old", [old]), ("different", [older])] {
            let store = IncrementalCache<[UsageRecord]>(name: "qoder_usage_v1_" + key, directory: cache)
            store.set(file, signature: try XCTUnwrap(FileSignature(url: file)), data: rows)
            store.save()
        }
        let summary = UsageSummary.aggregate([old, indexed], now: now)
        UsageSnapshotStore(directory: cache, pricingKey: "old").save(
            .init(claude: nil, codex: nil, openCode: nil, qoder: summary, codexQuota: nil))
        var index = [String: QoderUsageIndex.Row]()
        for row in [old, indexed] {
            let hash = QoderUsageIndex.fingerprint(row.messageId)
            index[hash] = .init(sessionHash: "unused", requestHash: hash, timestamp: row.timestamp,
                                selection: "gmodel", tokens: tokens)
        }
        try JSONEncoder().encode(index).write(to: cache.appendingPathComponent("qoder_index_v1.json"))
        let rows = scanner.scanRecords()
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.first(where: { $0.model == "glm-5.3" })?.timestamp, indexed.timestamp)
        XCTAssertEqual(rows.first(where: { $0.model == "step-5" })?.timestamp, old.timestamp)
        XCTAssertTrue(rows.allSatisfy { $0.costCNY < 1 })
        XCTAssertEqual(scanner.scanRecords(), rows)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(scanner.scanRecords(), rows)
        XCTAssertFalse(try String(contentsOf: history, encoding: .utf8).contains("gmodel"))
    }

    func testReupgradeMergesVerifiedRollbackRequestsWithoutLosingEnterpriseHistory() throws {
        let file = try write("p/one.jsonl", [choose("opaque", "first"), reply("enterprise")])
        try logs([stop("Ling-3.2-Air", "opaque", "first")])
        let beforeRollback = try XCTUnwrap(scanner.scan(now: now))
        XCTAssertEqual(beforeRollback.allTimeTotal.messageCount, 1)
        let tokenUsage = UsageRecord.TokenUsage(input: 7, output: 1, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 2)
        let row = UsageRecord(messageId: "request:rollback", timestamp: now, model: "qwen4-max", tokens: tokenUsage,
                              costCNY: 0, source: .qoder)
        let legacy = IncrementalCache<[UsageRecord]>(name: "qoder_usage_v1_old", directory: cache)
        legacy.set(file, signature: try XCTUnwrap(FileSignature(url: file)), data: [row])
        legacy.save()
        let store = UsageSnapshotStore(directory: cache, pricingKey: "old")
        store.save(.init(claude: nil, codex: nil, openCode: nil, qoder: .aggregate([row], now: now), codexQuota: nil))
        let current = UsageSnapshotStore(directory: cache)
        current.save(.init(claude: nil, codex: nil, openCode: nil, qoder: beforeRollback, codexQuota: nil))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)],
                                               ofItemAtPath: history.path)
        try FileManager.default.removeItem(at: projects)
        let merged = try XCTUnwrap(scanner.scan(now: now))
        XCTAssertEqual(merged.allTimeTotal.messageCount, 2)
        XCTAssertEqual(merged.allTimeTotal.tokens, 130)
        XCTAssertEqual(scanner.scan(now: now), merged)
    }

    func testSymlinkedDiagnosticsDoNotProvideEvidence() throws {
        try write("p/one.jsonl", [choose("opaque", "first"), reply("main")])
        try logs([stop("Qwen4-Max", "opaque", "first")], group: "unrelated")
        let sessions = root.appendingPathComponent("logs/sessions")
        try FileManager.default.createSymbolicLink(at: sessions.appendingPathComponent("p"),
                                                   withDestinationURL: sessions.appendingPathComponent("unrelated"))
        XCTAssertNil(scanner.scan())
        try logs([stop("Step-5", "opaque", "first")], group: "-")
        XCTAssertEqual(scanner.scanRecords().map(\.model), ["step-5"])
    }

    func testMissingLegacyDetailsAndDamagedArchiveKeepLastSummary() throws {
        let summary = UsageSummary.fromDays([.init(date: "2026-12-22", tokens: 800, costCNY: 1, messageCount: 2)], now: now)
        UsageSnapshotStore(directory: cache, pricingKey: "earlier").save(
            .init(claude: nil, codex: nil, openCode: nil, qoder: summary, codexQuota: nil))
        try write("p/one.jsonl", [reply("partial", "jmodel")])
        XCTAssertEqual(scanner.scan(now: now), summary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.path))
        try Data("{truncated".utf8).write(to: history)
        XCTAssertEqual(scanner.scan(now: now), summary)
        XCTAssertEqual(try Data(contentsOf: history), Data("{truncated".utf8))
    }

    func testExactPublicNamesTierPricingAndTimedRates() throws {
        let pricing = PricingEngine.shared
        let input = UsageRecord.TokenUsage(input: 1_000_000, output: 0, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 0)
        func amount(_ model: String, _ timestamp: String) throws -> Double {
            let date = try XCTUnwrap(ISO8601DateFormatter().date(from: timestamp))
            return try XCTUnwrap(pricing.calculateKnownCNY(usage: input, model: model, at: date))
        }
        XCTAssertEqual(try amount("ling-3.1-flash", "2026-12-31T15:59:59Z"), 0.5)
        XCTAssertEqual(try amount("ling-3.1-flash", "2026-12-31T16:00:00Z"), 2)
        XCTAssertEqual(try amount("ling-3.2-air", "2027-01-01T00:00:00Z"), 0.5)
        XCTAssertEqual(try amount("kimi-k3.2-flash", "2026-12-23T12:00:00Z"), 2.1, accuracy: 1e-9)
        for id in ["deepseek-v4.1-flash-1017", "deepseek-v4.1-flash-1214"] {
            for stamp in ["2026-12-23T02:00:00Z", "2026-12-23T18:00:00Z"] {
                XCTAssertEqual(try amount(id, stamp), try amount("deepseek-flash", stamp))
            }
        }
        XCTAssertEqual(pricing.qoderName("Kimi K9 Flash"), "kimi-k9-flash")
        XCTAssertEqual(pricing.qoderModel("Kimi K9 Flash"), "kimi-k3.2-flash")
        XCTAssertEqual(pricing.qoderModel("MiniMax-M5-Flash"), "minimax-m3.1-flash")
        XCTAssertNil(pricing.qoderModel("Ling-4-Pro"))
        XCTAssertNil(pricing.qoderModel("GLM-5.4-Max"))
        try write("p/one.jsonl", [reply("future", "Ling-4-Pro")])
        let unpriced = try XCTUnwrap(scanner.scan(now: now))
        XCTAssertEqual(unpriced.allTimeTotal.displayCost, "待定价")
        try write("p/one.jsonl", [reply("other", "qmodel_latest")])
        XCTAssertTrue(try XCTUnwrap(scanner.scan(now: now)).allTimeTotal.displayCost.hasPrefix("≥¥"))
    }
}
