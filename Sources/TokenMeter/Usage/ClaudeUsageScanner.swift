import Foundation

struct ClaudeUsageScanner {
    private let projectsDir: URL
    private let cache = IncrementalCache<[UsageRecord]>(name: "claude_usage_v4_\(PricingEngine.shared.cacheKey)")

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.projectsDir = home.appendingPathComponent(".claude/projects", isDirectory: true)
    }

    func scan() throws -> UsageSummary? {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: projectsDir.path)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }

        let fileManager = FileManager.default
        var complete = true
        guard let enumerator = fileManager.enumerator(
            at: projectsDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles], errorHandler: { _, _ in complete = false; return false }
        ) else {
            throw CocoaError(.fileReadUnknown)
        }

        var allRecords: [UsageRecord] = []
        var seenMessageIds = Set<String>()

        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension == "jsonl" else { continue }

            let records: [UsageRecord]
            if !cache.needsRescan(url), let cached = cache.get(url) {
                records = cached
            } else {
                records = try parseJSONL(url)
            }
            for record in records where seenMessageIds.insert(record.messageId).inserted {
                allRecords.append(record)
            }
        }

        guard complete else { throw CocoaError(.fileReadUnknown) }
        return UsageSummary.aggregate(allRecords, now: Date())
    }

    // MARK: - Private

    private func parseJSONL(_ url: URL) throws -> [UsageRecord] {
        let data = try String(contentsOf: url, encoding: .utf8)
        var records: [UsageRecord] = []
        let lines = data.components(separatedBy: .newlines)

        for line in lines {
            guard !line.isEmpty,
                  let jsonData = line.data(using: .utf8) else {
                continue
            }

            do {
                let json = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
                guard let json = json else { continue }

                guard json["type"] as? String == "assistant" else { continue }

                guard let message = json["message"] as? [String: Any],
                      let messageId = message["id"] as? String,
                      let usage = message["usage"] as? [String: Any] else {
                    continue
                }

                guard let timestampStr = json["timestamp"] as? String,
                      let timestamp = parseISO8601(timestampStr) else {
                    continue
                }

                let model = message["model"] as? String ?? ""

                let input = usage["input_tokens"] as? Int ?? 0
                let output = usage["output_tokens"] as? Int ?? 0

                var cacheWrite5m = 0
                var cacheWrite1h = 0

                if let cacheCreation = usage["cache_creation"] as? [String: Any] {
                    cacheWrite5m = cacheCreation["ephemeral_5m_input_tokens"] as? Int ?? 0
                    cacheWrite1h = cacheCreation["ephemeral_1h_input_tokens"] as? Int ?? 0
                }

                if cacheWrite5m == 0 && cacheWrite1h == 0 {
                    cacheWrite5m = usage["cache_creation_input_tokens"] as? Int ?? 0
                }

                let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0

                let tokenUsage = UsageRecord.TokenUsage(
                    input: input,
                    output: output,
                    cacheWrite5m: cacheWrite5m,
                    cacheWrite1h: cacheWrite1h,
                    cacheRead: cacheRead
                )

                let costCNY = PricingEngine.shared.calculateCNY(usage: tokenUsage, model: model, at: timestamp)

                let record = UsageRecord(
                    messageId: messageId,
                    timestamp: timestamp,
                    model: model,
                    tokens: tokenUsage,
                    costCNY: costCNY,
                    source: .claude
                )

                records.append(record)
            } catch {
                continue
            }
        }

        return records
    }

    private func parseISO8601(_ str: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        if let date = formatter.date(from: str) {
            return date
        }

        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: str)
    }
}
