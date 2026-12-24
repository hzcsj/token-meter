import Foundation
import os

/// One price-independent history for both ingestion paths. Only public names and
/// accounting data cross the persistence boundary. Old caches remain rollback-safe.
final class QoderUsageHistory {
    struct Meter: Codable, Equatable {
        let id: String
        let timestamp: Date
        let tokens: UsageRecord.TokenUsage

        var isValid: Bool {
            Data(base64Encoded: id)?.count == 32 &&
            timestamp.timeIntervalSince1970.isFinite &&
            [tokens.input, tokens.output, tokens.cacheRead, tokens.cacheWrite5m, tokens.cacheWrite1h]
                .allSatisfy { (0...Int(Int32.max)).contains($0) } && tokens.total > 0
        }
    }

    private struct Entry: Codable, Equatable {
        let meter: Meter
        let model: String
    }

    private struct Pending: Codable, Equatable {
        let meter: Meter
        let reference: QoderModelResolver.Reference
    }

    private struct Archive: Codable, Equatable {
        let salt: UUID
        var entries: [Entry] = []
        var pending: [String: Pending] = [:]
        var bindings: [String: QoderModelResolver.Evidence] = [:]
        var signatures: [String: FileSignature] = [:]
    }

    private static let logger = Logger(subsystem: "io.github.hzcsj.tokenmeter", category: "QoderHistory")
    private let url: URL
    private var archive: Archive
    private var positions: [String: Int] = [:]
    private var priced: [UsageRecord]?
    private var dirty = false
    private var conflicts = Set<String>()
    private var pendingWithoutParent = Set<String>()
    private var baseline: UsageSummary?
    let resolver: QoderModelResolver

    init(projects: URL, cache: URL, support: URL,
         publicName: @escaping (String) -> String? = PricingEngine.shared.publicModelName) throws {
        url = support.appendingPathComponent("qoder-history-v2.json")
        let existing = FileSignature(url: url)
        if existing != nil {
            archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: url))
        } else {
            archive = Archive(salt: UUID())
        }
        resolver = QoderModelResolver(projects: projects, salt: archive.salt, publicName: publicName)
        let names = Set(archive.entries.map(\.model))
        guard names.allSatisfy({ PricingEngine.shared.publicModelName($0) == $0 }),
              archive.pending.allSatisfy({ $0.key == $0.value.meter.id && $0.value.meter.isValid })
        else { throw CocoaError(.fileReadCorruptFile) }
        for (index, entry) in archive.entries.enumerated() {
            guard entry.meter.isValid, positions.updateValue(index, forKey: entry.meter.id) == nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        // Revisit unmodified child files from builds that recorded only the child digest.
        for pending in archive.pending.values {
            let ref = pending.reference
            if ref.turn == nil && ref.parentSelection == nil { pendingWithoutParent.insert(ref.session) }
        }
        try importLegacy(cache: cache, after: existing?.mtime)
    }

    func needsScan(_ file: URL, signature: FileSignature) -> Bool {
        if !pendingWithoutParent.isEmpty, file.deletingLastPathComponent().lastPathComponent == "subagents" {
            let session = QoderUsageIndex.fingerprint(file.deletingPathExtension().lastPathComponent)
            if pendingWithoutParent.contains(session) { return true }
        }
        return archive.signatures[QoderUsageIndex.fingerprint(file.path)] != signature
    }

    func didScan(_ file: URL, signature: FileSignature) {
        if !pendingWithoutParent.isEmpty, file.deletingLastPathComponent().lastPathComponent == "subagents" {
            pendingWithoutParent.remove(QoderUsageIndex.fingerprint(file.deletingPathExtension().lastPathComponent))
        }
        archive.signatures[QoderUsageIndex.fingerprint(file.path)] = signature
        dirty = true
    }

    func ingest(_ meter: Meter, session: String, selection: String, turn: String?, parentSession: String? = nil) {
        guard !selection.isEmpty, !QoderModelResolver.isRoute(selection) else { return }
        if let model = PricingEngine.shared.qoderName(selection) {
            confirm(meter, model: model)
        } else if positions[meter.id] == nil {
            let ref = resolver.reference(session: session, selection: selection, turn: turn, parentSession: parentSession)
            if archive.bindings[ref.turn ?? ref.selection] == .route { return }
            let pending = Pending(meter: meter, reference: ref)
            if let old = archive.pending[meter.id] {
                let addsParent = old.reference.selection == ref.selection && old.reference.turn == nil &&
                    old.reference.parentSelection == nil && ref.parentSelection != nil
                if old == pending || (ref.turn == nil && !addsParent) { return }
            }
            archive.pending[meter.id] = pending
            dirty = true
        }
    }

    private func confirm(_ meter: Meter, model: String) {
        if let index = positions[meter.id] {
            let previous = archive.entries[index]
            if (previous.model != model || previous.meter.tokens != meter.tokens),
               conflicts.insert(meter.id).inserted {
                Self.logger.warning("Conflicting Qoder counters or model. Keeping the confirmed request.")
            }
            return
        }
        archive.pending.removeValue(forKey: meter.id)
        positions[meter.id] = archive.entries.count
        archive.entries.append(Entry(meter: meter, model: model))
        dirty = true
        priced = nil
    }

    func resolve(files: [URL]) {
        guard !archive.pending.isEmpty else { return }
        let sessions = Set(archive.pending.values.map(\.reference.session))
        let children = Set(archive.pending.values.compactMap {
            $0.reference.parentSelection == nil ? nil : $0.reference.session
        })
        var usingParent = Set<String>()
        let previous = archive.bindings
        for file in files {
            let session = QoderUsageIndex.fingerprint(file.deletingPathExtension().lastPathComponent)
            guard sessions.contains(session) else { continue }
            if resolver.collect(for: file, allowParent: children.contains(session), into: &archive.bindings) == .parent {
                usingParent.insert(session)
            }
        }
        if previous != archive.bindings { dirty = true }
        for (id, pending) in archive.pending {
            let ref = pending.reference
            let direct = archive.bindings[ref.turn ?? ref.selection]
            let parent = usingParent.contains(ref.session) ? ref.parentSelection.flatMap { archive.bindings[$0] } : nil
            switch direct ?? parent {
            case .named(let name):
                guard PricingEngine.shared.publicModelName(name) == name else { continue }
                confirm(pending.meter, model: name)
            case .route:
                archive.pending.removeValue(forKey: id)
                dirty = true
            case .unknown, .conflict, nil: continue
            }
        }
    }

    func records() -> [UsageRecord] {
        if let priced { return priced }
        let pricing = PricingEngine.shared
        var prices: [String: String] = [:]
        for name in Set(archive.entries.map(\.model)) {
            prices[name] = pricing.qoderModel(name)
        }
        let rows = archive.entries.map { entry -> UsageRecord in
            let meter = entry.meter
            let cost = prices[entry.model].flatMap {
                pricing.calculateKnownCNY(usage: meter.tokens, model: $0, at: meter.timestamp)
            }
            return UsageRecord(messageId: meter.id, timestamp: meter.timestamp, model: entry.model,
                               tokens: meter.tokens, costCNY: cost ?? 0, source: .qoder, unpriced: cost == nil ? true : nil)
        }
        priced = rows
        return rows
    }

    func save() throws {
        if let baseline {
            // A summary without matching details is a display fallback, never an additive source.
            guard let summary = UsageSummary.aggregate(records(), now: Date()),
                  Self.covers(summary, baseline) else { throw CocoaError(.fileReadCorruptFile) }
            self.baseline = nil
        }
        guard dirty else { return }
        let manager = FileManager.default
        let folder = url.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".qoder-\(UUID().uuidString).tmp")
        defer { try? manager.removeItem(at: temporary) }
        let data = try JSONEncoder().encode(archive)
        guard manager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard try JSONDecoder().decode(Archive.self, from: Data(contentsOf: temporary)) == archive else {
            throw CocoaError(.fileWriteUnknown)
        }
        // Both files are on the same volume. A crash before rename leaves the last archive intact.
        guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        dirty = false
    }
}

private extension QoderUsageHistory {
    static func covers(_ current: UsageSummary, _ baseline: UsageSummary) -> Bool {
        baseline.byDay.allSatisfy { old in
            current.byDay.contains { $0.date == old.date && $0.messageCount >= old.messageCount && $0.tokens >= old.tokens }
        }
    }

    func importLegacy(cache: URL, after: Date?) throws {
        let index = cache.appendingPathComponent("qoder_index_v1.json")
        let files = (try? FileManager.default.contentsOfDirectory(at: cache,
            includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
        let prefix = "qoder_usage_v1_"
        let changedKeys = Set(files.compactMap { file -> String? in
            guard file.lastPathComponent.hasPrefix(prefix), file.pathExtension == "json",
                  let after, let modified = FileSignature(url: file)?.mtime, modified > after else { return nil }
            return String(file.deletingPathExtension().lastPathComponent.dropFirst(prefix.count))
        })
        if let after, changedKeys.isEmpty, (FileSignature(url: index)?.mtime ?? .distantPast) <= after { return }

        // A newer v2 snapshot can mask the v1 data produced during a rollback.
        guard let previous = UsageSnapshotStore.latestQoder(in: cache, matching: { key in
            if !changedKeys.isEmpty { return changedKeys.contains(key) }
            return after == nil || key != PricingEngine.shared.cacheKey
        }) else { return }
        let file = cache.appendingPathComponent(prefix + previous.key + ".json")
        baseline = previous.summary
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let cacheRows: [String: CacheEntry<[UsageRecord]>]
        do {
            cacheRows = try decoder.decode([String: CacheEntry<[UsageRecord]>].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            // If every main log was denied, v1 never wrote its incremental file cache.
            cacheRows = [:]
        }
        var seen = Set<String>()
        var rows = [UsageRecord]()
        func include(_ row: UsageRecord) {
            guard row.source == .qoder, seen.insert(row.messageId).inserted else { return }
            rows.append(row)
        }
        for path in cacheRows.keys.sorted() {
            for row in cacheRows[path]?.data ?? [] {
                guard let model = PricingEngine.shared.publicModelName(row.model), model == row.model else { return }
                include(UsageRecord(messageId: QoderUsageIndex.fingerprint(row.messageId), timestamp: row.timestamp,
                                    model: model, tokens: row.tokens, costCNY: row.costCNY, source: row.source))
            }
        }
        // Index timestamps use the Swift reference date and request hashes are already final.
        if let data = try? Data(contentsOf: index),
           let indexed = try? JSONDecoder().decode([String: QoderUsageIndex.Row].self, from: data) {
            for (id, row) in indexed.sorted(by: { $0.key < $1.key }) where id == row.requestHash {
                guard let model = PricingEngine.shared.qoderName(row.selection) else { continue }
                let cost = PricingEngine.shared.calculateKnownCNY(usage: row.tokens, model: model, at: row.timestamp)
                include(UsageRecord(messageId: id, timestamp: row.timestamp, model: model,
                                    tokens: row.tokens, costCNY: cost ?? 0, source: .qoder))
            }
        }
        let meters = rows.map { Meter(id: $0.messageId, timestamp: $0.timestamp, tokens: $0.tokens) }
        guard meters.allSatisfy(\.isValid),
              let check = UsageSummary.aggregate(rows, now: Date()),
              check.byDay.count == previous.summary.byDay.count,
              zip(check.byDay, previous.summary.byDay).allSatisfy({
                  $0.date == $1.date && $0.tokens == $1.tokens && $0.messageCount == $1.messageCount
              }) else { return }
        for (meter, row) in zip(meters, rows) { confirm(meter, model: row.model) }
        if abs(check.allTimeTotal.costCNY - previous.summary.allTimeTotal.costCNY) > 0.005 {
            Self.logger.notice("Historical Qoder price estimates changed during migration.")
        }
    }
}
