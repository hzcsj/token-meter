import Foundation
import os

final class QoderUsageScanner {
    private static let logger = Logger(subsystem: "io.github.hzcsj.tokenmeter", category: "Qoder")
    private let projectsDir: URL
    private let cache: IncrementalCache<[UsageRecord]>
    private let index: QoderUsageIndex
    private var deniedPaths = Set<String>()
    private var retryAt: Date = .distantPast

    init(projectsDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".qoder/projects", isDirectory: true), cacheDirectory: URL? = nil,
         index: QoderUsageIndex? = nil) {
        self.projectsDir = projectsDir
        self.index = index ?? QoderUsageIndex(cacheDirectory: cacheDirectory)
        cache = IncrementalCache(name: "qoder_usage_v1_\(PricingEngine.shared.cacheKey)", directory: cacheDirectory)
    }

    func scan(now: Date = Date()) -> UsageSummary? {
        UsageSummary.aggregate(scanRecords(now: now), now: now)
    }

    func scanRecords(now: Date = Date()) -> [UsageRecord] {
        let files = try? sessionFiles()
        var failed = files == nil
        var unavailable = Set<String>()
        if now >= retryAt {
            deniedPaths.removeAll()
            retryAt = now.addingTimeInterval(15 * 60)
        }
        if let files {
            let paths = Set(files.map(\.path))
            deniedPaths.formIntersection(paths)
            for file in files where cache.needsRescan(file) {
                if !deniedPaths.contains(file.path) {
                    do {
                        guard let signature = FileSignature(url: file) else { failed = true; continue }
                        let parsed = try autoreleasepool { try parse(file) }
                        cache.set(file, signature: signature, data: parsed)
                        continue
                    } catch {
                        guard Self.accessDenied(error as NSError) else { failed = true; continue }
                        // Don't repeatedly open denied files on every menu refresh.
                        deniedPaths.insert(file.path)
                    }
                }
                if file.deletingLastPathComponent().lastPathComponent != "subagents" {
                    unavailable.insert(file.deletingPathExtension().lastPathComponent)
                }
            }
            cache.cleanup(validPaths: paths)
            cache.save()
        }

        // A failed listing must not delete history. A failed read leaves its file's old signature for retry.
        var seen = Set<String>()
        var records: [UsageRecord] = []
        for rows in cache.valuesInPathOrder {
            for record in rows where seen.insert(record.messageId).inserted {
                records.append(record)
            }
        }
        records += index.records(unavailable: failed ? nil : unavailable, excluding: seen)
        if failed || (!unavailable.isEmpty && records.isEmpty) {
            Self.logger.error("Qoder usage is incomplete. Retaining available cached counters.")
        }
        return records
    }

    private static func accessDenied(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain,
           [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(error.code) { return true }
        if error.domain == NSPOSIXErrorDomain, [Int(EPERM), Int(EACCES)].contains(error.code) { return true }
        guard let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
        return accessDenied(cause)
    }

    // Only main sessions and their direct subagents. Exported transcripts can repeat usage.
    private func sessionFiles() throws -> [URL] {
        func isDirectory(_ url: URL) throws -> Bool {
            let info = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return info.isDirectory == true && info.isSymbolicLink == false
        }

        func children(_ directory: URL) throws -> [URL] {
            do {
                guard try isDirectory(directory) else { return [] }
                return try FileManager.default.contentsOfDirectory(at: directory,
                    includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles])
            } catch CocoaError.fileReadNoSuchFile {
                return []
            }
        }

        func isLog(_ file: URL) -> Bool {
            guard file.pathExtension == "jsonl",
                  let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return info.isRegularFile == true && info.isSymbolicLink == false
        }

        var files: [URL] = []
        for project in try children(projectsDir) {
            for entry in try children(project) {
                if isLog(entry) {
                    files.append(entry)
                } else if try isDirectory(entry) {
                    files += try children(entry.appendingPathComponent("subagents", isDirectory: true)).filter(isLog)
                }
            }
        }
        return files
    }

    private func parse(_ file: URL) throws -> [UsageRecord] {
        let decoder = JSONDecoder()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let whole = ISO8601DateFormatter()
        let pricing = PricingEngine.shared
        var records: [UsageRecord] = []
        var config: String?
        var selection: String?

        try JSONLStreamReader().read(file) { line in
            guard let event = try? decoder.decode(Event.self, from: line) else { return }
            switch event.type {
            case "runtime-config":
                config = event.model
                selection = config
            case "user":
                // Tool results are also user rows. They continue the current turn.
                if let key = event.businessModelKey ?? event.businessIdentity?.model_key {
                    selection = key
                } else if event.requestSetId != nil {
                    selection = config
                }
            case "assistant":
                // Older releases wrote "auto" even for explicit selections. An actual
                // route selection must also override any model on the response.
                guard let message = event.message, let usage = message.usage,
                      !["ultimate", "fast", "efficient"].contains(message.model?.lowercased() ?? ""),
                      let tokens = usage.tokens,
                      let key = selection ?? message.model, let model = pricing.qoderModel(key),
                      let stamp = event.timestamp?.value,
                      let date = fractional.date(from: stamp) ?? whole.date(from: stamp) else { return }

                let id: String
                if let request = usage.request_id, !request.isEmpty {
                    id = "request:\(request)"
                } else if let messageId = message.id, !messageId.isEmpty {
                    id = "message:\(event.sessionId ?? file.lastPathComponent):\(messageId)"
                } else {
                    return
                }
                let cost = pricing.calculateKnownCNY(usage: tokens, model: model, at: date)
                records.append(UsageRecord(messageId: id, timestamp: date, model: model, tokens: tokens,
                                           costCNY: cost ?? 0, source: .qoder, unpriced: cost == nil ? true : nil))
            default:
                break
            }
        }
        return records
    }

    private struct Event: Decodable {
        let type: String
        let model, businessModelKey, sessionId, requestSetId: String?
        let businessIdentity: Identity?
        let timestamp: Timestamp?
        let message: Message?

        struct Identity: Decodable { let model_key: String? }

        // Configuration rows have numeric timestamps. Only assistant ISO dates are billable.
        struct Timestamp: Decodable {
            let value: String?
            init(from decoder: Decoder) throws {
                value = try? decoder.singleValueContainer().decode(String.self)
            }
        }

        struct Message: Decodable {
            let id, model: String?
            let usage: Usage?
        }

        struct Usage: Decodable {
            let request_id: String?
            let input_tokens, output_tokens, cache_read_input_tokens, cache_creation_input_tokens: Int?

            var tokens: UsageRecord.TokenUsage? {
                let input = input_tokens ?? 0, output = output_tokens ?? 0
                let read = cache_read_input_tokens ?? 0, write = cache_creation_input_tokens ?? 0
                // Qoder's input count already includes cached tokens.
                guard (0...Int(Int32.max)).contains(input), (0...Int(Int32.max)).contains(output),
                      input + output > 0, (0...input).contains(read), (0...(input - read)).contains(write) else { return nil }
                return .init(input: input - read - write, output: output,
                             cacheWrite5m: write, cacheWrite1h: 0, cacheRead: read)
            }
        }
    }
}
