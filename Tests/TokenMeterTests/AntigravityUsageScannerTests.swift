import AppKit
import Foundation
import XCTest
@testable import TokenMeter

final class AntigravityUsageScannerTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenMeterAntigravity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeCanonicalTranscript(
        in brainDir: URL,
        conversationId: String,
        content: String
    ) throws -> URL {
        let logsDir = brainDir
            .appendingPathComponent(conversationId, isDirectory: true)
            .appendingPathComponent(".system_generated", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let url = logsDir.appendingPathComponent("transcript.jsonl")
        try Data(content.utf8).write(to: url)
        return url
    }

    private func plannerLine(
        stepIndex: Int,
        createdAt: String,
        model: String,
        inputTokens: Int,
        cacheReadTokens: Int = 0,
        outputTokens: Int,
        status: String = "DONE",
        extra: String = ""
    ) -> String {
        let suffix = extra.isEmpty ? "" : ",\(extra)"
        return """
        {"type":"PLANNER_RESPONSE","status":"\(status)","step_index":\(stepIndex),"created_at":"\(createdAt)","model":"\(model)","input_tokens":\(inputTokens),"cache_read_tokens":\(cacheReadTokens),"output_tokens":\(outputTokens)\(suffix)}
        """
    }

    func testMissingAndEmptyBrainDirReturnNilWithoutCreatingCache() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let missingBrain = root.appendingPathComponent("missing-brain", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)

        let scanner = AntigravityUsageScanner(brainDir: missingBrain, cacheDirectory: cacheDir)
        XCTAssertNil(scanner.scan())
        XCTAssertTrue(scanner.scanRecords().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDir.path))

        let emptyBrain = root.appendingPathComponent("empty-brain", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyBrain, withIntermediateDirectories: true)
        let emptyScanner = AntigravityUsageScanner(brainDir: emptyBrain, cacheDirectory: cacheDir)
        XCTAssertNil(emptyScanner.scan())
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDir.path))
    }

    func testReadsOnlyCanonicalTranscriptJSONL() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let brainDir = root.appendingPathComponent("brain", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let validLine = plannerLine(
            stepIndex: 1,
            createdAt: "2026-12-07T04:00:00Z",
            model: "gemini-4-neon-high",
            inputTokens: 100,
            cacheReadTokens: 200,
            outputTokens: 50
        )

        let canonicalURL = try writeCanonicalTranscript(
            in: brainDir,
            conversationId: "conv-canonical",
            content: validLine + "\n"
        )

        // Non-canonical files that must be ignored.
        let logsDir = canonicalURL.deletingLastPathComponent()
        try Data((validLine + "\n").utf8).write(to: logsDir.appendingPathComponent("transcript_full.jsonl"))
        try Data((validLine + "\n").utf8).write(to: logsDir.appendingPathComponent("other.jsonl"))
        try Data((validLine + "\n").utf8).write(
            to: brainDir.appendingPathComponent("conv-canonical/transcript.jsonl")
        )
        try Data((validLine + "\n").utf8).write(
            to: brainDir.appendingPathComponent("top-level.jsonl")
        )
        _ = try writeCanonicalTranscript(
            in: brainDir,
            conversationId: ".hidden-conv",
            content: validLine + "\n"
        )
        let nestedDir = brainDir.appendingPathComponent(
            "conv-canonical/sub/.system_generated/logs",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try Data((validLine + "\n").utf8).write(to: nestedDir.appendingPathComponent("transcript.jsonl"))

        // A directory named transcript.jsonl must be ignored safely.
        let dirAsFile = brainDir.appendingPathComponent(
            "conv-dir-as-file/.system_generated/logs/transcript.jsonl",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: dirAsFile, withIntermediateDirectories: true)

        let records = AntigravityUsageScanner(brainDir: brainDir, cacheDirectory: cacheDir).scanRecords()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.messageId, "antigravity:conv-canonical:1")
        XCTAssertEqual(records.first?.tokens.total, 350)
    }

    func testParsesCompletedPlannerResponsesAndIgnoresIncompleteAndNonPlannerLines() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let brainDir = root.appendingPathComponent("brain", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)

        let lines = [
            #"{"type":"USER_INPUT","status":"DONE","step_index":0,"created_at":"2026-12-07T04:00:00Z","input_tokens":999}"#,
            plannerLine(
                stepIndex: 1,
                createdAt: "2026-12-07T04:00:01.123456789Z",
                model: "gemini-4-neon-high",
                inputTokens: 1_000,
                cacheReadTokens: 2_000,
                outputTokens: 500,
                status: "DONE",
                extra: #""reasoning_tokens":300,"thinking_tokens":300"#
            ),
            // Nested usage format + COMPLETED status + timezone offset + microseconds.
            #"{"type":"CORTEX_STEP_TYPE_PLANNER_RESPONSE","status":"COMPLETED","step_index":2,"created_at":"2026-12-07T12:00:02.654321+08:00","model":"claude-opus-4-6-thinking","usage":{"input_tokens":400,"cache_read_tokens":600,"output_tokens":250}}"#,
            // Non-completed statuses must be skipped.
            #"{"type":"PLANNER_RESPONSE","step_index":99,"created_at":"2026-12-07T04:00:00Z","model":"gemini-4-neon-high","output_tokens":5}"#,
            plannerLine(stepIndex: 3, createdAt: "2026-12-07T04:00:03Z", model: "gemini-4-neon-high", inputTokens: 100, outputTokens: 50, status: "RUNNING"),
            plannerLine(stepIndex: 4, createdAt: "2026-12-07T04:00:04Z", model: "gemini-4-neon-high", inputTokens: 100, outputTokens: 50, status: "PENDING"),
            plannerLine(stepIndex: 5, createdAt: "2026-12-07T04:00:05Z", model: "gemini-4-neon-high", inputTokens: 100, outputTokens: 50, status: "ERROR"),
            plannerLine(stepIndex: 6, createdAt: "2026-12-07T04:00:06Z", model: "gemini-4-neon-high", inputTokens: 100, outputTokens: 50, status: "CANCELLED"),
            plannerLine(stepIndex: 7, createdAt: "2026-12-07T04:00:07Z", model: "gemini-4-neon-high", inputTokens: 100, outputTokens: 50, status: "DONE", extra: #""completed":false"#),
            // Missing step_index or zero tokens must be skipped.
            #"{"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T04:00:08Z","model":"gemini-4-neon-high","input_tokens":100,"output_tokens":50}"#,
            plannerLine(stepIndex: 9, createdAt: "2026-12-07T04:00:09Z", model: "gemini-4-neon-high", inputTokens: 0, cacheReadTokens: 0, outputTokens: 0)
        ]

        _ = try writeCanonicalTranscript(
            in: brainDir,
            conversationId: "conv-1",
            content: lines.joined(separator: "\n") + "\n"
        )

        let records = AntigravityUsageScanner(brainDir: brainDir, cacheDirectory: cacheDir).scanRecords()
        XCTAssertEqual(records.count, 2)

        let first = records[0]
        XCTAssertEqual(first.source, .antigravity)
        XCTAssertEqual(first.messageId, "antigravity:conv-1:1")
        XCTAssertEqual(first.tokens.input, 1_000)
        XCTAssertEqual(first.tokens.cacheRead, 2_000)
        XCTAssertEqual(first.tokens.output, 500) // Already includes reasoning; must not add 300.
        XCTAssertEqual(first.tokens.cacheWrite5m, 0)
        XCTAssertEqual(first.tokens.cacheWrite1h, 0)
        XCTAssertEqual(first.tokens.total, 3_500)

        let second = records[1]
        XCTAssertEqual(second.messageId, "antigravity:conv-1:2")
        XCTAssertEqual(second.tokens.input, 400)
        XCTAssertEqual(second.tokens.cacheRead, 600)
        XCTAssertEqual(second.tokens.output, 250)
        XCTAssertEqual(second.tokens.total, 1_250)
    }

    func testHeliumUsesStandardRatesAcrossThinkingLevels() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let brain = root.appendingPathComponent("brain")
        let models = ["gemini-helium", "gemini-helium-minimal", "gemini-helium-low",
                      "gemini-helium-medium", "gemini-helium-high", "gemini-helium-xhigh",
                      "Gemini Helium (XHigh)"]
        let lines = models.enumerated().map { index, model in
            plannerLine(stepIndex: index, createdAt: "2026-12-18T18:00:00Z", model: model,
                        inputTokens: 100_000, cacheReadTokens: 200_000, outputTokens: 10_000)
        }
        _ = try writeCanonicalTranscript(in: brain, conversationId: "helium",
                                         content: lines.joined(separator: "\n") + "\n")
        let scanner = AntigravityUsageScanner(brainDir: brain, cacheDirectory: root)
        let records = scanner.scanRecords()
        XCTAssertEqual(records.count, models.count)
        for record in records {
            XCTAssertNil(record.unpriced, record.model)
            // ($1.50 × 0.1 + $0.075 × 0.2 + $7.50 × 0.01) × 7 CNY/USD
            XCTAssertEqual(record.costCNY, 1.68, accuracy: 0.000001, record.model)
        }
        let usage = try XCTUnwrap(scanner.scan())
        XCTAssertEqual(usage.allTimeTotal.displayCost, "¥11.76")
        XCTAssertEqual(usage.familyDays?["Gemini"]?.first?.messageCount, models.count)
        XCTAssertNil(PricingEngine.shared.calculateKnownCNY(usage: try XCTUnwrap(records.first).tokens,
                                                            model: "gemini-helium-lite-low"))
    }

    func testKnownModelReasoningSuffixesPriceAccuratelyAndUnknownModelsSkipPricing() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let brainDir = root.appendingPathComponent("brain", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)

        let lines = [
            // gemini-4-neon: $3 in, $15 out, $0.15 cache_read (x7 CNY)
            // USD = (100k*3 + 10k*15 + 200k*0.15)/1M = 0.3 + 0.15 + 0.03 = 0.48 -> CNY = 3.36
            plannerLine(
                stepIndex: 1,
                createdAt: "2026-12-07T04:00:00Z",
                model: "gemini-4-neon-high",
                inputTokens: 100_000,
                cacheReadTokens: 200_000,
                outputTokens: 10_000
            ),
            // Display-style with spaces/parentheses resolves to gemini-4-neon too.
            plannerLine(
                stepIndex: 2,
                createdAt: "2026-12-07T04:01:00Z",
                model: "Gemini 4 Neon (Medium)",
                inputTokens: 100_000,
                cacheReadTokens: 200_000,
                outputTokens: 10_000
            ),
            // gemini-4-carbon historical rate before 2026-12-01: $2 in, $10 out, $0.1 cache_read (x7 CNY)
            // USD = (100k*2 + 10k*10 + 100k*0.1)/1M = 0.31 -> CNY = 2.17
            plannerLine(
                stepIndex: 3,
                createdAt: "2026-11-30T23:59:59Z",
                model: "gemini-4-carbon-low",
                inputTokens: 100_000,
                cacheReadTokens: 100_000,
                outputTokens: 10_000
            ),
            // gemini-4-carbon current rate on/after 2026-12-01: $4 in, $20 out, $0.2 cache_read (x7 CNY)
            // USD = 0.62 -> CNY = 4.34
            plannerLine(
                stepIndex: 4,
                createdAt: "2026-12-01T00:00:00Z",
                model: "gemini-4-carbon-low",
                inputTokens: 100_000,
                cacheReadTokens: 100_000,
                outputTokens: 10_000
            ),
            // Claude dot-version + thinking suffix -> claude-sonnet-4-6 ($3 in, $15 out, $0.3 cache_read, x7)
            // USD = (100k*3 + 10k*15 + 100k*0.3)/1M = 0.48 -> CNY = 3.36
            plannerLine(
                stepIndex: 5,
                createdAt: "2026-12-07T04:02:00Z",
                model: "Claude Sonnet 4.6 (Thinking)",
                inputTokens: 100_000,
                cacheReadTokens: 100_000,
                outputTokens: 10_000
            ),
            // Exact catalog model ending in -max must not strip -max.
            // qwen4-max (CNY): 10 in, 30 out, 0.5 cache_read -> 1.0 + 0.3 + 0.05 = 1.35 CNY
            plannerLine(
                stepIndex: 6,
                createdAt: "2026-12-07T04:03:00Z",
                model: "qwen4-max-high",
                inputTokens: 100_000,
                cacheReadTokens: 100_000,
                outputTokens: 10_000
            ),
            // Long-context threshold on gemini-3.1-pro-preview (>200k input+cacheRead): $4 in, $18 out, $0.4 cache_read (x7)
            // USD = (150k*4 + 10k*18 + 100k*0.4)/1M = 0.6 + 0.18 + 0.04 = 0.82 -> CNY = 5.74
            plannerLine(
                stepIndex: 7,
                createdAt: "2026-12-07T04:04:00Z",
                model: "gemini-3.1-pro-preview-high",
                inputTokens: 150_000,
                cacheReadTokens: 100_000,
                outputTokens: 10_000
            ),
            // Unknown models MUST skip pricing (costCNY == 0), never fallback to qwen3.7-max or shorter prefix.
            plannerLine(
                stepIndex: 8,
                createdAt: "2026-12-07T04:05:00Z",
                model: "unknown-future-model-high",
                inputTokens: 500_000,
                cacheReadTokens: 500_000,
                outputTokens: 100_000
            ),
            plannerLine(
                stepIndex: 9,
                createdAt: "2026-12-07T04:06:00Z",
                model: "claude-opus-99-1-thinking",
                inputTokens: 500_000,
                cacheReadTokens: 0,
                outputTokens: 100_000
            ),
            plannerLine(
                stepIndex: 10,
                createdAt: "2026-12-07T04:07:00Z",
                model: "gemini-4-neon-lite-low",
                inputTokens: 500_000,
                cacheReadTokens: 0,
                outputTokens: 100_000
            ),
            plannerLine(
                stepIndex: 11,
                createdAt: "2026-12-07T04:08:00Z",
                model: "MODEL_PLACEHOLDER_M99",
                inputTokens: 500_000,
                cacheReadTokens: 0,
                outputTokens: 100_000
            )
        ]

        _ = try writeCanonicalTranscript(
            in: brainDir,
            conversationId: "conv-pricing",
            content: lines.joined(separator: "\n") + "\n"
        )

        let records = AntigravityUsageScanner(brainDir: brainDir, cacheDirectory: cacheDir).scanRecords()
        XCTAssertEqual(records.count, 11)
        XCTAssertEqual(records[7].unpriced, true)
        let day = try XCTUnwrap(AntigravityUsageScanner(brainDir: brainDir, cacheDirectory: cacheDir).scan()?.allTimeTotal)
        XCTAssertTrue(day.displayCost.hasPrefix("≥¥"))
        XCTAssertEqual(DailyUsage(date: "all", tokens: 3, costCNY: 0, messageCount: 1, unpriced: true).displayCost, "待定价")

        XCTAssertEqual(records[0].costCNY, 3.36, accuracy: 0.000_001)
        XCTAssertEqual(records[1].costCNY, 3.36, accuracy: 0.000_001)
        XCTAssertEqual(records[2].costCNY, 2.17, accuracy: 0.000_001)
        XCTAssertEqual(records[3].costCNY, 4.34, accuracy: 0.000_001)
        XCTAssertEqual(records[4].costCNY, 3.36, accuracy: 0.000_001)
        XCTAssertEqual(records[5].costCNY, 1.35, accuracy: 0.000_001)
        XCTAssertEqual(records[6].costCNY, 5.74, accuracy: 0.000_001)

        // Unknown models still count tokens & messages, with cost skipped (0.0).
        for index in 7...10 {
            XCTAssertEqual(records[index].costCNY, 0.0, "model=\(records[index].model)")
            XCTAssertGreaterThan(records[index].tokens.total, 0)
        }
    }

    func testStableDedupIdentityWithinAndAcrossConversations() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let brainDir = root.appendingPathComponent("brain", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)

        // Duplicate step_index 2 in conv-a: latest completed line wins without double counting.
        let convALines = [
            plannerLine(stepIndex: 2, createdAt: "2026-12-07T04:00:00Z", model: "gemini-4-neon-high", inputTokens: 100, outputTokens: 20),
            plannerLine(stepIndex: 2, createdAt: "2026-12-07T04:00:01Z", model: "gemini-4-neon-high", inputTokens: 150, outputTokens: 30)
        ]
        // Same step_index 2 in conv-b must remain distinct.
        let convBLines = [
            plannerLine(stepIndex: 2, createdAt: "2026-12-07T04:00:02Z", model: "gemini-4-neon-high", inputTokens: 200, outputTokens: 40)
        ]

        _ = try writeCanonicalTranscript(in: brainDir, conversationId: "conv-a", content: convALines.joined(separator: "\n") + "\n")
        _ = try writeCanonicalTranscript(in: brainDir, conversationId: "conv-b", content: convBLines.joined(separator: "\n") + "\n")

        let scanner = AntigravityUsageScanner(brainDir: brainDir, cacheDirectory: cacheDir)
        let records = scanner.scanRecords()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.map(\.messageId), ["antigravity:conv-a:2", "antigravity:conv-b:2"])
        XCTAssertEqual(records.map(\.tokens.total), [180, 240])
    }

    func testPartialFilesLiveUpdatesWarmCacheAndRestartWithoutDoubleAdd() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let brainDir = root.appendingPathComponent("brain", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-07T06:00:00Z"))

        let step1 = plannerLine(
            stepIndex: 1,
            createdAt: "2026-12-07T04:00:00Z",
            model: "gemini-4-neon-high",
            inputTokens: 100_000,
            cacheReadTokens: 0,
            outputTokens: 10_000
        )
        let step2 = plannerLine(
            stepIndex: 2,
            createdAt: "2026-12-07T04:05:00Z",
            model: "gemini-4-neon-high",
            inputTokens: 200_000,
            cacheReadTokens: 100_000,
            outputTokens: 20_000
        )

        // 1) Partial file with a truncated trailing JSON line.
        let truncatedTail = #"{"type":"PLANNER_RESPONSE","status":"DONE","step_index":2,"input_"#
        let transcriptURL = try writeCanonicalTranscript(
            in: brainDir,
            conversationId: "conv-live",
            content: step1 + "\n" + truncatedTail
        )

        let scanner = AntigravityUsageScanner(brainDir: brainDir, cacheDirectory: cacheDir)
        let partialSummary = try XCTUnwrap(scanner.scan(now: now))
        XCTAssertEqual(partialSummary.allTimeTotal.messageCount, 1)
        XCTAssertEqual(partialSummary.allTimeTotal.tokens, 110_000)

        // 2) Live update completes step 2 cleanly without double-adding step 1.
        try Data((step1 + "\n" + step2 + "\n").utf8).write(to: transcriptURL)
        let updatedSummary = try XCTUnwrap(scanner.scan(now: now))
        XCTAssertEqual(updatedSummary.allTimeTotal.messageCount, 2)
        XCTAssertEqual(updatedSummary.allTimeTotal.tokens, 430_000)
        // step1: (0.3 + 0.15)*7 = 3.15; step2: (0.6 + 0.3 + 0.015)*7 = 6.405 -> total 9.555
        XCTAssertEqual(updatedSummary.allTimeTotal.costCNY, 9.555, accuracy: 0.000_001)

        // 3) Simulated app restart uses warm persisted cache without rewriting or double-adding.
        let cacheFile = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil).first
        )
        let mtimeBefore = try cacheFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate

        let restartedScanner = AntigravityUsageScanner(brainDir: brainDir, cacheDirectory: cacheDir)
        let restartedSummary = try XCTUnwrap(restartedScanner.scan(now: now))
        XCTAssertEqual(restartedSummary, updatedSummary)

        let mtimeAfter = try cacheFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        XCTAssertEqual(mtimeAfter, mtimeBefore)

        // 4) Subsequent live append after restart adds only the new step.
        let step3 = plannerLine(
            stepIndex: 3,
            createdAt: "2026-12-07T04:10:00Z",
            model: "gemini-4-neon-low",
            inputTokens: 50_000,
            outputTokens: 5_000
        )
        try Data((step1 + "\n" + step2 + "\n" + step3 + "\n").utf8).write(to: transcriptURL)
        let afterAppend = try XCTUnwrap(restartedScanner.scan(now: now))
        XCTAssertEqual(afterAppend.allTimeTotal.messageCount, 3)
        XCTAssertEqual(afterAppend.allTimeTotal.tokens, 485_000)

        // 5) Deleting the conversation removes its cached usage.
        try FileManager.default.removeItem(at: brainDir.appendingPathComponent("conv-live"))
        XCTAssertNil(restartedScanner.scan(now: now))
    }

    func testAsiaShanghaiAggregationBoundaries() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let brainDir = root.appendingPathComponent("brain", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)

        let lines = [
            // 2026-12-06 23:59:59 +08:00
            plannerLine(stepIndex: 1, createdAt: "2026-12-06T15:59:59Z", model: "gemini-4-neon-high", inputTokens: 100, outputTokens: 10),
            // 2026-12-07 00:00:00 +08:00
            plannerLine(stepIndex: 2, createdAt: "2026-12-06T16:00:00Z", model: "gemini-4-neon-high", inputTokens: 200, outputTokens: 20),
            // Earlier month (outside week & month totals, inside all-time)
            plannerLine(stepIndex: 3, createdAt: "2026-11-20T04:00:00Z", model: "gemini-4-neon-high", inputTokens: 300, outputTokens: 30)
        ]
        _ = try writeCanonicalTranscript(in: brainDir, conversationId: "conv-tz", content: lines.joined(separator: "\n") + "\n")

        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-07T04:00:00Z"))
        let summary = try XCTUnwrap(AntigravityUsageScanner(brainDir: brainDir, cacheDirectory: cacheDir).scan(now: now))

        XCTAssertEqual(summary.byDay.map(\.date), ["2026-12-07", "2026-12-06", "2026-11-20"])
        XCTAssertEqual(summary.byDay.map(\.tokens), [220, 110, 330])
        XCTAssertEqual(summary.weekTotal.tokens, 330)
        XCTAssertEqual(summary.weekTotal.messageCount, 2)
        XCTAssertEqual(summary.monthTotal.tokens, 330)
        XCTAssertEqual(summary.monthTotal.messageCount, 2)
        XCTAssertEqual(summary.allTimeTotal.tokens, 660)
        XCTAssertEqual(summary.allTimeTotal.messageCount, 3)
    }

    @MainActor
    func testSnapshotBackwardCompatibilityAndLocalUsageServicePersistence() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let day = DailyUsage(date: "2026-12-07", tokens: 500, costCNY: 1.5, messageCount: 2)
        let summary = UsageSummary(byDay: [day], weekTotal: day, monthTotal: day, allTimeTotal: day)

        // Legacy snapshot JSON without the "antigravity" key must decode cleanly.
        let legacyJSON = """
        {"claude":null,"codex":null,"openCode":null,"codexQuota":null}
        """
        let decodedLegacy = try JSONDecoder().decode(LocalUsageSnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.antigravity)

        let store = UsageSnapshotStore(directory: root, pricingKey: "ag-test")
        let expected = LocalUsageSnapshot(
            claude: nil,
            codex: nil,
            openCode: nil,
            antigravity: summary,
            codexQuota: nil
        )
        let service = LocalUsageService(store: store, scan: { expected })
        _ = await service.refresh(force: true)

        XCTAssertEqual(service.snapshot, expected)
        XCTAssertEqual(store.load(), expected)
    }

    func testMenuAggregationTooltipsAndAbsentUserUnchanged() throws {
        let today = DateFormatter.yyyyMMdd.string(from: Date())
        var claude = makeSummary(days: [DailyUsage(date: today, tokens: 100, costCNY: 1.0, messageCount: 1)])
        var codex = makeSummary(days: [DailyUsage(date: today, tokens: 200, costCNY: 2.0, messageCount: 2)])
        var antigravity = makeSummary(days: [DailyUsage(date: today, tokens: 400, costCNY: 3.5, messageCount: 4)])
        claude.familyDays = ["Claude": claude.byDay]
        codex.familyDays = ["GPT": codex.byDay]
        antigravity.familyDays = ["Gemini": antigravity.byDay]

        // 1) Only include families with local activity.
        let absentMenu = MenuBuilder().build(
            claudeUsage: claude,
            codexUsage: codex,
            openCodeUsage: nil,
            antigravityUsage: nil,
            codexQuota: nil
        )
        let absentRows = absentMenu.items.compactMap { $0.view as? MenuUsageRowView }
        let absentTodayRow = try XCTUnwrap(absentRows.first)
        XCTAssertEqual(tooltipRows("usage.tokens", in: absentTodayRow), [
            MenuTooltipRow(name: "GPT", value: "200 Tok"),
            MenuTooltipRow(name: "Claude", value: "100 Tok"),
            MenuTooltipRow(name: "合计", value: "300 Tok")
        ])
        XCTAssertEqual(tooltipRows("usage.cost", in: absentTodayRow), [
            MenuTooltipRow(name: "GPT", value: "¥2.00"),
            MenuTooltipRow(name: "Claude", value: "¥1.00"),
            MenuTooltipRow(name: "合计", value: "¥3.00")
        ])

        // 2) Active Antigravity alongside Claude Code and Codex updates totals and tooltips.
        let combinedMenu = MenuBuilder().build(
            claudeUsage: claude,
            codexUsage: codex,
            openCodeUsage: nil,
            antigravityUsage: antigravity,
            codexQuota: nil
        )
        let combinedRows = combinedMenu.items.compactMap { $0.view as? MenuUsageRowView }
        let combinedTodayRow = try XCTUnwrap(combinedRows.first)
        XCTAssertEqual(field("usage.tokens", in: combinedTodayRow)?.stringValue, "700 Tok")
        XCTAssertEqual(field("usage.count", in: combinedTodayRow)?.stringValue, "7次")
        XCTAssertEqual(field("usage.cost", in: combinedTodayRow)?.stringValue, "¥6.50")

        XCTAssertEqual(tooltipRows("usage.tokens", in: combinedTodayRow), [
            MenuTooltipRow(name: "Gemini", value: "400 Tok"),
            MenuTooltipRow(name: "GPT", value: "200 Tok"),
            MenuTooltipRow(name: "Claude", value: "100 Tok"),
            MenuTooltipRow(name: "合计", value: "700 Tok")
        ])
        XCTAssertEqual(tooltipRows("usage.count", in: combinedTodayRow), [
            MenuTooltipRow(name: "Gemini", value: "4次"),
            MenuTooltipRow(name: "GPT", value: "2次"),
            MenuTooltipRow(name: "Claude", value: "1次"),
            MenuTooltipRow(name: "合计", value: "7次")
        ])
        XCTAssertEqual(tooltipRows("usage.cost", in: combinedTodayRow), [
            MenuTooltipRow(name: "Gemini", value: "¥3.50"),
            MenuTooltipRow(name: "GPT", value: "¥2.00"),
            MenuTooltipRow(name: "Claude", value: "¥1.00"),
            MenuTooltipRow(name: "合计", value: "¥6.50")
        ])

        // 3) A single model family remains identifiable on a Google-only Mac.
        let soleMenu = MenuBuilder().build(
            claudeUsage: nil,
            codexUsage: nil,
            openCodeUsage: nil,
            antigravityUsage: antigravity,
            codexQuota: nil
        )
        let soleRows = soleMenu.items.compactMap { $0.view as? MenuUsageRowView }
        let soleTodayRow = try XCTUnwrap(soleRows.first)
        XCTAssertEqual(field("usage.tokens", in: soleTodayRow)?.stringValue, "400 Tok")
        XCTAssertEqual(field("usage.count", in: soleTodayRow)?.stringValue, "4次")
        XCTAssertEqual(field("usage.cost", in: soleTodayRow)?.stringValue, "¥3.50")
        XCTAssertEqual(tooltipRows("usage.tokens", in: soleTodayRow)?.map(\.name), ["Gemini", "合计"])
        XCTAssertEqual(tooltipRows("usage.count", in: soleTodayRow)?.map(\.name), ["Gemini", "合计"])
        XCTAssertEqual(tooltipRows("usage.cost", in: soleTodayRow)?.map(\.name), ["Gemini", "合计"])
    }

    private func makeSummary(days: [DailyUsage]) -> UsageSummary {
        let total = DailyUsage(
            date: "total",
            tokens: days.reduce(0) { $0 + $1.tokens },
            costCNY: days.reduce(0.0) { $0 + $1.costCNY },
            messageCount: days.reduce(0) { $0 + $1.messageCount }
        )
        return UsageSummary(byDay: days, weekTotal: total, monthTotal: total, allTimeTotal: total)
    }

    private func field(_ identifier: String, in row: MenuUsageRowView) -> NSTextField? {
        row.subviews
            .compactMap { $0 as? NSTextField }
            .first { $0.identifier?.rawValue == identifier }
    }

    private func tooltipRows(_ identifier: String, in row: MenuUsageRowView) -> [MenuTooltipRow]? {
        (field(identifier, in: row) as? MenuTooltipTextField)?.tooltipRows
    }
}
