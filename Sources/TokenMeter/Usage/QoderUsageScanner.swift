import Foundation
import os

final class QoderUsageScanner {
    private static let logger = Logger(subsystem: "io.github.hzcsj.tokenmeter", category: "Qoder")
    private let projectsDir: URL
    private let cache: URL
    private let support: URL
    private var history: QoderUsageHistory?
    private let index: QoderUsageIndex
    private var deniedPaths = Set<String>()
    private var retryAt: Date = .distantPast

    init(projectsDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".qoder/projects", isDirectory: true), cacheDirectory: URL? = nil,
         index: QoderUsageIndex? = nil) {
        self.projectsDir = projectsDir
        self.index = index ?? QoderUsageIndex()
        cache = cacheDirectory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("token-meter", isDirectory: true)
        support = cacheDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TokenMeter", isDirectory: true)
    }

    func scan(now: Date = Date()) -> UsageSummary? {
        do { return UsageSummary.aggregate(try refresh(now: now), now: now) }
        catch {
            Self.logger.error("Qoder history unavailable or incomplete. Retaining the previous summary.")
            return UsageSnapshotStore.latestQoder(in: cache)?.summary
        }
    }

    func scanRecords(now: Date = Date()) -> [UsageRecord] {
        (try? refresh(now: now)) ?? []
    }

    private func refresh(now: Date) throws -> [UsageRecord] {
        if history == nil { history = try QoderUsageHistory(projects: projectsDir, cache: cache, support: support) }
        guard let history else { return [] }
        let files = try sessionFiles().sorted { $0.path < $1.path }
        if now >= retryAt {
            deniedPaths.removeAll()
            retryAt = now.addingTimeInterval(15 * 60)
        }
        var unavailable = Set<String>()
        deniedPaths.formIntersection(files.map(\.path))
        for file in files {
            guard let signature = FileSignature(url: file), history.needsScan(file, signature: signature) else { continue }
            if !deniedPaths.contains(file.path) {
                do {
                    let parsed = try autoreleasepool { try parse(file) }
                    let session = QoderUsageIndex.fingerprint(file.deletingPathExtension().lastPathComponent)
                    for row in parsed {
                        history.ingest(row.meter, session: session, selection: row.selection, turn: row.turn,
                                       parentSession: row.parentSession)
                    }
                    history.didScan(file, signature: signature)
                    continue
                } catch {
                    guard Self.accessDenied(error as NSError) else { continue }
                    deniedPaths.insert(file.path)
                }
            }
            if file.deletingLastPathComponent().lastPathComponent != "subagents" {
                unavailable.insert(file.deletingPathExtension().lastPathComponent)
            }
        }
        if !unavailable.isEmpty {
            let allowed = Set(unavailable.map(QoderUsageIndex.fingerprint))
            for row in index.read(unavailable) where allowed.contains(row.sessionHash) {
                let meter = QoderUsageHistory.Meter(id: row.requestHash, timestamp: row.timestamp, tokens: row.tokens)
                history.ingest(meter, session: row.sessionHash, selection: row.selection, turn: nil)
            }
        }
        history.resolve(files: files)
        do { try history.save() }
        catch {
            self.history = nil
            throw error
        }
        return history.records()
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

    private struct Request {
        let meter: QoderUsageHistory.Meter
        let selection: String
        let turn: String?
        let parentSession: String?
    }

    private func parse(_ file: URL) throws -> [Request] {
        let decoder = JSONDecoder()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let whole = ISO8601DateFormatter()
        let directory = file.deletingLastPathComponent()
        let parent = directory.lastPathComponent == "subagents" ? directory.deletingLastPathComponent().lastPathComponent : nil
        let parentHash = parent.map(QoderUsageIndex.fingerprint)
        var records: [Request] = []
        var turn: String?
        var config: String?
        var selection: String?

        try JSONLStreamReader().read(file) { line in
            guard let event = try? decoder.decode(Event.self, from: line) else { return }
            switch event.type {
            case "runtime-config":
                turn = nil
                config = event.model
                selection = config
            case "user":
                // Tool results are also user rows. They continue the current turn.
                if let id = event.requestSetId { turn = id.isEmpty ? nil : id }
                if let key = event.businessModelKey ?? event.businessIdentity?.model_key {
                    selection = key
                } else if event.requestSetId != nil {
                    selection = config
                }
            case "assistant":
                // Older releases wrote "auto" even for explicit selections. An actual
                // route selection must also override any model on the response.
                guard let message = event.message, let usage = message.usage,
                      message.model?.lowercased() == "auto" || !QoderModelResolver.isRoute(message.model ?? ""),
                      let tokens = usage.tokens,
                      let key = selection ?? message.model,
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
                let meter = QoderUsageHistory.Meter(id: QoderUsageIndex.fingerprint(id), timestamp: date, tokens: tokens)
                // Shared parent logs can identify a turnless child only by its own selection.
                let sharesParent = turn == nil && (event.sessionId == nil || event.sessionId == parent)
                records.append(Request(meter: meter, selection: key, turn: turn,
                                       parentSession: sharesParent ? parentHash : nil))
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
