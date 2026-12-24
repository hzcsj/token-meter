import Foundation
import OSLog

/// Freeze priced daily counters once, independently of the active pricing cache.
struct LegacyUsageArchive: Codable {
    enum Client: String { case claude, openCode }

    private let days: [DailyUsage]
    private let familyDays: [String: [DailyUsage]]

    private init(_ summary: UsageSummary?) {
        days = summary?.byDay ?? []
        familyDays = summary?.familyDays ?? (days.isEmpty ? [:] : ["Other": days])
    }

    func summary(now: Date) -> UsageSummary? {
        guard !days.isEmpty else { return nil }
        return UsageSummary.fromDays(days, familyDays: familyDays, now: now)
    }

    static func load(
        _ client: Client, previous: UsageSummary?,
        minimum: @autoclosure () -> [DailyUsage] = [],
        directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TokenMeter", isDirectory: true),
        scan: () throws -> UsageSummary?
    ) -> Self {
        let url = directory.appendingPathComponent("\(client.rawValue)-history-v1.json")
        let logger = Logger(subsystem: "io.github.hzcsj.tokenmeter", category: "History")
        do {
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            // Only a missing archive permits access to the old source.
        } catch {
            logger.error("Could not read history. Keeping the last snapshot.")
            return Self(previous)
        }

        let history: Self
        do {
            history = Self(try scan())
            // A partial first read must never permanently replace a complete day.
            for old in previous?.byDay ?? minimum() {
                guard let day = history.days.first(where: { $0.date == old.date }),
                      day.messageCount >= old.messageCount, day.tokens >= old.tokens else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        } catch {
            logger.error("Incomplete history import. Retrying on next launch.")
            return Self(previous)
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(history).write(to: url, options: .atomic)
        } catch {
            logger.error("Could not save history. Retrying on next launch.")
        }
        return history
    }
}
