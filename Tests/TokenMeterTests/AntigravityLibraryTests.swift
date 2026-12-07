import XCTest
@testable import TokenMeter

final class AntigravityLibraryTests: XCTestCase {
    func testDesktopAndCLIShareAnIdentityButDistinctStepsSurviveRestart() throws {
        let fm = FileManager.default, tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        let roots = ["desktop", "cli"].map { tmp.appendingPathComponent($0) }
        let cache = tmp.appendingPathComponent("cache")
        for (index, root) in roots.enumerated() {
            let logs = root.appendingPathComponent("same-conversation/.system_generated/logs")
            try fm.createDirectory(at: logs, withIntermediateDirectories: true)
            let text = (0...index).map { step in
                #"{"type":"PLANNER_RESPONSE","status":"DONE","step_index":\#(step),"created_at":"2026-12-04T04:00:00Z","model":"gemini-4-neon-high","input_tokens":4,"cache_read_tokens":3,"output_tokens":2}"#
            }.joined(separator: "\n")
            try Data(text.utf8).write(to: logs.appendingPathComponent("transcript.jsonl"))
        }
        for _ in 0..<2 {
            let usage = try XCTUnwrap(AntigravityUsageScanner(brainDirs: roots, cacheDirectory: cache).scan())
            XCTAssertEqual(usage.allTimeTotal.messageCount, 2)
            XCTAssertEqual(usage.allTimeTotal.tokens, 18)
            XCTAssertEqual(usage.allTimeTotal.costCNY, 0.0005943, accuracy: 1e-10)
        }
    }

    // Opt-in acceptance check: read one local conversation without storing any
    // prompts, user identifiers or sample measurements in source control.
    func testLiveConversationWhenRequested() throws {
        let env = ProcessInfo.processInfo.environment
        let id = env["TOKENMETER_TEST_AGY_CONVERSATION"] ?? ""
        try XCTSkipIf(id.isEmpty)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let records = AntigravityUsageScanner(cacheDirectory: tmp).scanRecords()
            .filter { $0.messageId.hasPrefix("antigravity:\(id):") }
        XCTAssertEqual(records.count, try XCTUnwrap(Int(env["TOKENMETER_TEST_AGY_COUNT"] ?? "")))
        XCTAssertEqual(records.reduce(0) { $0 + $1.tokens.total }, try XCTUnwrap(Int(env["TOKENMETER_TEST_AGY_TOKENS"] ?? "")))
        XCTAssertEqual(records.reduce(0) { $0 + $1.costCNY },
                       try XCTUnwrap(Double(env["TOKENMETER_TEST_AGY_CNY"] ?? "")), accuracy: 1e-8)
    }
}
