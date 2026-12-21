import Foundation
import XCTest
@testable import TokenMeter

final class LegacyUsageArchiveTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let now = ISO8601DateFormatter().date(from: "2026-12-21T00:00:00Z")!

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func summary(_ count: Int, cost: Double = 0) -> UsageSummary {
        let row = DailyUsage(date: "2026-12-21", tokens: count * 100, costCNY: cost, messageCount: count)
        return UsageSummary.fromDays([row], familyDays: ["Qwen": [row]], now: now)
    }

    func testImportOncePerClientRecomputesPeriodsAndPreservesFreeCalls() throws {
        let original = summary(3)
        let first = LegacyUsageArchive.load(.openCode, previous: original, directory: directory) { original }
        XCTAssertEqual(first.summary(now: now), original)
        let other = summary(2, cost: 1.5)
        let claude = LegacyUsageArchive.load(.claude, previous: nil, directory: directory) { other }
        XCTAssertEqual(claude.summary(now: now), other)

        // A cache purge or price change can leave no prior snapshot at all.
        let restored = LegacyUsageArchive.load(.openCode, previous: nil, directory: directory) {
            XCTFail("A completed import must not read the source again")
            return nil
        }
        let later = try XCTUnwrap(restored.summary(now: now.addingTimeInterval(20 * 86400)))
        XCTAssertEqual(later.weekTotal.tokens, 0)
        XCTAssertEqual(later.monthTotal.messageCount, 0)
        XCTAssertEqual(later.allTimeTotal, original.allTimeTotal)
        XCTAssertEqual(later.allTimeTotal.displayCost, "Free")
        XCTAssertEqual(later.familyDays, original.familyDays)
    }

    func testEmptyImportAlsoStopsScanning() {
        let first = LegacyUsageArchive.load(.claude, previous: nil, directory: directory) { nil }
        XCTAssertNil(first.summary(now: now))
        let next = LegacyUsageArchive.load(.claude, previous: nil, directory: directory) {
            XCTFail("An empty completed import is final")
            return self.summary(1)
        }
        XCTAssertNil(next.summary(now: now))
    }

    func testIncompleteOrFailedReadRetainsSnapshotAndAllowsRetry() throws {
        let previous = summary(5, cost: 7.5)
        let failed = LegacyUsageArchive.load(.claude, previous: previous, directory: directory) {
            throw CocoaError(.fileReadNoPermission)
        }
        XCTAssertEqual(failed.summary(now: now), previous)
        let partial = LegacyUsageArchive.load(.claude, previous: previous, directory: directory) { self.summary(4) }
        XCTAssertEqual(partial.summary(now: now), previous)
        let complete = summary(6, cost: 8.5)
        let retried = LegacyUsageArchive.load(.claude, previous: previous, directory: directory) { complete }
        XCTAssertEqual(retried.summary(now: now), complete)
    }

    func testUnreadableArchiveIsNeverReplacedOrRescanned() throws {
        let original = summary(1)
        _ = LegacyUsageArchive.load(.claude, previous: nil, directory: directory) { original }
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let broken = Data("incomplete".utf8)
        try broken.write(to: file)
        let restored = LegacyUsageArchive.load(.claude, previous: original, directory: directory) {
            XCTFail("Do not rescan a retired client")
            return nil
        }
        XCTAssertEqual(restored.summary(now: now), original)
        XCTAssertEqual(try Data(contentsOf: file), broken)
    }
}
