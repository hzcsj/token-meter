import Foundation

struct AntigravityUsageScanner {
    private let brainDirs: [URL]
    private let cache: IncrementalCache<[UsageRecord]>

    init(brainDir: URL? = nil, cacheDirectory: URL? = nil) {
        self.init(brainDirs: brainDir.map { [$0] } ?? ["antigravity", "antigravity-cli"].map {
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/\($0)/brain", isDirectory: true)
        }, cacheDirectory: cacheDirectory)
    }

    init(brainDirs: [URL], cacheDirectory: URL? = nil) {
        self.brainDirs = brainDirs
        self.cache = IncrementalCache(
            name: "antigravity_usage_v1_\(PricingEngine.shared.cacheKey)",
            directory: cacheDirectory
        )
    }

    func scan(now: Date = Date()) -> UsageSummary? {
        aggregate(scanRecords(), now: now)
    }

    func scanRecords() -> [UsageRecord] {
        let fileManager = FileManager.default
        // Desktop and agy keep separate libraries; a copied conversation may occur in both.
        let entries = brainDirs.flatMap { dir in
            (try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                                  options: [.skipsHiddenFiles])) ?? []
        }

        var allRecords: [UsageRecord] = []
        var seenMessageIds = Set<String>()
        var validPaths = Set<String>()

        let sortedDirs = entries.sorted { $0.path < $1.path }
        for conversationDir in sortedDirs {
            guard (try? conversationDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }

            let conversationId = conversationDir.lastPathComponent
            guard !conversationId.isEmpty else { continue }

            let transcriptURL = conversationDir
                .appendingPathComponent(".system_generated", isDirectory: true)
                .appendingPathComponent("logs", isDirectory: true)
                .appendingPathComponent("transcript.jsonl", isDirectory: false)

            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: transcriptURL.path, isDirectory: &isDir),
                  !isDir.boolValue else {
                continue
            }

            validPaths.insert(transcriptURL.path)

            let fileRecords: [UsageRecord]
            if !cache.needsRescan(transcriptURL), let cached = cache.get(transcriptURL) {
                fileRecords = cached
            } else if let signature = FileSignature(url: transcriptURL),
                      let parsed = try? autoreleasepool(invoking: {
                          try parseTranscript(transcriptURL, conversationId: conversationId)
                      }) {
                // Never persist a partial tail or a file that changed mid-read.
                if !parsed.hasIncompleteTail && FileSignature(url: transcriptURL) == signature {
                    cache.set(transcriptURL, signature: signature, data: parsed.records)
                }
                fileRecords = parsed.records
            } else if let cached = cache.get(transcriptURL) {
                fileRecords = cached
            } else {
                continue
            }

            for record in fileRecords where !seenMessageIds.contains(record.messageId) {
                allRecords.append(record)
                seenMessageIds.insert(record.messageId)
            }
        }

        cache.cleanup(validPaths: validPaths)
        cache.save()

        return allRecords
    }

    // MARK: - Private

    private struct ParseResult {
        let records: [UsageRecord]
        let hasIncompleteTail: Bool
    }

    private func parseTranscript(_ url: URL, conversationId: String) throws -> ParseResult {
        var records: [UsageRecord] = []
        var indexByMessageId: [String: Int] = [:]
        var hasIncompleteTail = false

        let fractionalDate = ISO8601DateFormatter()
        fractionalDate.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeDate = ISO8601DateFormatter()
        wholeDate.formatOptions = [.withInternetDateTime]

        let plannerMarker = Data("PLANNER_RESPONSE".utf8)

        try JSONLStreamReader().read(url) { rawLine in
            let line = trimASCIIWhitespace(rawLine)
            guard !line.isEmpty else { return }

            if line.range(of: plannerMarker) == nil {
                hasIncompleteTail = !(line.first == 0x7B && line.last == 0x7D)
                return
            }

            let jsonObject: Any
            do {
                jsonObject = try JSONSerialization.jsonObject(with: line)
            } catch {
                hasIncompleteTail = true
                return
            }

            guard let json = jsonObject as? [String: Any] else {
                hasIncompleteTail = true
                return
            }

            hasIncompleteTail = false

            guard let record = parsePlannerResponse(
                json,
                conversationId: conversationId,
                fractionalDate: fractionalDate,
                wholeDate: wholeDate
            ) else {
                return
            }

            if let existingIndex = indexByMessageId[record.messageId] {
                records[existingIndex] = record
            } else {
                indexByMessageId[record.messageId] = records.count
                records.append(record)
            }
        }

        return ParseResult(records: records, hasIncompleteTail: hasIncompleteTail)
    }

    private func parsePlannerResponse(
        _ json: [String: Any],
        conversationId: String,
        fractionalDate: ISO8601DateFormatter,
        wholeDate: ISO8601DateFormatter
    ) -> UsageRecord? {
        let rawType = (json["type"] as? String) ?? (json["step_type"] as? String)
        guard let rawType, isPlannerResponseType(rawType) else { return nil }

        let metadata = json["metadata"] as? [String: Any]
        let plannerResponse = json["planner_response"] as? [String: Any]

        if let completedFlag = json["completed"] as? Bool, !completedFlag {
            return nil
        }
        if hasNonEmptyError(json["error"]) || hasNonEmptyError(metadata?["error"]) {
            return nil
        }
        let status = (json["status"] as? String)
            ?? (metadata?["status"] as? String)
            ?? (plannerResponse?["status"] as? String)
        if let status {
            guard isCompletedStatus(status) else { return nil }
        } else if json["completed"] as? Bool != true {
            return nil
        }

        guard let stepIndex = jsonInt(json["step_index"]) ?? jsonInt(metadata?["step_index"]),
              stepIndex >= 0 else {
            return nil
        }

        guard let createdAtStr = (json["created_at"] as? String)
            ?? (metadata?["created_at"] as? String)
            ?? (plannerResponse?["created_at"] as? String),
              let timestamp = parseISO8601(createdAtStr, fractional: fractionalDate, whole: wholeDate) else {
            return nil
        }

        guard let tokenContainer = findTokenContainer(
            json: json,
            metadata: metadata,
            plannerResponse: plannerResponse
        ) else {
            return nil
        }

        let rawInput = jsonInt(tokenContainer["input_tokens"])
        let rawCacheRead = jsonInt(tokenContainer["cache_read_tokens"])
        let rawOutput = jsonInt(tokenContainer["output_tokens"])
        guard rawInput != nil || rawCacheRead != nil || rawOutput != nil else { return nil }

        // Antigravity input_tokens is uncached input, cache_read_tokens is cached input,
        // and output_tokens already includes reasoning tokens.
        let input = max(0, rawInput ?? 0)
        let cacheRead = max(0, rawCacheRead ?? 0)
        let output = max(0, rawOutput ?? 0)

        let tokenUsage = UsageRecord.TokenUsage(
            input: input,
            output: output,
            cacheWrite5m: 0,
            cacheWrite1h: 0,
            cacheRead: cacheRead
        )
        let (inputs, invalidInput) = input.addingReportingOverflow(cacheRead)
        let (total, invalidTotal) = inputs.addingReportingOverflow(output)
        // Far beyond any real single response; a damaged local counter must not overflow daily totals.
        guard !invalidInput, !invalidTotal, (1...1_000_000_000_000).contains(total) else { return nil }

        let model = (json["model"] as? String)
            ?? (tokenContainer["model"] as? String)
            ?? (metadata?["model"] as? String)
            ?? (plannerResponse?["model"] as? String)
            ?? (json["model_name"] as? String)
            ?? (json["model_id"] as? String)
            ?? ""

        // Skip pricing for unknown models instead of falling back to another model's price.
        let costCNY = PricingEngine.shared.calculateKnownCNY(
            usage: tokenUsage,
            model: model,
            at: timestamp
        )

        return UsageRecord(
            messageId: "antigravity:\(conversationId):\(stepIndex)",
            timestamp: timestamp,
            model: model,
            tokens: tokenUsage,
            costCNY: costCNY ?? 0,
            source: .antigravity, unpriced: (costCNY == nil || model.isEmpty) ? true : nil
        )
    }

    private func isPlannerResponseType(_ type: String) -> Bool {
        type == "PLANNER_RESPONSE" || type == "CORTEX_STEP_TYPE_PLANNER_RESPONSE"
    }

    private func isCompletedStatus(_ status: String) -> Bool {
        switch status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "done", "completed", "cortex_step_status_done", "cortex_step_status_completed":
            return true
        default:
            return false
        }
    }

    private func hasNonEmptyError(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        if let text = value as? String {
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let dict = value as? [String: Any] {
            return !dict.isEmpty
        }
        return true
    }

    private func findTokenContainer(
        json: [String: Any],
        metadata: [String: Any]?,
        plannerResponse: [String: Any]?
    ) -> [String: Any]? {
        let candidates: [[String: Any]?] = [
            json["usage"] as? [String: Any],
            json["token_usage"] as? [String: Any],
            json["usage_metadata"] as? [String: Any],
            metadata?["usage"] as? [String: Any],
            metadata?["usage_metadata"] as? [String: Any],
            metadata,
            plannerResponse?["usage"] as? [String: Any],
            plannerResponse,
            json
        ]
        for candidate in candidates {
            guard let candidate else { continue }
            if candidate["input_tokens"] != nil
                || candidate["cache_read_tokens"] != nil
                || candidate["output_tokens"] != nil {
                return candidate
            }
        }
        return nil
    }

    private func jsonInt(_ value: Any?) -> Int? {
        guard let value, !(value is NSNull) else { return nil }
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let doubleVal = number.doubleValue
            guard doubleVal.isFinite, doubleVal.rounded() == doubleVal else { return nil }
            return number.intValue
        }
        if let text = value as? String {
            return Int(text)
        }
        return nil
    }

    private func trimASCIIWhitespace(_ data: Data) -> Data {
        var start = data.startIndex
        var end = data.endIndex
        while start < end && isASCIIWhitespace(data[start]) {
            start = data.index(after: start)
        }
        while end > start && isASCIIWhitespace(data[data.index(before: end)]) {
            end = data.index(before: end)
        }
        if start == data.startIndex && end == data.endIndex {
            return data
        }
        return Data(data[start..<end])
    }

    private func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
    }

    private func parseISO8601(
        _ str: String,
        fractional: ISO8601DateFormatter,
        whole: ISO8601DateFormatter
    ) -> Date? {
        if let date = fractional.date(from: str) ?? whole.date(from: str) {
            return date
        }
        // Normalize sub-millisecond fractional digits (e.g. microseconds/nanoseconds).
        guard let dotIndex = str.firstIndex(of: ".") else { return nil }
        let afterDot = str.index(after: dotIndex)
        var fractionEnd = afterDot
        while fractionEnd < str.endIndex && str[fractionEnd].isASCII && str[fractionEnd].isNumber {
            fractionEnd = str.index(after: fractionEnd)
        }
        guard fractionEnd > afterDot else { return nil }
        let fraction = str[afterDot..<fractionEnd]
        let clamped = fraction.count > 3 ? String(fraction.prefix(3)) : String(fraction)
        let normalized = String(str[..<afterDot]) + clamped + String(str[fractionEnd...])
        return fractional.date(from: normalized)
    }

    private func aggregate(_ records: [UsageRecord], now: Date) -> UsageSummary? {
        guard !records.isEmpty else { return nil }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")

        var byDate: [String: DailyUsage] = [:]
        var families = UsageFamilyRollup()
        for record in records {
            let date = formatter.string(from: record.timestamp)
            families.add(record, day: date)
            let existing = byDate[date]
            byDate[date] = DailyUsage(
                date: date,
                tokens: (existing?.tokens ?? 0) + record.tokens.total,
                costCNY: (existing?.costCNY ?? 0) + record.costCNY,
                messageCount: (existing?.messageCount ?? 0) + 1,
                unpriced: (existing?.unpriced == true || record.unpriced == true) ? true : nil
            )
        }

        let byDay = byDate.values.sorted { $0.date > $1.date }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let today = calendar.startOfDay(for: now)
        let weekStart = calendar.date(byAdding: .day, value: -6, to: today)!
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now))!

        let weekRecords = records.filter { $0.timestamp >= weekStart }
        let monthRecords = records.filter { $0.timestamp >= monthStart }

        return UsageSummary(
            byDay: byDay,
            weekTotal: total(records: weekRecords, date: "week"),
            monthTotal: total(records: monthRecords, date: "month"),
            allTimeTotal: total(records: records, date: "all"), familyDays: families.days
        )
    }

    private func total(records: [UsageRecord], date: String) -> DailyUsage {
        DailyUsage(
            date: date,
            tokens: records.reduce(0) { $0 + $1.tokens.total },
            costCNY: records.reduce(0.0) { $0 + $1.costCNY },
            messageCount: records.count,
            unpriced: records.contains { $0.unpriced == true } ? true : nil
        )
    }
}
